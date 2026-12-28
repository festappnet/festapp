import { nextWebhookAttempt } from './webhook-protocol.mjs';

export function webhookCompletion(outcome,{attempt,firstAttemptAt},now=Date.now()){
    const first=Date.parse(firstAttemptAt);
    const due=nextWebhookAttempt({attempt,firstAttemptAt:first,now:Math.max(now,first),retryAfterSeconds:outcome.retryAfterSeconds??0});
    const state=outcome.status>=200&&outcome.status<300?'succeeded':
        ['destination','revoked'].includes(outcome.errorCategory)?'blocked':outcome.status===410||due===null?'exhausted':'pending';
    return {state,nextDue:state==='pending'?new Date(due).toISOString():null};
}
