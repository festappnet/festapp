import test from 'node:test';
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {execFileSync} from 'node:child_process';
import {fileURLToPath} from 'node:url';
import {policy} from '../support/measurement_fixture.js';
import {measurementManifest as frozenManifest} from '../fixtures/measurement_protocol_3/contract.mjs';
import {measurementConsent, analyticsPayload, measurementDataLayerPayload, measurementDataLayerReset, measurementManifest, sameMeasurementManifest} from '../../src/components/forms/form_measurement_contract.js';

const root=fileURLToPath(new URL('../../../',import.meta.url));
const read=path=>readFileSync(new URL('../../../'+path,import.meta.url),'utf8');

test('cross-language limits, capability projection and canonical migration are current',()=>{
    for(const script of ['generate_form_measurement_limits.py','generate_authorization_projection.py','generate_authorization_capabilities.py','assemble-form-measurement-migration.py','assemble-configuration-migration.py','assemble-form-measurement-consent-migration.py','assemble-form-measurement-consent-bridge-migration.py']){
        execFileSync('python3',['automation/'+script,'--check'],{cwd:root,stdio:'pipe'});
    }
});

test('embed is a deterministic build from the shared allowlisted payload contract',()=>{
 execFileSync(process.execPath,['web_client/scripts/build_embed.mjs','--check'],{cwd:root,stdio:'pipe'});
});

test('every supported locale has complete measurement labels in both clients',()=>{
    for(const locale of ['cs','en','sk','de','pl','uk']){
        const flutter=JSON.parse(read(`assets/translations/${locale}.json`)).FeatureFormSettings;
        const web=JSON.parse(read(`web_client/public/assets/translations/${locale}.json`)).FeatureFormSettings;
        for(const key of ['measurementConsentTitle','measurementConsentAnalyticsDescription','measurementConsentMarketing','measurementConsentMarketingDescription','measurementConsentLayout','measurementConsentLayoutBar','measurementConsentLayoutModal','measurementConsentCustomTitle','measurementConsentCustomTitleHelp','measurementConsentCustomText','measurementConsentCustomTextHelp','measurementConsentAccept','measurementConsentSave','measurementConsentClose','measurementConsentPrivacy','measurementNoDestination','measurementReady','measurementEnabled','measurementDisabled','measurementOrganizationBlocked','measurementRuntimeBlocked','measurementAdvanced','measurementTitle','gtmContainer','gtmHelp','gtmInvalid','measurementScripts','measurementScriptsHelp','measurementScriptsTooLong']){
            assert.ok(flutter[key]?.length,`${locale}.${key}`);assert.equal(flutter[key],web[key]);
        }
    }
});

test('consent state grants only strict true purposes and a boolean stays analytics only',()=>{
    assert.deepEqual(measurementConsent(true),{analytics:true,marketing:false});
    for(const input of [false,null,undefined,'true',1,{},{analytics:'true',marketing:1}]) assert.deepEqual(measurementConsent(input),{analytics:false,marketing:false});
    assert.deepEqual(measurementConsent({marketing:true,extra:true}),{analytics:false,marketing:true});
});

test('the default notice and advertising purpose name advertising in every language',()=>{
    const words={cs:/reklam/i,en:/advertising/i,sk:/reklam/i,de:/werb/i,pl:/reklam/i,uk:/реклам/i};
    for(const [locale,word] of Object.entries(words)) for(const root of ['assets','web_client/public/assets']) {
        const strings=JSON.parse(read(`${root}/translations/${locale}.json`)).FeatureFormSettings;
        for(const key of ['measurementConsentDescription','measurementConsentMarketingDescription']) assert.match(strings[key],word,`${root} ${locale}.${key}`);
    }
});


const transaction='5f0a6f4e-2f4b-4c39-9b5e-1d2c3b4a5f60';
const ticket={item_id:'product_2151',item_name:'Ticket',price:10,quantity:1,item_category:'Vstupenky',item_brand:'Letní fest'};
const funnel=event=>({event,ecommerce:{currency:'CZK',items:[ticket]}});

