import { helpActionWorkerSource } from '../lib/help_action_worker_source.mjs';
import {test} from 'node:test';
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
const script=readFileSync(new URL('../cloudflare_build.sh',import.meta.url),'utf8');
const scannerRoutes=readFileSync(new URL('../../web_client/src/services/scanner_routes.js',import.meta.url),'utf8').replaceAll('export function','function');
const workerSource=scannerRoutes+'\n'+script.match(/<<'WORKER'\n([\s\S]*?)\nWORKER/)[1].replace('// HELP_ACTION_ROUTE_POLICY', () => helpActionWorkerSource);
const {default:worker}=await import('data:text/javascript;base64,'+Buffer.from(workerSource).toString('base64'));
test('Flutter map documents allow OSM identification without overriding callback protection',async()=>{
 const html=readFileSync(new URL('../../web/index.html',import.meta.url),'utf8');
 const env={ASSETS:{fetch:async(request)=>new URL(request.url).pathname==='/flutter'
  ?new Response(html,{headers:{'content-type':'text/html'}}):new Response('',{status:404})}};
 for(const path of ['/2025we-copy-5e6268f4/map/overview','/app/google-auth']){
  const response=await worker.fetch(new Request('https://tenant.invalid'+path),env);
  assert.equal(response.status,200);
  // Public maps expose only their origin; sensitive callbacks retain no-referrer.
  // A document meta must not override that hosting policy.
  assert.equal(/<meta\b[^>]*\bname\s*=\s*["']referrer["'][^>]*>/i.test(await response.text()),false);
  assert.equal(response.headers.get('referrer-policy'),path==='/app/google-auth'?'no-referrer':'origin');
 }
});
test('real generated hosting router chooses the correct callback adapter and disables proof caching',async()=>{
 const paths=[];const env={ASSETS:{fetch:async(request)=>{const p=new URL(request.url).pathname;paths.push(p);return new Response(p,{headers:{'content-type':'application/octet-stream'}});}}};
 for(const [path,entry]of [['/wallet','/webclient'],['/wallet/','/webclient'],['/google-auth','/webclient'],['/app/google-auth','/flutter'],['/app/web-google-auth','/flutter'],['/settings/mcp-connect','/webclient'],['/settings/connections','/webclient']]){
  const response=await worker.fetch(new Request('https://tenant.invalid'+path+'?google_code=proof&google_attempt=fixture'),env);
  assert.equal(await response.text(),entry);assert.ok(response.headers.get('cache-control').split(',').map(value=>value.trim()).includes('no-store'));assert.equal(response.headers.get('referrer-policy'),'no-referrer');assert.equal(response.headers.get('location'),null);
 }
 assert.deepEqual(paths,['/webclient','/webclient','/webclient','/flutter','/flutter','/webclient','/webclient']);
 const aasa=await worker.fetch(new Request('https://tenant.invalid/.well-known/apple-app-site-association'),env);assert.equal(aasa.headers.get('content-type'),'application/json');
});

test('volunteer signup deep links reach the web client and redirect legacy links', async () => {
 const requests = [];
 const env = {ASSETS: {fetch: async request => {
  requests.push(new URL(request.url).pathname);
  return new Response('signup web shell');
 }}};
 const base = 'https://tenant.invalid';
 for (const path of ['/shifts/podzimni_slavnosti', '/activities/podzimni_slavnosti/']) {
  const response = await worker.fetch(new Request(base + path + '?preview=1'), env);
  assert.equal(response.status, 308);
  assert.equal(response.headers.get('location'), base + '/activities/podzimni_slavnosti?preview=1');
  assert.equal(response.headers.get('cache-control'), 'no-store');
 }
 const response = await worker.fetch(new Request(base + '/activities/podzimni_slavnosti?preview=1'), env);
 assert.equal(response.status, 200);
 assert.equal(await response.text(), 'signup web shell');
 assert.equal(response.headers.get('referrer-policy'), 'no-referrer');
 assert.ok(response.headers.get('cache-control').includes('no-store'));
 assert.deepEqual(requests, ['/webclient']);
});

test('Stripe private deep links reach Flutter before occasion lookup in both tenant modes', async t => {
 let lookups = 0;
 t.mock.method(globalThis, 'fetch', async () => {
  lookups++;
  return new Response('null', {headers: {'content-type': 'application/json'}});
 });
 const requests = [];
 const env = {SUPABASE_URL: 'https://api.example.invalid', SUPABASE_ANON_KEY: 'synthetic',
  ASSETS: {fetch: async request => {
   const url = new URL(request.url);
   requests.push(url);
   return url.pathname === '/flutter'
    ? new Response('Flutter shell', {headers: {'content-type': 'text/html'}})
    : new Response('Missing', {status: 404});
  }}};
 const policy = readFileSync(new URL('../../web_client/src/services/public_occasion_routes.js', import.meta.url), 'utf8').replaceAll('export function ', 'function ');
 const ticketingSource = workerSource.replace('const IS_APP_SUPPORTED = true;', 'const IS_APP_SUPPORTED = false;').replace('// PUBLIC_OCCASION_ROUTE_POLICY', policy);
 const {default: ticketingWorker} = await import('data:text/javascript;base64,' + Buffer.from(ticketingSource).toString('base64'));
 for (const currentWorker of [worker, ticketingWorker]) {
  for (const prefix of ['', '/app']) {
   for (const suffix of ['/stripe/connect/callback', '/stripe/pay', '/stripe/return', '/payments/other/pay', '/payments/other/return']) {
    const path = prefix + suffix;
    const response = await currentWorker.fetch(new Request('https://tenant.invalid' + path + '?code=synthetic&state=fixture'), env);
    assert.equal(response.status, 200, path);
    assert.equal(await response.text(), 'Flutter shell', path);
    assert.ok(response.headers.get('cache-control').split(',').map(value=>value.trim()).includes('no-store'));
    assert.equal(response.headers.get('referrer-policy'), 'no-referrer');
    assert.equal(response.headers.get('x-robots-tag'), 'noindex, nofollow');
    assert.equal(response.headers.get('location'), null);
   }
  }
 }
 assert.equal(lookups, 0, 'Stripe routes are not occasion slugs');
 assert.equal(requests.length, 20);
 assert.ok(requests.every(url => url.pathname === '/flutter' && url.search === ''), 'private query values never reach asset requests');
});


test('account connections stay in the web client on app and ticketing tenants', async () => {
 const policy=readFileSync(new URL('../../web_client/src/services/public_occasion_routes.js',import.meta.url),'utf8').replaceAll('export function ','function ');
 for(const appSupported of [true,false]) {
  const source=workerSource.replace('const IS_APP_SUPPORTED = true;',`const IS_APP_SUPPORTED = ${appSupported};`).replace('// PUBLIC_OCCASION_ROUTE_POLICY',policy);
  const {default:current}=await import('data:text/javascript;base64,'+Buffer.from(source).toString('base64'));
  const env={ASSETS:{fetch:async request=>new Response(new URL(request.url).pathname)}};
  const response=await current.fetch(new Request('https://tenant.invalid/settings/connections'),env);
  assert.equal(response.status,200);assert.equal(await response.text(),'/webclient');
  assert.ok(response.headers.get('cache-control').split(',').map(value=>value.trim()).includes('no-store'));
  assert.equal(response.headers.get('x-robots-tag'),'noindex, nofollow');
 }
});
