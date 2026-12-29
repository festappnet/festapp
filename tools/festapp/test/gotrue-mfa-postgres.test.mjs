import test from 'node:test';
import assert from 'node:assert/strict';
import {createServer} from 'node:http';
import {createHash,randomBytes,randomUUID} from 'node:crypto';
import {mkdtemp,readFile,rm,writeFile} from 'node:fs/promises';
import {execFile,spawn} from 'node:child_process';
import {promisify} from 'node:util';
import {once} from 'node:events';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {fileURLToPath} from 'node:url';
import {SignJWT} from 'jose';
import {createClient} from '@supabase/supabase-js';
import {SessionOwner} from '../src/auth/session.mjs';
import {openDisposableDatabase} from './postgres.mjs';
import {fixture} from '../../../automation/authorization/benchmark.mjs';
const exec=promisify(execFile),connection=process.env.FESTAPP_MCP_TEST_DATABASE_URL;

async function qualifyRealtimeInventory(db) {
    const inventory=await readFile(new URL('../../../database/operations/audit_account_assurance_realtime.sql',import.meta.url),'utf8');
    const read=async(query=inventory)=>Object.values((await db.query(query)).rows[0])[0];
    const baseline=await read();
    assert.deepEqual(baseline.publicationRelations.filter(row=>row.schema!=='realtime'),[],
        'Review application publications before enabling MFA in this schema');
    assert.equal(baseline.messageClientAccess.some(role=>
        (role.can_select||role.can_insert) && (!baseline.messagesRlsEnabled||role.permissive_policies.length>0)),false,
        'Review client-facing message access before enabling MFA in this schema');
    await db.query('BEGIN');
    try {
        // The installed Realtime schema is provider-owned. Probe the same
        // catalog rules against a fixture relation owned by this test role.
        await db.query(`CREATE PUBLICATION mfa_realtime_inventory_probe FOR TABLE public.user_info;
            CREATE SCHEMA mfa_realtime_inventory_probe;
            CREATE TABLE mfa_realtime_inventory_probe.messages (id bigint);
            ALTER TABLE mfa_realtime_inventory_probe.messages ENABLE ROW LEVEL SECURITY;
            GRANT SELECT ON mfa_realtime_inventory_probe.messages TO authenticated;
            CREATE POLICY mfa_realtime_inventory_probe ON mfa_realtime_inventory_probe.messages
              FOR SELECT TO authenticated USING (true);`);
        const changed=await read(inventory.replace("to_regclass('realtime.messages')",
            "to_regclass('mfa_realtime_inventory_probe.messages')"));
        assert.ok(changed.publicationRelations.some(row=>row.publication==='mfa_realtime_inventory_probe'&&
            row.schema==='public'&&row.relation==='user_info'));
        assert.equal(changed.messagesRlsEnabled,true);
        assert.ok(changed.messageClientAccess.some(role=>role.role_name==='authenticated'&&role.can_select&&
            role.permissive_policies.includes('mfa_realtime_inventory_probe')));
    } finally {
        await db.query('ROLLBACK');
    }
    return {applicationPublicationRelations:0, messageClientAccess:baseline.messageClientAccess,
        messagesRlsEnabled:baseline.messagesRlsEnabled, changeSubscriptionTablePresent:baseline.changeSubscriptionTablePresent};
}

async function qualifyRequestHookInstallation(db) {
    const installer=await readFile(new URL('../../../database/operations/enable_account_assurance_postgrest.sql',import.meta.url),'utf8');
    const database=(await db.query('SELECT current_database() AS name')).rows[0].name;
    assert.match(database,/^festapp_run_[a-f0-9]+$/);
    await db.query('BEGIN');
    try {
        await db.query(`ALTER ROLE authenticator IN DATABASE ${database}
            SET pgrst.db_pre_request TO 'public.log_canonical_mutation_request_v1'`);
        await db.query(installer);
        const configured=await db.query(`SELECT entry FROM pg_db_role_setting settings
            CROSS JOIN LATERAL unnest(settings.setconfig) entry
            WHERE setrole='authenticator'::regrole
              AND setdatabase=(SELECT oid FROM pg_database WHERE datname=current_database())
              AND entry LIKE 'pgrst.db_pre_request=%'`);
        assert.equal(configured.rows[0]?.entry,'pgrst.db_pre_request=public.enforce_account_assurance_and_observe_v1');
        await db.query(`ALTER ROLE authenticator IN DATABASE ${database}
            SET pgrst.db_pre_request TO 'public.unrecognized_test_hook'`);
        await assert.rejects(db.query(installer), /existing pre-request hook requires explicit composition/);
    } finally {
        await db.query('ROLLBACK');
    }
}