test('dataLayer receives exactly seven self-contained festapp_ events', () => {
    for (const event of ['view_item','add_to_cart','remove_from_cart','begin_checkout']) {
        assert.deepEqual(measurementDataLayerPayload(funnel(event)),
            {event:'festapp_'+event, ecommerce:{currency:'CZK', items:[ticket], value:10}, _clear:true});
    }
    assert.deepEqual(measurementDataLayerPayload({...funnel('add_payment_info'),ecommerce:{...funnel('x').ecommerce,payment_type:'bank_transfer'}}),
        {event:'festapp_add_payment_info', ecommerce:{currency:'CZK', items:[ticket], value:10, payment_type:'bank_transfer'}, _clear:true});
    const purchase={event:'purchase',event_id:transaction,payment_status:'pending',meta_purchase_allowed:false,user_data:{email:'buyer@example.test',phone_number:'+420777123456',city:'secret'},
        ecommerce:{transaction_id:transaction,currency:'CZK',payment_type:'bank_transfer',items:[ticket]}};
    const layer=measurementDataLayerPayload(purchase);
    assert.deepEqual(layer,{event:'festapp_purchase',event_id:transaction,payment_status:'pending',meta_purchase_allowed:false,
        ecommerce:{transaction_id:transaction,value:10,currency:'CZK',payment_type:'bank_transfer',items:[ticket]},
        user_data:{email:'buyer@example.test',phone_number:'+420777123456'},_clear:true});
    assert.deepEqual(Object.keys(layer),['event','event_id','payment_status','meta_purchase_allowed','ecommerce','user_data','_clear']);
    assert.equal(measurementDataLayerPayload({...purchase,user_data:undefined}).user_data,null,'no website contact can leak into a conversion');
    const lead={event:'generate_lead',event_id:transaction,lead_source:'waitlist',value:0,currency:'EUR',user_data:{email:'buyer@example.test'}};
    assert.deepEqual(measurementDataLayerPayload(lead),{event:'festapp_generate_lead',event_id:transaction,lead_source:'waitlist',value:0,currency:'EUR',
        user_data:{email:'buyer@example.test'},_clear:true});
    const all=JSON.stringify([...['view_item','add_to_cart','remove_from_cart','begin_checkout'].map(e=>measurementDataLayerPayload(funnel(e))),layer,measurementDataLayerPayload(lead)]);
    for (const key of ['page_type','user_type','language','form_embedded','meta_purchase_expires_at','payment_method']) assert.doesNotMatch(all,new RegExp(key));
});

test('page context, technical events and the legacy Meta companion stay on the wire only', () => {
    for (const input of [{page_type:'checkout',language:'cs'},{event:'page_view'},{event:'form_start'},{event:'form_submit_error'},{event:'form_page_view'},{event:'unknown'},
        {event:'meta_purchase',event_id:transaction,meta_purchase_allowed:true,meta_purchase_expires_at:Date.now()+60000,
            ecommerce:{transaction_id:transaction,currency:'CZK',payment_type:'card',items:[ticket]}}]) {
        assert.equal(measurementDataLayerPayload(input),null,JSON.stringify(input));
    }
    // Wire validation is unchanged for released peers.
    assert.deepEqual(analyticsPayload({event:'page_view',form_embedded:true}),{event:'page_view'});
    assert.deepEqual(analyticsPayload({page_type:'checkout',language:'cs'}),{page_type:'checkout',user_type:'b2c',language:'cs'});
    const input=funnel('view_item');measurementDataLayerPayload(input);
    assert.deepEqual(input,funnel('view_item'),'projection does not mutate the source');
});

test('one reset follows only a conversion and nulls exactly the keys it set', () => {
    const purchase=measurementDataLayerPayload({event:'purchase',event_id:transaction,meta_purchase_allowed:false,
        ecommerce:{transaction_id:transaction,currency:'CZK',payment_type:'card',items:[ticket]}});
    assert.equal(purchase.payment_status,null,'a missing status is stated, so a website value cannot reach the GA4 purchase tag');
    assert.equal(purchase.user_data,null);
    assert.deepEqual(measurementDataLayerReset(purchase),{ecommerce:null,user_data:null,event_id:null,payment_status:null,meta_purchase_allowed:null});
    const lead=measurementDataLayerPayload({event:'generate_lead',event_id:transaction,lead_source:'waitlist',value:0,currency:'CZK'});
    assert.deepEqual(measurementDataLayerReset(lead),{user_data:null,event_id:null,lead_source:null,value:null,currency:null},
        'a lead never resets a website ecommerce, payment_status or meta_purchase_allowed');
    for (const event of ['festapp_view_item','festapp_add_to_cart','festapp_remove_from_cart','festapp_begin_checkout','festapp_add_payment_info','purchase',undefined])
        assert.equal(measurementDataLayerReset({event,ecommerce:{}}),null,event);
    assert.equal(measurementDataLayerReset({event:'festapp_purchase'}),null,'nothing set, nothing reset');
    assert.equal(measurementDataLayerReset(null),null);
});

