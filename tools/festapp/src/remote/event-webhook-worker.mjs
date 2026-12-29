import { createClient } from '@supabase/supabase-js';
import { remoteContexts } from './config.mjs';
import { createWebhookSender } from './webhook-delivery.mjs';
import { organizerWebhookTypes, validateWebhookEvent } from './webhook-events.mjs';
import { webhookCompletion } from './webhook-outcome.mjs';
import { check } from '../errors.mjs';

// orderCreated is retained for backends deployed before event discovery.
const capabilities={orderCreated:true,eventTypes:organizerWebhookTypes};

export function validateEventWebhookWorkerKey(key){
    check(key===undefined||typeof key==='string'&&/^[A-Za-z0-9_-]{43}$/.test(key)&&Buffer.from(key,'base64url').toString('base64url')===key,'INVALID_WEBHOOK_WORKER_KEY');
}

export function createEventWebhookWorker({config,eventWebhookWorkerKey,fetchImpl=fetch,audit=()=>{},send=createWebhookSender(),clientForProfile,
    now=Date.now,schedule=setTimeout,cancel=clearTimeout}){
    validateEventWebhookWorkerKey(eventWebhookWorkerKey);
    const controller=new AbortController();
    let closing=false,started=false;
    const backends=eventWebhookWorkerKey?[...new Map(remoteContexts(config).map(({profile})=>[new URL(profile.backendOrigin).href,profile])).values()]:[];
    const loops=backends.map(profile=>{
        const client=clientForProfile?.(profile)??createClient(profile.backendOrigin,profile.publicApiKey,{
            auth:{persistSession:false,autoRefreshToken:false,detectSessionInUrl:false},global:{fetch:fetchImpl}});
        let active,timer,backoffUntil=0,unavailable=false,more=false;
        async function rpc(action,input={}){
            const {data,error}=await client.rpc('event_webhook_worker_v1',{p_key:eventWebhookWorkerKey,p_action:action,p_input:input}).abortSignal(controller.signal);
            if(error)throw error;
            return data;
        }
        async function one(job){
            if(closing)return;
            let proof,authorizedAt,authorizationStarted=false;
            const authorize=async()=>{
                authorizationStarted=true;
                proof=await rpc('authorize',{deliveryId:job.id,lease:job.lease,version:job.version});
                authorizedAt=performance.now();
                return proof;
            };
            try{
                let outcome;
                try{
                    check(new URL(job.url).hostname===job.destinationHost,'INVALID_INPUT');
                    const event=validateWebhookEvent(JSON.parse(job.body),job.occasionId,{strict:true});
                    check(event.id===job.eventId&&event.source===`https://api.festapp.net/integrations/organizations/${job.organizationId}`,'INVALID_INPUT');
                }catch{
                    outcome={status:null,errorCategory:'destination'};
                }
                outcome??=await send({url:job.url,body:job.body,deliveryId:job.id,signal:controller.signal,beforeSend:async()=>{
                    await authorize();
                    return proof.authorized?{secrets:proof.keys.map(k=>k.key)}:{authorized:false};
                }});
                if(closing||outcome.withheld)return;
                // Pre-dispatch failures still need authorized attempt accounting.
                if(!authorizationStarted)await authorize();
                if(closing||!proof?.authorized)return;
                // Schedule on the database clock; the hosts may disagree.
                const databaseNow=Date.parse(proof.now)+Math.round(performance.now()-authorizedAt);
                const {state,nextDue}=webhookCompletion(outcome,proof,databaseNow);
                await rpc('complete',{deliveryId:job.id,lease:job.lease,state,retryInMs:nextDue&&Date.parse(nextDue)-databaseNow,httpStatus:outcome.status,errorCategory:outcome.errorCategory});
                audit({event:'event_webhook_attempt',outcome:state,status:outcome.status,attempt:proof.attempt});
            }catch{
                if(!closing)audit({event:'event_webhook_blocked'});
            }
        }
        async function perform(){
            if(closing||now()<backoffUntil)return;
            more=false;
            try{
                const first=await rpc('claim',capabilities);
                unavailable=false;
                if(!first.id&&!first.skipped)return;
                // Four rounds bound a busy cycle; each lane claims only after its send.
                const results=await Promise.allSettled(Array.from({length:4},async(_,lane)=>{
                    for(let round=0;round<4&&!closing;round++){
                        const job=lane===0&&round===0?first:await rpc('claim',capabilities);
                        if(job.skipped)continue;
                        if(!job.id)return;
                        await one(job);
                    }
                    more=true;
                }));
                const failed=results.find(result=>result.status==='rejected');
                if(failed)throw failed.reason;
            }catch{
                if(closing)return;
                backoffUntil=now()+60000;
                if(!unavailable)audit({event:'event_webhook_worker_unavailable'});
                unavailable=true;
            }
        }
        const loop={
            drain(){if(closing)return Promise.resolve();if(!active)active=perform().finally(()=>{active=undefined;});return active;},
            start(){
                const tick=async()=>{
                    await loop.drain();
                    if(!closing){timer=schedule(tick,Math.max(more?0:5000,backoffUntil-now()));timer.unref?.();}
                };
                void tick();
            },
            close(){cancel(timer);return active;},
        };
        return loop;
    });
    return {
        drain:()=>Promise.all(loops.map(loop=>loop.drain())),
        start(){if(started||closing)return;started=true;for(const loop of loops)loop.start();},
        async close(){closing=true;controller.abort();await Promise.all(loops.map(loop=>loop.close()));},
    };
}
