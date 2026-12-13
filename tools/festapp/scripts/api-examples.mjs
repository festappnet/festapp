// Deterministic synthetic examples. Runtime Zod schemas validate every example;
// this helper never invents an executor, actor credential or real customer data.
import { formEmbedCode, embedLabels } from '../src/operations/form-embed.mjs';
const UUID = '11111111-1111-4111-8111-111111111111';
// Synthetic measurement setup examples; example.com addresses only.
const SITE = 'https://www.example.com', SERVICE = 'https://tickets.example.com', REVISION = '0123456789abcdef0123456789abcdef';
const CONSENT_EXPORT = JSON.stringify({schemaVersion:1,serviceOrigin:SERVICE,websiteOrigin:SITE,binding:{id:UUID,version:2},
    providerConfig:{provider:'cookiebot',consentValidFrom:'2026-11-13T12:00:00.000Z',maxAgeSeconds:31536000,organization:1,unit:3,consentRevision:REVISION,origin:SITE}},null,2);
const measurementSetupExamples = {
    'units.websiteConsent.inspect': {unitId:3,organizationId:1,consentRevision:REVISION,savedOrigins:[SITE],
        bindings:[{id:UUID,websiteOrigin:SITE,platform:'wordpress',provider:'complianz',version:2,state:'confirmation_required'}],truncated:false},
    'units.websiteConsent.export': {unitId:3,bindingId:UUID,bindingVersion:2,websiteOrigin:SITE,provider:'cookiebot',consentExport:CONSENT_EXPORT},
    'units.websiteConsent.probeComplianz': {unitId:3,websiteOrigin:SITE,policyId:'42'},
    'forms.measurement.inspect': {occasionId:7,formId:42,purchaseTiming:'paid',metaPurchaseEnabled:true,
        status:{requested_enabled:true,organization_allowed:true,organization_enabled:true,unit_enabled:true,
            runtime_supported:true,eligible:true,blocked_reasons:[],policy_revision:1,consent_required:true,enhanced_conversions_unavailable:false}},
    'units.measurementApproval.inspect': {unitId:3,approved:false,runtimeSupported:true,requestState:'requested',canRequest:false,
        requestedAt:'2026-11-13T12:00:00Z',approvedOrigins:[],savedOrigins:[SITE],requestedOrigins:[SITE],truncated:false},
    'units.metaCapiApproval.inspect': {unitId:3,organizationId:1,approved:false,requestState:'not_requested',canRequest:true,requestedAt:null},
    'forms.embedCode': {occasionId:7,formId:42,slug:'summer-festival',publicUrl:SERVICE+'/form/summer-festival',
        embedCode:formEmbedCode({tenantUrl:SERVICE,savedLink:'summer-festival',...embedLabels('en')})},
};
for (const [action,state] of [['save','ready'],['disable','disabled']]) {
    const inspected=measurementSetupExamples['units.websiteConsent.inspect'];
    measurementSetupExamples['units.websiteConsent.'+action]={...inspected,bindings:[{...inspected.bindings[0],version:3,state}]};
}
measurementSetupExamples['units.measurementApproval.request'] = measurementSetupExamples['units.measurementApproval.inspect'];
measurementSetupExamples['units.metaCapiApproval.request'] = {...measurementSetupExamples['units.metaCapiApproval.inspect'],requestState:'requested',canRequest:false,requestedAt:'2026-11-13T12:00:00Z'};
export function schemaExample(schema, root = schema, key = '', depth = 0) {
    if (depth > 24) throw new Error('Example schema recursion: ' + key);
    if (schema.$ref) {
        const target = schema.$ref.slice(2).split('/').reduce((value, part) => value?.[part.replaceAll('~1','/').replaceAll('~0','~')], root);
        if (!target) throw new Error('Unresolved example reference: ' + schema.$ref);
        return schemaExample(target, root, key, depth + 1);
    }
    if (Object.hasOwn(schema, 'const')) return schema.const;
    if (schema.enum) return schema.enum[0];
    if (schema.default !== undefined) return structuredClone(schema.default);
    if (schema.anyOf || schema.oneOf) return schemaExample((schema.anyOf ?? schema.oneOf)[0], root, key, depth + 1);
    if (Array.isArray(schema.type)) return schemaExample({...schema,type:schema.type[0]},root,key,depth+1);
    if (schema.type === 'null') return null;
    if (schema.type === 'boolean') return false;
    if (schema.type === 'number' || schema.type === 'integer') {
        let value = Math.max(0,schema.minimum ?? 0);
        if (schema.exclusiveMinimum !== undefined) value = Math.max(value,schema.exclusiveMinimum+1);
        if (/(?:Id|_id)$/.test(key) && !/version/i.test(key)) value = Math.max(value,/second|target/i.test(key)?2:1);
        return Math.min(value,schema.maximum ?? Infinity);
    }
    if (schema.type === 'array') return Array.from({length:schema.minItems ?? 0},(_,index)=>schemaExample(schema.prefixItems?.[index] ?? schema.items,root,key,depth+1));
    if (schema.type === 'object' || schema.properties) return Object.fromEntries((schema.required ?? []).map(name=>[name,schemaExample(schema.properties[name],root,name,depth+1)]));
    if (schema.type === 'string') {
        if (schema.format === 'email') return 'synthetic@example.invalid';
        if (schema.format === 'uuid') return UUID;
        if (schema.format === 'date-time') return /to|end/i.test(key)?'2026-11-14T12:00:00Z':'2026-11-13T12:00:00Z';
        if (schema.format === 'date') return '2026-11-13';
        if (schema.format === 'uri' || schema.format === 'url') return 'https://example.invalid/reference';
        if (schema.pattern?.startsWith('^whsec_')) return 'whsec_'+'A'.repeat(43)+'=';
        if (schema.pattern?.includes('festapp-export')) return 'festapp-export://artifact/'+'a'.repeat(64)+'.json';
        if (schema.pattern?.includes('festapp-')) return 'festapp-preview://artifact/'+'a'.repeat(64)+'.pdf';
        if (schema.pattern?.includes('\\d')) return schema.pattern.includes('\\.') ? '0.00' : '0';
        if (schema.pattern?.includes('{64}')) return 'a'.repeat(64);
        if (schema.pattern?.includes('{10}')) return 'ABCDE12345';
        if (schema.pattern?.includes('[A-Z]{3}') || /currency/i.test(key)) return 'CZK';
        if (schema.pattern?.includes('[A-Z]{2}')) return 'CZ';
        if (/amount|price|paid|returned|received|gross|net|pending|fee|balance/i.test(key)) return '0.00';
        return 'example'.slice(0,schema.maxLength ?? Infinity).padEnd(schema.minLength ?? 0,'a');
    }
    return null; // Unconstrained JSON.
}
export function operationExamples(descriptor, inputSchema, outputSchema) {
    const request = descriptor.id === 'products.save' ? {occasionId:7,commandId:UUID,product:{title:'Admission',price:'100.00',currency_code:'CZK',product_type:1}} : schemaExample(inputSchema);
    if (descriptor.id === 'units.appLanding.save') Object.assign(request,{unitId:3,occasionId:7,expectedOccasionId:null});
    if (descriptor.id === 'units.appLanding.inspect') request.unitId=3;
    if (descriptor.id === 'information.save') Object.assign(request,{occasionId:7,expectedVersion:0,information:{id:1,title:'Photo galleries',description:'<p><a href="https://example.invalid/gallery">Previous event gallery</a></p>',type:null,isHidden:false,order:1,data:null}});
    if (/^units\.(websiteConsent|measurementApproval|metaCapiApproval)\./.test(descriptor.id)) request.unitId=3;
    if (descriptor.id === 'units.websiteConsent.probeComplianz') request.websiteOrigin=SITE;
    if (descriptor.id === 'units.websiteConsent.save') Object.assign(request,{websiteOrigin:SITE,platform:'wordpress',
        providerConfig:{provider:'complianz',policyId:'42'},expectedVersion:2,expectedConsentRevision:REVISION,coverageConfirmed:true,verifyComplianz:true});
    if (descriptor.id === 'forms.measurement.inspect') Object.assign(request,{occasionId:7,formId:42});
    if (descriptor.id === 'forms.save') {
        const contacts = '11111111-1111-4111-8111-111111111112';
        const visit = '11111111-1111-4111-8111-111111111113';
        Object.assign(request, {occasionId:7, commandId:UUID, form:{
            id:42, expected_aggregate_version:3, expected_product_versions:{}, expected_product_type_versions:{},
            client_capabilities:['form_pages_v1'],
            pages:[{id:contacts, order:0, title:'Contact'}, {id:visit, order:1, title:'Your visit'}],
            form_fields:[
                {id:71, page_id:contacts, type:'email', title:'Email', description:null,
                    is_required:true, is_hidden:false, is_ticket_field:false, order:0},
                {page_id:visit, type:'text', title:'When do you plan to arrive?', description:null,
                    is_required:false, is_hidden:false, is_ticket_field:false, order:1},
                {page_id:visit, type:'contribution', title:'Support the workshop', description:null,
                    is_required:false, is_hidden:false, is_ticket_field:false, order:2,
                    data:{contribution:{basis:'fixed',presentation:'both',presets:[50,100,150],max:200,step:10,allowCustom:true}}},
            ],
        }});
    }
    if (['units.websiteConsent.export','units.websiteConsent.disable'].includes(descriptor.id)) Object.assign(request,{bindingId:UUID,expectedVersion:2});
    if (descriptor.id === 'forms.embedCode') Object.assign(request,{occasionId:7,formId:42,language:'en'});
    if (descriptor.id === 'songs.save') Object.assign(request,{occasionId:7,expectedVersion:null,information:{title:'Opening song',description:'<p>Sing together</p>',type:'song',isHidden:false,order:1,data:null}});
    if (descriptor.id === 'images.upload') Object.assign(request, {
        occasionId: 7,
        filename: 'speaker.png',
        contentBase64: 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a6ZsAAAAASUVORK5CYII=',
        profile: 'portrait',
    });
    if (descriptor.id === 'webhooks.update') request.state = 'active';
    if (descriptor.id === 'webhooks.create') request.url = 'https://receiver.example.invalid/webhooks/festapp';
    if (descriptor.id === 'orders.update') request.changes = {contributionAmount:'100'};
    if (descriptor.id === 'payments.record') request.amount = '100.00';
    if (descriptor.id === 'seats.swap') { request.sourceSpotIds = [request.firstSpotId]; request.targetSpotIds = [request.secondSpotId]; }
    const response = {...schemaExample(outputSchema),ok:true};
    delete response.error;
    if (outputSchema.properties?.data) response.data = schemaExample(outputSchema.properties.data,outputSchema,'data');
    if (descriptor.id.startsWith('units.appLanding.')) Object.assign(response.data,{organizationId:1,unitId:3,enabled:true,occasionId:7,canManage:true,...(descriptor.id.endsWith('.save')?{status:'applied'}:{})});
    if (measurementSetupExamples[descriptor.id]) response.data = structuredClone(measurementSetupExamples[descriptor.id]);
    if (descriptor.id === 'images.upload') response.data = { url: 'https://img.festapp.net/images/1700000000000-example.webp' };
    if (descriptor.id === 'ticket_layouts.preview') response.data.image={mimeType:'image/png',data:'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a6ZsAAAAASUVORK5CYII='};
    if (descriptor.id === 'seats.preview_swap') {
        response.data.sourceSpotIds = [response.data.firstSpotId];
        response.data.targetSpotIds = [response.data.secondSpotId];
        const seatSchema = outputSchema.properties.data.properties.seats.items;
        response.data.seats = [response.data.firstSpotId,response.data.secondSpotId].map(spotId=>({
            ...schemaExample(seatSchema,outputSchema),spotId,orderId:null,ticketId:null,productId:null,
        }));
        response.data.orders = [];
    }
    const input = descriptor.input.safeParse(request),output=descriptor.output.safeParse(response);
    if (!input.success || !output.success) throw new Error('Invalid canonical example for '+descriptor.id+': '+JSON.stringify((!input.success?input.error:output.error).issues));
    return {request,response};
}