test('current wire events survive a pre-change protocol 3 receiver during a rolling upgrade', async () => {
    const previous = await import('../fixtures/measurement_protocol_3/contract.mjs');
    for (const event of ['page_view', 'form_start', 'form_submit_error']) {
        const wire = analyticsPayload({event});
        assert.deepEqual(previous.analyticsPayload(wire), wire);
        assert.equal(measurementDataLayerPayload(wire), null, 'a new receiver no longer publishes it');
    }
    const cash = analyticsPayload({event:'add_payment_info',ecommerce:{currency:'CZK',payment_type:'bank_transfer',payment_method:'cash',items:[ticket]}});
    assert.equal(cash.ecommerce.payment_method,'cash');
    assert.equal(previous.analyticsPayload(cash).ecommerce.payment_type,'bank_transfer','a released receiver keeps cash as a transfer');
});

// New scope fields fail closed with frozen peers; no version is manufactured.
test('semantic scope survives current projection and mismatched frozen peers stay inactive',()=>{
 const input={...policy,consent_revision:'a'.repeat(32)};
 const current=measurementManifest(input,'summer');
 assert.equal(current.consent_revision,input.consent_revision);
 assert.equal(sameMeasurementManifest(current,measurementManifest(input,'summer')),true);
 assert.equal(sameMeasurementManifest(current,frozenManifest(input,'summer')),false);
 assert.equal(sameMeasurementManifest(current,{...current,consent_revision:'b'.repeat(32)}),false);
 assert.equal(measurementManifest({...input,consent_revision:'bad'},'summer'),null);
 assert.equal(measurementManifest(policy,'summer').consent_revision,undefined);
});

test('order-time purchase carries valid status and compatible cash details to the dataLayer', async () => {
    const id='5f0a6f4e-2f4b-4c39-9b5e-1d2c3b4a5f60';
    const purchase=status=>({event:'purchase',event_id:id,payment_status:status,meta_purchase_allowed:false,
        ecommerce:{transaction_id:id,currency:'CZK',value:100,payment_type:'bank_transfer',items:[{item_id:'product_1',item_name:'Ticket',price:100,quantity:1}]}});
    assert.equal(analyticsPayload(purchase('pending')).payment_status,'pending');
    assert.equal(analyticsPayload(purchase('paid')).payment_status,'paid');
    assert.equal('payment_status' in analyticsPayload(purchase('refunded')),false,'unknown status is dropped');
    assert.equal('payment_status' in analyticsPayload({...purchase('paid'),event:'meta_purchase',meta_purchase_allowed:true,meta_purchase_expires_at:Date.now()+60000}),false,
        'the legacy Meta companion carries no payment status');
    const cash=purchase('pending');cash.ecommerce.payment_method='cash';
    assert.equal(analyticsPayload(cash).ecommerce.payment_type,'bank_transfer','the released payment type stays compatible');
    assert.equal(analyticsPayload(cash).ecommerce.payment_method,'cash','cash is an additive purchase detail');
    const previous = await import('../fixtures/measurement_protocol_3/contract.mjs');
    const legacyCash = previous.analyticsPayload(analyticsPayload(cash));
    assert.equal(legacyCash.event, 'purchase', 'released peers keep the cash purchase event');
    assert.equal(legacyCash.ecommerce.transaction_id, id);
    assert.equal(legacyCash.ecommerce.payment_type, 'bank_transfer');
    cash.ecommerce.payment_type='card';
    assert.equal('payment_method' in analyticsPayload(cash).ecommerce,false,'a card purchase cannot carry the cash detail');
    const layer=measurementDataLayerPayload(purchase('pending'));
    assert.equal(layer.payment_status,'pending');
    assert.equal(layer.meta_purchase_allowed,false);
    cash.ecommerce.payment_type='bank_transfer';
    const cashLayer=measurementDataLayerPayload(cash);
    assert.equal(cashLayer.ecommerce.payment_type,'cash','the dataLayer names cash directly');
    assert.equal('payment_method' in cashLayer.ecommerce,false);
    for (const payment_type of ['card','free']) assert.equal(measurementDataLayerPayload({...purchase('paid'),ecommerce:{...purchase('paid').ecommerce,payment_type}}).ecommerce.payment_type,payment_type);
    assert.equal(analyticsPayload({...purchase('paid'),ecommerce:{...purchase('paid').ecommerce,payment_type:'cash'}}),null,'cash is never a wire payment type');
});