test('production-pinned GoTrue qualifies MFA, independent delegation and live session changes',
{skip:!connection,timeout:480000},async t=>{
    const db=await openDisposableDatabase(connection);t.after(()=>db.end());
    t.diagnostic(JSON.stringify({realtimeInventory:await qualifyRealtimeInventory(db)}));
    await db.query('BEGIN');const f=await fixture(db,1);await db.query('COMMIT');
    const name='festapp-mfa-'+randomUUID(),restName=name+'-rest',project=process.env.FESTAPP_LOCAL_DB_PROJECT_ID;
    assert.match(project,/^festapp-[a-z0-9-]+$/);
    const source=await readFile(new URL('../../../automation/hetzner-supabase/runtime/docker-compose.festapp.yml',import.meta.url),'utf8');
    const productionImage=source.match(/image: (supabase\/gotrue:v[\d.]+@sha256:[a-f0-9]{64})/)[1];
    assert.equal(productionImage,'supabase/gotrue:v2.197.0@sha256:3439d5affb9e96395d1348521f4c675eea7096d8d76d18d4e31fcc08df802116','Requalify the matching Auth release when production changes');
    // Immutable release index contains the exact production arm64 manifest and
    // its amd64 sibling, so CI and this workstation execute the same release.
    const image='supabase/gotrue:v2.197.0@sha256:1736a63078f5922b198c4cbe50f80ab9a2d3b54fe8b7b6cfb2e9dc5dbbc12c6b';
    const productionRest=source.match(/image: (postgrest\/postgrest:v[\d.]+@sha256:[a-f0-9]{64})/)[1];
    assert.equal(productionRest,'postgrest/postgrest:v14.18@sha256:dfa6464b877fa7b1b0be85740f6ce6985144b509a6edb5f09c5ee67e687e8c1f',
        'Requalify the matching PostgREST release when production changes');
    const restImage='postgrest/postgrest:v14.18@sha256:c7cd7e265a85b05248abf53f4473fcec7e327c282d0bd0cf60f1551996d09fcf';
    const address=(await exec('docker',['inspect','--format','{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}','supabase_db_'+project])).stdout.trim();
    assert.match(address,/^\d+\.\d+\.\d+\.\d+$/);
    const database=new URL(connection);database.hostname=address;database.port='5432';database.username='supabase_admin';
    const secret=randomBytes(48).toString('base64url');
    const key=Buffer.from(secret),token=role=>new SignJWT({role,aud:'authenticated'}).setProtectedHeader({alg:'HS256'}).setIssuedAt().setExpirationTime('1h').sign(key);
    const serviceToken=await token('service_role');
    let authPort,restPort,authIngress=false,strictAuthUrl='',aliasClientRoute=false;
    const tenantAuth={};
    let passkeyCutover, changePasskeyRuntime;
    const activation=JSON.stringify({backend:'canonical',generation:1,schemaVersion:1,tenantId:'fixture'});
    const browserProof=process.env.FESTAPP_MFA_BROWSER_PROOF==='1';
    const aliasRateProof=process.env.FESTAPP_GMAIL_ALIAS_RATE_PROOF==='1';
    const aliasProof=browserProof||process.env.FESTAPP_GMAIL_ALIAS_PROOF==='1';
    const proxy=createServer(async(req,res)=>{
        try {
            if(req.url==='/fixture-activation'&&aliasClientRoute){res.writeHead(200).end(activation);return;}
            if(changePasskeyRuntime && req.method==='POST' && req.headers.authorization==='Bearer '+serviceToken &&
                ['/fixture-auth-cutover/unified','/fixture-auth-cutover/legacy'].includes(req.url)){
                try{
                    const gateway=await changePasskeyRuntime(req.url.endsWith('/unified'));
                    res.writeHead(200,{'Content-Type':'application/json'}).end(JSON.stringify({gateway}));
                }catch(error){
                    t.diagnostic('Isolated Auth process switch: '+String(error.message).split('\n')[0]);
                    res.writeHead(502).end();
                }
                return;
            }
            const routes={'/auth/v1':aliasClientRoute?new URL(strictAuthUrl).port:authPort,'/rest/v1':restPort};
            const prefix=Object.keys(routes).find(path=>req.url.startsWith(path+'/'));
            if(!prefix){res.writeHead(404).end();return;}
            const upstream='127.0.0.1:'+routes[prefix];
            const parts=[];for await(const part of req)parts.push(part);
            const path=prefix==='/auth/v1'&&(authIngress||aliasClientRoute)?req.url:req.url.slice(prefix.length);
            const response=await fetch('http://'+upstream+path,{method:req.method,redirect:'manual',
                headers:{...req.headers,host:upstream,
                    ...(aliasClientRoute?{'x-festapp-client-ip':'192.0.2.42'}:{})},...(parts.length?{body:Buffer.concat(parts)}:{})});
            res.writeHead(response.status,Object.fromEntries([...response.headers].filter(([k])=>!['content-encoding','content-length','transfer-encoding'].includes(k))));res.end(Buffer.from(await response.arrayBuffer()));
        }catch{res.writeHead(502).end();}
    });
    await new Promise(resolve=>proxy.listen(0,'127.0.0.1',resolve));t.after(()=>new Promise(resolve=>proxy.close(resolve)));
    const origin='http://localhost:'+proxy.address().port;
    const authEnvironment={GOTRUE_API_HOST:'0.0.0.0',PORT:'9999',GOTRUE_API_PORT:'9999',
        API_EXTERNAL_URL:origin,GOTRUE_SITE_URL:origin,GOTRUE_DB_DRIVER:'postgres',GOTRUE_DB_NAMESPACE:'auth',
        GOTRUE_DB_DATABASE_URL:database.href,GOTRUE_JWT_SECRET:secret,GOTRUE_JWT_ISSUER:origin,
        GOTRUE_JWT_AUD:'authenticated',GOTRUE_JWT_DEFAULT_GROUP_NAME:'authenticated',GOTRUE_JWT_EXP:'3600',
        GOTRUE_MAILER_AUTOCONFIRM:'true',GOTRUE_DISABLE_SIGNUP:'true',GOTRUE_JWT_ADMIN_ROLES:'service_role',
        GOTRUE_RATE_LIMIT_EMAIL_SENT:'100',GOTRUE_RATE_LIMIT_HEADER:'X-Festapp-Client-IP',
        GOTRUE_SECURITY_REFRESH_TOKEN_ROTATION_ENABLED:'true',
        ...(aliasRateProof?{GOTRUE_HOOK_PASSWORD_VERIFICATION_ATTEMPT_ENABLED:'true',
            GOTRUE_HOOK_PASSWORD_VERIFICATION_ATTEMPT_URI:'pg-functions://postgres/public/password_verification_attempt_v1'}:{}),
        GOTRUE_PASSKEY_ENABLED:'true',GOTRUE_WEBAUTHN_RP_ID:'localhost',
        GOTRUE_WEBAUTHN_RP_DISPLAY_NAME:'Festapp disposable test',GOTRUE_WEBAUTHN_RP_ORIGINS:[origin,origin.replace(/^http:/,'https:')].join(','),
        GOTRUE_MFA_WEB_AUTHN_ENROLL_ENABLED:'true',GOTRUE_MFA_WEB_AUTHN_VERIFY_ENABLED:'true',
        GOTRUE_MFA_RECOVERY_CODES_ENROLL_ENABLED:'true',GOTRUE_MFA_RECOVERY_CODES_VERIFY_ENABLED:'true'};
    const names=Object.keys(authEnvironment);
    const environment={...process.env,...authEnvironment};
    t.after(async()=>{await exec('docker',['rm','-f',name]).catch(()=>{});});
    await exec('docker',['run','-d','--name',name,'--memory','256m','--cpus','0.5',
        '--label','festapp.owned-mfa-test='+project,'-p','127.0.0.1::9999',...names.flatMap(k=>['-e',k]),image],{env:environment});
    authPort=Number((await exec('docker',['port',name,'9999/tcp'])).stdout.trim().split(':').at(-1));
    let healthy=false;for(let attempt=0;attempt<150;attempt++){
        try{if((await fetch('http://127.0.0.1:'+authPort+'/health')).ok){healthy=true;break;}}catch{}
        await new Promise(resolve=>setTimeout(resolve,100));
    }
    if(!healthy){const logs=await exec('docker',['logs',name]);await writeFile('/tmp/'+name+'-startup.log',logs.stdout+logs.stderr,{mode:0o600});}
    assert(healthy,'Owned GoTrue did not become healthy; private startup log: /tmp/'+name+'-startup.log');
    const health=await fetch('http://127.0.0.1:'+authPort+'/health').then(response=>response.json());
    assert.equal(health.version.replace(/^v/,''),'2.197.0');
    if(aliasProof){
        const build=await mkdtemp(join(tmpdir(),'festapp-mfa-ingress-'));
        t.after(()=>rm(build,{recursive:true,force:true}));
        const binary=join(build,'auth-ingress');
        await exec('go',['build','-mod=readonly','-o',binary,'.'],{
            cwd:new URL('../../../automation/hetzner-supabase/auth-ingress/',import.meta.url),
        });
        async function startIngress(extraArgs, providerPort=authPort, overrides={}, direct=true){
            const args=[
                ...(direct?['-direct-gotrue']:[]),'-upstream','http://127.0.0.1:'+providerPort,
                '-policy-origin','http://127.0.0.1:'+proxy.address().port,
            ];
            const gateway=spawn(binary,[...args,...extraArgs],
                {stdio:['ignore','pipe','inherit'],env:{FESTAPP_AUTH_POLICY_SERVICE_TOKEN:serviceToken,FESTAPP_PASSKEY_HANDOFF_KEY:randomBytes(32).toString("hex"),...overrides}});
            const closed=once(gateway,'close');
            t.after(async()=>{gateway.kill();await closed;});
            const [address]=await Promise.race([
                once(gateway.stdout,'data'),
                closed.then(()=>{throw new Error('Owned Auth ingress exited during startup');}),
            ]);
            const host=String(address).trim();
            assert.match(host,/^127\.0\.0\.1:[1-9][0-9]*$/);
            return host;
        }
        const strictHost=await startIngress([]);
        strictAuthUrl='http://'+strictHost;
        if(browserProof){
            const host=await startIngress(['-qualify-provider']);
            const tenantPorts={};
            for (const [id, rp, related] of [
                [3, 'vstupenky.online', []],
                [8, 'app.absolventskyvelehrad.cz', ['https://mail.absolventskyvelehrad.cz']],
            ]) {
                const tenantName=name+'-org-'+id;
                const tenantEnvironment={...authEnvironment,
                    GOTRUE_WEBAUTHN_RP_ID:rp,
                    GOTRUE_WEBAUTHN_RP_ORIGINS:['https://'+rp,...related].join(','),
                };
                t.after(async()=>{await exec('docker',['rm','-f',tenantName]).catch(()=>{});});
                await exec('docker',['run','-d','--name',tenantName,'--memory','192m','--cpus','0.5',
                    '--label','festapp.owned-mfa-test='+project,'-p','127.0.0.1::9999',
                    ...names.flatMap(k=>['-e',k]),image],{env:{...process.env,...tenantEnvironment}});
                const port=Number((await exec('docker',['port',tenantName,'9999/tcp'])).stdout.trim().split(':').at(-1));
                let ready=false;
                for(let attempt=0;attempt<120;attempt++){
                    try{if((await fetch('http://127.0.0.1:'+port+'/health')).ok){ready=true;break;}}catch{}
                    await new Promise(resolve=>setTimeout(resolve,100));
                }
                assert(ready,'Owned GoTrue for organization '+id+' did not become healthy');
                tenantPorts[id]=port;
                tenantAuth[id]='http://'+await startIngress([],port);
            }
            const unifiedName=name+'-unified', unifiedImage=unifiedName+':2.200.0-festapp.1';
            await exec('docker',['build','-t',unifiedImage,'automation/hetzner-supabase/auth-provider'],{
                cwd:new URL('../../../',import.meta.url), maxBuffer:4*1024*1024,
            });
            const brokerToken=randomBytes(32).toString('hex');
            const handoffKey=randomBytes(32).toString('hex');
            const legacyEnvironment={...authEnvironment,
                GOTRUE_WEBAUTHN_RP_ID:'vstupenky.online',
                GOTRUE_WEBAUTHN_RP_ORIGINS:'https://vstupenky.online,https://hvezdamorska.festapp.net',
                GOTRUE_DB_CLEANUP_ENABLED:'false',
            };
            const composeFile=join(build,'auth-compose.json');
            const repoOverlay=fileURLToPath(new URL('../../../automation/hetzner-supabase/runtime/docker-compose.auth-unified.yml',import.meta.url));
            await writeFile(composeFile,JSON.stringify({services:{auth:{
                image,container_name:unifiedName,network_mode:'bridge',ports:['127.0.0.1::9999'],
                environment:legacyEnvironment,mem_limit:'256m',cpus:0.5,
                labels:{'festapp.owned-mfa-test':project},
            }}}),{mode:0o600});
            const compose=['compose','--ansi','never','-p',unifiedName,'-f',composeFile];
            const recreate=['up','-d','--no-deps','--pull','never','--force-recreate','auth'];
            const composeEnvironment={...process.env,FESTAPP_UNIFIED_AUTH_IMAGE:unifiedImage,
                FESTAPP_PASSKEY_BROKER_TOKEN:brokerToken,
                FESTAPP_AV_PASSKEY_RP_ORIGINS:'https://app.absolventskyvelehrad.cz,https://mail.absolventskyvelehrad.cz',
            };
            t.after(async()=>{await exec('docker',['rm','-f',unifiedName]).catch(()=>{});
                await exec('docker',['image','rm',unifiedImage]).catch(()=>{});});
            const startLegacy=async ports=>Object.fromEntries(await Promise.all([3,8].map(async id=>[id,
                'http://'+await startIngress([],ports[id],{FESTAPP_PASSKEY_HANDOFF_KEY:handoffKey})])));
            passkeyCutover={legacy:await startLegacy(tenantPorts)};
            const legacyNames=[name,name+'-org-3',name+'-org-8'];
            let providerState='legacy';
            async function ready(provider){
                for(let attempt=0;attempt<120;attempt++){
                    try{const response=await fetch(provider+'/health');if(response.ok)return await response.json();}catch{}
                    await new Promise(resolve=>setTimeout(resolve,100));
                }
                throw new Error('Owned Auth candidate failed readiness');
            }
            async function startEnvoy() {
                const gateway=unifiedName+'-envoy';
                const ip=(await exec('docker',['inspect','--format','{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}',unifiedName])).stdout.trim();
                assert.match(ip,/^[0-9.]+$/);
                const config={static_resources:{
                    listeners:[{name:'fixture',address:{socket_address:{address:'0.0.0.0',port_value:8000}},filter_chains:[{filters:[{
                        name:'envoy.filters.network.http_connection_manager',typed_config:{
                            '@type':'type.googleapis.com/envoy.extensions.filters.network.http_connection_manager.v3.HttpConnectionManager',
                            stat_prefix:'auth_fixture',route_config:{name:'fixture_auth',virtual_hosts:[{name:'auth',domains:['*'],routes:[{
                                match:{prefix:'/auth/v1/'},route:{cluster:'auth',prefix_rewrite:'/',timeout:'30s'},
                                request_headers_to_add:[{header:{key:'X-Forwarded-Prefix',value:'/auth/v1'}}],
                            }]}]},http_filters:[{name:'envoy.filters.http.router',typed_config:{
                                '@type':'type.googleapis.com/envoy.extensions.filters.http.router.v3.Router',
                            }}],
                        },
                    }]}]}],
                    clusters:[{name:'auth',type:'STATIC',connect_timeout:'2s',load_assignment:{
                        cluster_name:'auth',endpoints:[{lb_endpoints:[{endpoint:{address:{
                            socket_address:{address:ip,port_value:9999},
                        }}}]}],
                    }}],
                }};
                const directory=await mkdtemp(join(process.env.HOME,'festapp-auth-envoy-'));
                const file=join(directory,'envoy.json');
                await writeFile(file,JSON.stringify(config),{mode:0o644});
                t.after(async()=>{
                    await exec('docker',['rm','-f',gateway]).catch(()=>{});
                    await rm(directory,{force:true,recursive:true});
                });
                await exec('docker',['create','--name',gateway,'--user','65534:65534','--read-only','--cap-drop','ALL',
                    '--security-opt','no-new-privileges','-p','127.0.0.1::8000',
                    '--mount','type=bind,source='+file+',target=/etc/envoy/fixture.json,readonly',
                    // The release index contains the production arm64 manifest and the CI amd64 sibling.
                    'envoyproxy/envoy:v1.39.6@sha256:1fde8efee875e4e4f6a39a90fe49d9338e1caacce5762034ef9fb4bbb9ad6aed',
                    '-c','/etc/envoy/fixture.json']);
                await exec('docker',['start',gateway]);
                const port=Number((await exec('docker',['port',gateway,'8000/tcp'])).stdout.trim().split(':').at(-1));
                await ready('http://127.0.0.1:'+port+'/auth/v1');
                t.diagnostic('Unified Auth verified through the pinned production Envoy image and Auth route.');
                return port;
            }
            changePasskeyRuntime=async unified=>{
                if(unified){
                    assert.equal(providerState,'legacy');
                    providerState='switching';
                    await exec('docker',['stop',...legacyNames]);
                    await exec('docker',[...compose,'-f',repoOverlay,...recreate],{env:composeEnvironment});
                    const port=Number((await exec('docker',['port',unifiedName,'9999/tcp'])).stdout.trim().split(':').at(-1));
                    const provider='http://127.0.0.1:'+port;
                    assert.equal((await ready(provider)).version,'v2.200.0-festapp.1');
                    assert.equal((await fetch(provider+'/passkeys/authentication/options',{method:'POST',
                        headers:{'Content-Type':'application/json'},body:'{}'})).status,403,
                        'Unified GoTrue requires the internal broker context');
                    providerState='unified';
                    return 'http://'+await startIngress([],await startEnvoy(),{FESTAPP_PASSKEY_HANDOFF_KEY:handoffKey,
                        FESTAPP_PASSKEY_BROKER_TOKEN:brokerToken},false);
                }
                assert.equal(providerState,'unified');
                providerState='switching';
                await exec('docker',[...compose,...recreate]);
                await exec('docker',['start',name,name+'-org-8']);
                const ports={};
                await Promise.all([3,8].map(async id=>{
                    const container=id===3?unifiedName:name+'-org-8';
                    ports[id]=Number((await exec('docker',['port',container,'9999/tcp'])).stdout.trim().split(':').at(-1));
                    assert.equal((await ready('http://127.0.0.1:'+ports[id])).version.replace(/^v/,''),'2.197.0');
                }));
                providerState='restored';
                t.diagnostic('Compose recreated only Auth in both directions using the repository overlay and pinned images.');
                return startLegacy(ports);
            };
            authPort=Number(host.split(':')[1]);
            authIngress=true;
            await exec('python3',['automation/hetzner-supabase/auth-ingress/check-caddy.py'],{
                cwd:new URL('../../../',import.meta.url),
            });
        }
    }
    const restDatabase=new URL(database);
    const restLogin='festapp_mfa_rest_'+randomUUID().replaceAll('-','');
    const restPassword=randomBytes(32).toString('base64url');
    const testAdmin=await openDisposableDatabase(connection,{administrative:true});
    t.after(async()=>{
        try{
            await exec('docker',['rm','-f',restName]).catch(()=>{});
            await testAdmin.query('DROP ROLE IF EXISTS '+restLogin);
        }finally{await testAdmin.end();}
    });
    // Each workspace has its own login. Never reset the shared provider role.
    await testAdmin.query(`CREATE ROLE ${restLogin} LOGIN NOINHERIT PASSWORD '${restPassword}'`);
    await testAdmin.query('GRANT anon, authenticated, service_role TO '+restLogin);
    await qualifyRequestHookInstallation(testAdmin);
    restDatabase.username=restLogin;
    restDatabase.password=restPassword;
    const restEnvironment={
        PGRST_DB_URI:restDatabase.href, PGRST_DB_SCHEMAS:'public,graphql_public',
        PGRST_DB_ANON_ROLE:'anon', PGRST_DB_EXTRA_SEARCH_PATH:'public,extensions',
        PGRST_JWT_SECRET:secret, PGRST_JWT_AUD:'authenticated',
        PGRST_DB_PRE_REQUEST:'public.enforce_account_assurance_and_observe_v1',
    };
    await exec('docker',['run','-d','--name',restName,'--memory','192m','--cpus','0.5',
        '--label','festapp.owned-mfa-test='+project,'-p','127.0.0.1::3000',
        ...Object.keys(restEnvironment).flatMap(k=>['-e',k]),restImage],{env:{...process.env,...restEnvironment}});
    restPort=Number((await exec('docker',['port',restName,'3000/tcp'])).stdout.trim().split(':').at(-1));
    let restReady=false;
    for(let attempt=0;attempt<150;attempt++){
        try{if((await fetch('http://127.0.0.1:'+restPort+'/')).ok){restReady=true;break;}}catch{}
        await new Promise(resolve=>setTimeout(resolve,100));
    }
    if(!restReady){
        const logs=await exec('docker',['logs',restName]);
        await writeFile('/tmp/'+restName+'-startup.log',logs.stdout+logs.stderr,{mode:0o600});
    }
    assert(restReady,'Owned PostgREST did not become healthy; private startup log: /tmp/'+restName+'-startup.log');
    if(aliasProof){
        const dotted='sign.in.fixture@gmail.com',plain='signinfixture@gmail.com';
        const user=(await db.query(
            'SELECT public.create_user_in_organization_with_data_pure($1,$2,$3,$4) AS id',
            [f.org,dotted,'012345',{}])).rows[0].id;
        const login=async(email,password)=>await fetch(strictAuthUrl+'/auth/v1/token?grant_type=password',{
            method:'POST',headers:{'Content-Type':'application/json','X-Festapp-Client-IP':'192.0.2.41'},
            body:JSON.stringify({email:f.org+'+'+email,password}),
        });
        assert.equal((await login(plain,'012345')).status,400);
        await db.query("INSERT INTO public.sign_in_email_domain_rules(organization,domain,rule,enabled) VALUES($1,'gmail.com','ignore_local_dots',true)",[f.org]);
        for(const email of [dotted,plain]){
            const response=await login(email,'012345');
            assert.equal(response.status,200,'Pinned GoTrue password grant should succeed');
            const value=await response.json();
            assert.equal(value.user.id,user,'Both grants must select the same UUID');
            assert.ok(value.access_token&&value.refresh_token,'GoTrue issued the original SDK token envelope');
        }
        if(process.env.FESTAPP_GMAIL_ALIAS_PROXY_PROOF==='1'){
            const containerIp=async container=>(await exec('docker',['inspect','--format','{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}',container])).stdout.trim();
            const check=spawn('python3',['automation/hetzner-supabase/auth-ingress/check-caddy.py','--native'],{
                cwd:new URL('../../../',import.meta.url),stdio:['pipe','inherit','inherit'],
            });
            check.stdin.end(JSON.stringify({
                authAddress:await containerIp(name),restAddress:await containerIp(restName),
                emails:[dotted,plain].map(email=>f.org+'+'+email),password:'012345',user,
                anon:await token('anon'),service:serviceToken,
            }));
            assert.equal((await once(check,'close'))[0],0,'Disposable native proxy route failed');
        }
        assert.equal((await login(plain,'wrong password')).status,400);
        aliasClientRoute=true;
        try{
            const publicApiKey=await token('anon');
            const cli=new SessionOwner({
                backendOrigin:origin,publicApiKey,organizationId:f.org,binding:'alias-fixture',
                tenantId:'fixture',generation:1,activationUrl:origin+'/fixture-activation',
                activationSha256:createHash('sha256').update(activation).digest('hex'),
            },{lockStrategy:action=>action(),store:{write:async()=>{}}});
            for(const email of [dotted,plain]){
                assert.equal((await cli.login(email,'012345')).userId,user,'CLI selected the original UUID');
            }
            const web=createClient(origin,publicApiKey,{auth:{persistSession:false,autoRefreshToken:false,detectSessionInUrl:false}});
            for(const email of [dotted,plain]){
                const result=await web.auth.signInWithPassword({email:f.org+'+'+email,password:'012345'});
                assert.equal(result.error,null);
                assert.equal(result.data.user.id,user,'Supabase JS selected the original UUID');
            }
            if(process.env.FESTAPP_GMAIL_ALIAS_DART_PROOF==='1'){
                const root=new URL('../../../',import.meta.url);
                const packages=fileURLToPath(new URL('.dart_tool/package_config.json',root));
                await exec('fvm',['dart','--packages='+packages,'supabase/tests/gmail_alias_dart_client.dart'],{
                    cwd:root,env:{...process.env,FESTAPP_ALIAS_TEST_FIXTURE:JSON.stringify({
                        url:origin,key:publicApiKey,emails:[dotted,plain].map(email=>f.org+'+'+email),password:'012345',user,
                    })},
                });
                t.diagnostic('Supabase Dart selected the same UUID for both spellings.');
            }
        }finally{
            aliasClientRoute=false;
        }
        await db.query("SELECT set_config('request.jwt.claim.role','service_role',false)");
        const second=await openDisposableDatabase(connection);
        try{
            await second.query("SELECT set_config('request.jwt.claim.role','service_role',false)");
            const policy=await db.query("UPDATE public.organizations SET data=coalesce(data,'{}')||'{\"IS_REGISTRATION_ENABLED\":true}'::jsonb WHERE id=$1 RETURNING id",[f.org]);
            assert.equal(policy.rowCount,1);
            const register=(connection,email)=>connection.query(
                'SELECT public.create_user_from_registration($1,$2,$3,$4) AS result',
                [f.org,email,'test-registration-password',{}]);
            const writes=await Promise.all([register(db,'parallel.test@gmail.com'),register(second,'paralleltest@gmail.com')]);
            assert.deepEqual(writes.map(r=>r.rows[0].result.code).sort(),[200,409]);
            const enqueueReset=(connection,email,token)=>connection.query(
                `WITH target AS (SELECT public.resolve_password_reset_account_v1($1,$2) AS account)
                 SELECT public.enqueue_account_email(
                    'reset_token',jsonb_build_object('user_id',account->'userId','token',$3::uuid),
                    jsonb_build_object('organization',$1::bigint),account->>'email','{"v":"1"}',
                    repeat('a',64),'alias-reset:'||$2,'RESET_PASSWORD',now()+interval '1 hour') AS result
                  FROM target`,[f.org,email,token]);
            const tokens=[randomUUID(),randomUUID()];
            const resets=await Promise.all([enqueueReset(db,dotted,tokens[0]),enqueueReset(second,plain,tokens[1])]);
            const messages=resets.map(r=>r.rows[0].result);
            assert.ok(messages[0].message_id);
            assert.equal(messages[0].message_id,messages[1].message_id);
            const first=messages[0].replayed?tokens[1]:tokens[0];
            assert.equal((await db.query('SELECT public.check_password_reset_token_v1($1,$2) AS valid',[first,f.org])).rows[0].valid,true);
            assert.equal((await db.query('SELECT public.set_user_password_token($1,$2,$3) AS result',[first,'replacement-password',f.org])).rows[0].result.code,200);
            assert.equal((await login(plain,'replacement-password')).status,200);
        }finally{
            await second.end();
            await db.query('RESET request.jwt.claim.role');
        }
        const mfaUser=(await db.query(
            'SELECT public.create_user_in_organization_with_data_pure($1,$2,$3,$4) AS id',
            [f.org,'m.fa.fixture@gmail.com','fixture-mfa-password',{}])).rows[0].id;
        const mfaSetup=createClient(origin,await token('anon'),{
            auth:{persistSession:false,autoRefreshToken:false,detectSessionInUrl:false},
        });
        const setupLogin=await mfaSetup.auth.signInWithPassword({email:f.org+'+m.fa.fixture@gmail.com',password:'fixture-mfa-password'});
        assert.equal(setupLogin.data.user?.id,mfaUser,'GoTrue prepares the MFA fixture');
        const factor=await mfaSetup.auth.mfa.enroll({factorType:'totp'});
        assert.ok(factor.data?.id,'GoTrue enrolls the fixture factor');
        await db.query("UPDATE auth.mfa_factors SET status='verified' WHERE id=$1",[factor.data.id]);
        const mfaLogin=await login('mfafixture@gmail.com','fixture-mfa-password');
        assert.equal(mfaLogin.status,200);
        const mfaSession=await mfaLogin.json();
        assert.equal(mfaSession.user.id,mfaUser);
        const assurance=await fetch(origin+'/rest/v1/rpc/get_account_assurance_v1',{
            method:'POST',headers:{Authorization:'Bearer '+mfaSession.access_token,'Content-Type':'application/json'},
            body:JSON.stringify({p_organization:f.org}),
        });
        assert.equal(await assurance.json(),'mfa_required','Alias grant preserves MFA requirement');
        if(aliasRateProof){
            const limited=(await db.query(
                'SELECT public.create_user_in_organization_with_data_pure($1,$2,$3,$4) AS id',
                [f.org,'rate.limited@gmail.com','fixture-rate-password',{}])).rows[0].id;
            assert.ok(limited);
            for(let attempt=0;attempt<10;attempt++){
                const email=attempt%2?'ratelimited@gmail.com':'rate.limited@gmail.com';
                assert.equal((await login(email,'fixture-rate-password')).status,200);
            }
            const refusal=await login('ratelimited@gmail.com','fixture-rate-password');
            assert.ok(!refusal.ok,'GoTrue hook must share the same attempt budget across both addresses');
            assert.match((await refusal.json()).msg??'',/Too many login attempts/i);
            t.diagnostic('GoTrue UUID password hook denied the eleventh shared attempt.');
        }
        t.diagnostic('Pinned GoTrue and PostgREST qualified both spellings through CLI and Supabase JS, wrong password, concurrent registration and reset deduplication.');
    }
    const env={PATH:process.env.PATH,HOME:process.env.HOME,FESTAPP_MCP_TEST_DATABASE_URL:connection,FESTAPP_LOCAL_AUTH_URL:origin,FESTAPP_LOCAL_AUTH_ANON:await token('anon'),
        FESTAPP_LOCAL_AUTH_SERVICE:serviceToken,FESTAPP_LOCAL_AUTH_ORGANIZATION:String(f.org),
        FESTAPP_MFA_BROWSER_PROOF:browserProof?'1':'0',FESTAPP_LOCAL_GMAIL_ALIAS_PROOF:aliasProof?'1':'0',FESTAPP_LOCAL_STRICT_AUTH_URL:strictAuthUrl,FESTAPP_ASSIGNMENT_TEST_AUTH:JSON.stringify(tenantAuth),
        FESTAPP_PASSKEY_CUTOVER_TEST:JSON.stringify(passkeyCutover??null)};
    const result=await new Promise(resolve=>{
        const child=spawn('deno',['run','--quiet','--check','--frozen','--lock=supabase/functions/deno.lock','--allow-env','--allow-read','--allow-net',
            browserProof?'--allow-run=psql,node':'--allow-run=psql','supabase/tests/gotrue_mfa_flow.ts'],{cwd:new URL('../../../',import.meta.url),env,stdio:['ignore','pipe','pipe']});
        let stdout='',stderr='';child.stdout.on('data',b=>stdout+=b);child.stderr.on('data',b=>stderr+=b);child.on('close',code=>resolve({code,stdout,stderr}));
    });
    if(result.code!==0)await writeFile('/tmp/'+name+'-flow.log',result.stderr,{mode:0o600});
    assert.equal(result.code,0,'Isolated MFA flow failed; private diagnostic: /tmp/'+name+'-flow.log');
    const report=JSON.parse(result.stdout);
    assert.equal(report.webmailExportTotp,true);
    if(aliasProof)assert.equal(report.googleAliasPasswordAndTotp,true);
    if(browserProof){
        assert.deepEqual(report.passkeyCutover, {historicalRPs:2, rollbackRPs:2, relayedChallenges:4, renewedSessions:4});
        assert.equal(report.brokeredWebAuthnRecoveryReplacement,true);
        assert.equal(report.brokeredPasskeyPrimaryProof,true);
        assert.equal(report.webmailExportPasskey,true);
        assert.equal(report.webClientAgainstPinnedAuth,true);
        assert.equal(report.guestCheckoutWithHeldSession,true);
        assert.equal(report.paidCustomerLinkWithHeldSession,true);
        assert.equal(report.googleWebAuthnWithPinnedAuth,true);
        assert.equal(report.accountSettingsAgainstPinnedAuth,true);
        assert.equal(report.accountRecoveryAgainstPinnedAuth,true);
        assert.deepEqual(report.assignedPasskeyTenants, [
            {organization: 3, startupExtraChecks: 0, refreshExtraChecks: 0, delegatedPasskey: true},
            {organization: 8, startupExtraChecks: 0, refreshExtraChecks: 0, delegatedPasskey: true},
        ]);
    }
    t.diagnostic(JSON.stringify(report));
});
