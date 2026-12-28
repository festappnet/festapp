import { z } from 'zod';
import { webhookEnvelopeSchema, WEBHOOK_TYPES, isOrderWebhookType } from './webhook-protocol.mjs';
const entityId=z.number().int().positive().max(Number.MAX_SAFE_INTEGER);
const text=z.string().nullable();
const responses=z.array(z.record(z.string().regex(/^[1-9][0-9]*$/),z.json()));
const occasionOrderData=z.strictObject({
 orderId:entityId,occasionId:entityId,formId:entityId.nullable(),
});
const orderData=occasionOrderData.extend({
 customer:z.strictObject({name:text,surname:text,email:text,phone:text}),
 responses,formFields:z.array(z.strictObject({id:entityId,title:text,type:text})),
 tickets:z.array(z.strictObject({id:entityId,responses})),
});
// Monetary values stay exact decimal strings; never coerce them to JS numbers.
const decimal=z.string().regex(/^-?[0-9]+(?:\.[0-9]+)?$/);
const nonnegative=decimal.refine(v=>!v.startsWith('-')||!/[1-9]/.test(v));
const positive=nonnegative.refine(v=>/[1-9]/.test(v));
const paymentData=z.strictObject({
 orderId:entityId,occasionId:entityId,formId:entityId.nullable(),
 paymentId:z.string().min(1),method:z.enum(['card','bank_transfer','cash']),
 amount:positive,currency:z.string().regex(/^[A-Z]{3}$/),paidTotal:decimal,
 orderPrice:decimal,remaining:nonnegative,fullyPaid:z.boolean(),late:z.boolean(),awaitingDecision:z.boolean().nullable(),
 paidAt:z.iso.datetime({offset:true}),transactionId:z.string().nullable(),
 customer:z.strictObject({name:text,surname:text,email:text,phone:text}),
});
export const webhookEventSchemas=Object.freeze({
 [WEBHOOK_TYPES.orderCreated]:webhookEnvelopeSchema.safeExtend({type:z.literal(WEBHOOK_TYPES.orderCreated),data:orderData}),
 [WEBHOOK_TYPES.orderPaymentReceived]:webhookEnvelopeSchema.safeExtend({type:z.literal(WEBHOOK_TYPES.orderPaymentReceived),data:paymentData}),
 [WEBHOOK_TYPES.test]:webhookEnvelopeSchema.safeExtend({type:z.literal(WEBHOOK_TYPES.test),data:z.strictObject({test:z.literal(true),occasionId:entityId})}),
});
const occasionOrderSchema=webhookEventSchemas[WEBHOOK_TYPES.orderCreated].safeExtend({data:occasionOrderData});

/** The SQL snapshot is validated against this allowlist immediately before
 * dispatch. Extra future SQL fields cannot silently become public disclosures. */
export function validateWebhookEvent(event,occasionId,{strict=false}={}){
 const schema=strict&&event?.type===WEBHOOK_TYPES.orderCreated?occasionOrderSchema:webhookEventSchemas[event?.type];
 const result=schema?.parse(event);
 if(!result||result.data.occasionId!==occasionId||
   strict&&Object.values(result.data.customer??{}).some(v=>v!==null)||
   isOrderWebhookType(result.type)&&result.subject!==`orders/${result.data.orderId}`)
  throw new Error('INVALID_WEBHOOK_EVENT');
 return result;
}
