import test from 'node:test';
import assert from 'node:assert/strict';
import vm from 'node:vm';
import {readFileSync} from 'node:fs';
import {createHash} from 'node:crypto';
import {preset} from '../../../integrations/measurement/build_gtm_preset.mjs';
const root=new URL('../../../',import.meta.url),cv=preset.containerVersion;
const parameters=object=>Object.fromEntries((object.parameter??[]).map(entry=>[entry.key,entry]));
const simple=object=>Object.fromEntries((object.parameter??[]).filter(entry=>'value'in entry).map(entry=>[entry.key,entry.type==='BOOLEAN'?entry.value==='true':entry.value]));
// GA4 receives standard names; Festapp pushes them with the festapp_ prefix.
const eventNames=['view_item','add_to_cart','remove_from_cart','begin_checkout','add_payment_info','generate_lead','purchase'];
const ecommerceEvents=['view_item','add_to_cart','remove_from_cart','begin_checkout','add_payment_info','purchase'];
const contactEvents=['generate_lead','purchase'];
const layerEvent=name=>'festapp_'+name;
const clean=value=>JSON.parse(JSON.stringify(value));
const get=(object,path)=>path.split('.').reduce((value,key)=>value?.[key],object);

// Resolve generated GTM variables against an event snapshot. Actual GTM import
// and native consent/SDK behavior are validated separately, never assumed here.
function resolver(event,layer={},overrides={}) {
 const values={Event:event,...overrides},vars=new Map(cv.variable.map(value=>[value.name,value]));
 const read=name=>{
  if(Object.hasOwn(values,name))return values[name];
  if(name==='_event')return event;
  const variable=vars.get(name);assert.ok(variable,'known reference '+name);
  const params=simple(variable);
  if(variable.type==='v')return get(layer,params.name);
  if(variable.type==='c')return params.value;
  if(variable.type==='jsm') {
   const source=params.javascript.replace(/\{\{([^}]+)\}\}/g,(_,key)=>JSON.stringify(read(key))??'undefined');
   return vm.runInNewContext('('+source+')()',{});
  }
  throw Error('Unsupported variable in projection test '+variable.type);
 };
 return read;
}
const triggerMatches=(trigger,event,layer)=>{
 const read=resolver(event,layer);
 return [...trigger.customEventFilter,...(trigger.filter??[])].every(filter=>{
  const args=Object.fromEntries(filter.parameter.map(param=>[param.key,param.value]));
  return String(read(args.arg0.slice(2,-2)))===args.arg1;
 });
};
const conversionLayer=()=>({meta_purchase_allowed:true,
 ecommerce:{currency:'CZK',value:200,transaction_id:'order',items:[{item_id:'product_1',quantity:2,price:100,email:'never-export'}]},
 user_data:{email:'buyer@example.test',phone_number:'+420777123456'},currency:'CZK',value:0,lead_source:'free_registration',event_id:'lead-id'});

test('paused import owns one folder, constants, valid references and scoped event triggers',()=>{
 assert.equal(cv.tag.length,15);assert.ok(cv.tag.every(tag=>tag.paused));
 assert.deepEqual(cv.folder,[{folderId:'1',name:'Festapp'}]);
 for(const item of [...cv.tag,...cv.trigger,...cv.variable])assert.equal(item.parentFolderId,'1');
 for(const trigger of cv.trigger){
  assert.equal(trigger.type,'CUSTOM_EVENT');assert.equal(triggerMatches(trigger,'native_event',conversionLayer()),false);
  for(const name of eventNames)assert.equal(triggerMatches(trigger,name,conversionLayer()),false,'a native website '+name+' never fires Festapp tags');
 }
 assert.doesNotMatch(JSON.stringify({tags:cv.tag,triggers:cv.trigger,variables:cv.variable}),/form_embedded|page_type|user_type|language|meta_purchase'|form_page_view|form_start|form_submit_error/);
 assert.ok(cv.tag.every(tag=>tag.firingTriggerId.every(id=>cv.trigger.some(trigger=>trigger.triggerId===id))));
 const names=new Set([...cv.variable.map(variable=>variable.name),'Event','_event']);
 const config=JSON.stringify({tags:cv.tag,triggers:cv.trigger,variables:cv.variable});
 for(const [,name]of config.matchAll(/\{\{([^}]+)\}\}/g))assert.ok(names.has(name),name);
 assert.equal(cv.variable.filter(variable=>variable.type==='c').length,5);
 for(const tag of cv.tag){const p=simple(tag);for(const key of ['measurementIdOverride','conversionId','conversionLabel','pixelId'])if(p[key])assert.match(p[key],/^\{\{.+\}\}$/);}
 assert.ok(cv.tag.every(tag=>tag.type!=='html'));
 assert.doesNotMatch(JSON.stringify(preset),/GTM-W9WRHWT9|6402899907|285468732/);
 assert.deepEqual(JSON.parse(readFileSync(new URL('integrations/measurement/festapp-host-gtm.json',root),'utf8')),preset);
});
test('GA4 uses fixed per-event names and ecommerce only on ecommerce events',()=>{
 const ga=cv.tag.filter(tag=>tag.type==='gaawe');assert.equal(ga.length,7);
 assert.deepEqual(ga.map(tag=>simple(tag).eventName).sort(),[...eventNames].sort());
 for(const tag of ga){const p=simple(tag),event=p.eventName;
  assert.equal(p.sendEcommerceData,ecommerceEvents.includes(event));
  assert.equal(tag.firingTriggerId.length,1);
  const trigger=cv.trigger.find(trigger=>trigger.triggerId===tag.firingTriggerId[0]);
  assert.equal(triggerMatches(trigger,layerEvent(event),{}),true);
  assert.equal(triggerMatches(trigger,event,{}),false);
  if(p.sendEcommerceData)assert.equal(p.getEcommerceDataFrom,'dataLayer');
 }
 const purchase=ga.find(tag=>simple(tag).eventName==='purchase');
 assert.ok(parameters(purchase).eventSettingsTable.list.some(row=>row.map.some(field=>field.value==='payment_status')),'purchase keeps payment_status');
});
test('native Google tags use built-in consent; Meta explicitly requires ad_storage',()=>{
 for(const tag of cv.tag){
  if(['gaawe','awct'].includes(tag.type))assert.deepEqual(tag.consentSettings,{consentStatus:'NOT_NEEDED'});
  else assert.deepEqual(tag.consentSettings,{consentStatus:'NEEDED',consentType:{type:'LIST',list:[{type:'TEMPLATE',value:'ad_storage'}]}});
 }
});
test('Google contact mapping is native/manual and present only on conversion tags',()=>{
 const upd=cv.variable.find(variable=>variable.type==='awec');assert.ok(upd);assert.deepEqual(simple(upd),{mode:'MANUAL',email:'{{cjs - Festapp - email}}',phone_number:'{{cjs - Festapp - phone}}'});
 assert.doesNotMatch(JSON.stringify(upd),/dom|selector|autoDetect/i);
 for(const tag of cv.tag.filter(tag=>['gaawe','awct'].includes(tag.type))){
  const list=parameters(tag).eventSettingsTable?.list??[];
  const hasContact=list.some(row=>row.map.some(field=>field.key==='parameter'&&field.value==='user_data'));
  assert.equal(hasContact,tag.type==='awct'||contactEvents.includes(simple(tag).eventName));
 }
});
test('Ads Registration excludes waitlist and opening-interest leads',()=>{
 const ads=cv.tag.filter(tag=>tag.type==='awct');assert.equal(ads.length,2);
 const registration=ads[0];assert.ok(registration.name.endsWith('Registrace'));
 const trigger=cv.trigger.find(trigger=>trigger.triggerId===registration.firingTriggerId[0]);
 for(const lead_source of ['free_registration','waitlist','sale_opening_notification'])
  assert.equal(triggerMatches(trigger,'festapp_generate_lead',{lead_source}),lead_source==='free_registration');
 assert.equal(triggerMatches(trigger,'festapp_purchase',{lead_source:'free_registration'}),false);
 assert.equal(triggerMatches(trigger,'generate_lead',{lead_source:'free_registration'}),false);
 const generic=cv.trigger.find(trigger=>trigger.name==='event - Festapp - festapp_generate_lead');
 for(const lead_source of ['free_registration','waitlist','sale_opening_notification'])assert.equal(triggerMatches(generic,'festapp_generate_lead',{lead_source}),true);
});
test('contact projections retain Google E.164 and transform only Meta, with event/host scoping',()=>{
 const layer=conversionLayer();
 for(const event of contactEvents.map(layerEvent)){const read=resolver(event,layer);assert.equal(read('cjs - Festapp - email'),'buyer@example.test');assert.equal(read('cjs - Festapp - phone'),'+420777123456');assert.equal(read('cjs - Festapp - Meta phone'),'420777123456');}
 for(const event of eventNames.filter(event=>!contactEvents.includes(event)).map(layerEvent))assert.equal(resolver(event,layer)('cjs - Festapp - email'),undefined);
 for(const event of contactEvents)assert.equal(resolver(event,layer)('cjs - Festapp - phone'),undefined,'a native website '+event+' never supplies Festapp contacts');
 for(const phone_number of [undefined,'777123456','+not-a-number','+0123456789'])assert.equal(resolver('festapp_generate_lead',{...layer,user_data:{phone_number}})('cjs - Festapp - Meta phone'),undefined);
 assert.equal(layer.user_data.phone_number,'+420777123456','source is never rewritten');
});
test('Meta projection is allowlisted and generic/lead events cannot inherit ecommerce/contact',()=>{
 const layer=conversionLayer();
 assert.deepEqual(clean(resolver('festapp_view_item',layer)('cjs - Festapp - Meta properties')),{currency:'CZK',value:200,contents:[{id:'product_1',quantity:2,item_price:100}]});
 assert.deepEqual(clean(resolver('festapp_generate_lead',layer)('cjs - Festapp - Meta properties')),{currency:'CZK',value:0,content_category:'free_registration'});
 assert.deepEqual(clean(resolver('native_event',layer)('cjs - Festapp - Meta properties')),{});
 assert.deepEqual(clean(resolver('view_item',layer)('cjs - Festapp - Meta properties')),{},'a native website view_item is not a Festapp event');
 assert.equal(resolver('festapp_view_item',layer)('cjs - Festapp - lead value'),undefined);
 assert.equal(resolver('generate_lead',layer)('cjs - Festapp - lead value'),undefined);
 assert.equal(resolver('festapp_generate_lead',layer)('cjs - Festapp - lead value'),0);
 assert.doesNotMatch(JSON.stringify(resolver('festapp_view_item',layer)('cjs - Festapp - Meta properties')),/email|never-export|phone/);
});
test('official Meta template keeps upstream executable/permissions and genuine gallery identity',()=>{
 const template=cv.customTemplate[0],source=readFileSync(new URL('integrations/measurement/vendor/meta-pixel/template.tpl',root),'utf8');
 const provenance=JSON.parse(readFileSync(new URL('integrations/measurement/vendor/meta-pixel/provenance.json',root),'utf8'));
 assert.equal(createHash('sha256').update(source).digest('hex'),provenance.templateSha256);
 assert.equal(template.galleryReference.version,provenance.commit);assert.equal(provenance.version,'2.0.9');
 assert.equal(template.galleryReference.host,'github.com');assert.match(template.galleryReference.signature,/^[a-f0-9]{64}$/);
 for(const section of ['SANDBOXED_JS_FOR_WEB_TEMPLATE','TEMPLATE_PARAMETERS','WEB_PERMISSIONS']){
  const part=text=>text.split('___'+section+'___')[1].split(/___[A-Z_]+___/)[0].trim();
  if(section==='SANDBOXED_JS_FOR_WEB_TEMPLATE')assert.equal(part(template.templateData),part(source),section+' is unmodified');
  else assert.deepEqual(JSON.parse(part(template.templateData)),JSON.parse(part(source)),section+' is unchanged after GTM serialization');
 }
 assert.equal(cv.tag.filter(tag=>tag.type==='cvt_0_'+template.templateId).length,6);
});
test('Meta matching inputs belong only to Lead; CAPI and automatic ecommerce stay off',()=>{
 const tags=cv.tag.filter(tag=>tag.type.startsWith('cvt_'));
 assert.deepEqual(tags.map(tag=>simple(tag).standardEventName).sort(),['ViewContent','AddToCart','InitiateCheckout','AddPaymentInfo','Lead','Purchase'].sort());
 for(const tag of tags){const p=simple(tag),contact=['Lead','Purchase'].includes(p.standardEventName);
  assert.equal(p.optInMetaCAPI,false);assert.equal(p.enhancedEcommerce,false);assert.equal(p.useGA4Ecommerce,false);
  assert.equal(p.advancedMatching,contact);assert.equal(Boolean(parameters(tag).advancedMatchingList),contact);
  assert.equal(p.eventId,p.standardEventName==='Purchase'?'{{dl.ecommerce.transaction_id}}':undefined);
 }
});

function templateData(tag,event,layer){
 const read=resolver(event,layer),replace=value=>value.replace(/\{\{([^}]+)\}\}/g,(_,name)=>String(read(name)??''));
 const resolve=param=>{
  if(param.type==='BOOLEAN')return param.value==='true';
  if(param.type==='MAP')return Object.fromEntries(param.map.map(entry=>[entry.key,resolve(entry)]));
  if(param.type==='LIST')return param.list.map(resolve);
  const exact=param.value.match(/^\{\{([^}]+)\}\}$/);return exact?read(exact[1]):replace(param.value);
 };
 return Object.fromEntries(tag.parameter.map(param=>[param.key,resolve(param)]));
}
// Execute pristine upstream sandboxed JavaScript. Only public GTM/SDK I/O is
// modeled; this does not assert Meta network delivery or replace real GTM import.
function metaHarness({hasPixel=true,builderGate=false}={}){
 const calls=[],scripts=[],globals={};let success=0,failure=0;
 const set=(path,value)=>{const parts=path.split('.');const key=parts.pop();let current=globals;for(const part of parts)current=current[part]??={};current[key]=value;};
 const lookup=path=>get(globals,path);
 const fbq=(...args)=>{calls.push(args);if(args[0]==='gateCheck'){const callback=builderGate?args[2]:args[3];callback?.(args[1],args.at(-1));}};
 if(hasPixel)globals.fbq=fbq;
 const source=cv.customTemplate[0].templateData.split('___SANDBOXED_JS_FOR_WEB_TEMPLATE___')[1].split('___WEB_PERMISSIONS___')[0];
 const apis={createQueue:path=>{const array=[];set(path,array);return value=>array.push(value);},
  callInWindow:(path,...args)=>{const parts=path.split('.'),name=parts.pop(),parent=parts.length?lookup(parts.join('.')):globals;return parent?.[name]?.apply(parent,args);},
  aliasInWindow:(alias,path)=>set(alias,lookup(path)),copyFromWindow:lookup,setInWindow:(path,value)=>{set(path,value);return true;},
  injectScript:(url,onSuccess)=>{scripts.push(url);if(url.includes('fbevents.js')&&hasPixel)onSuccess();},
  makeTableMap:(list,key,value)=>Object.fromEntries(list.map(row=>[row[key],row[value]])),makeNumber:Number,
  getType:value=>Array.isArray(value)?'array':value===null?'null':typeof value,
  copyFromDataLayer:()=>({user_data:{email_address:'never-export'},items:[{item_id:'native'}]}),
  Math,logToConsole:()=>{},getUrl:()=> 'https://organizer.example/tickets',
 };
 return {calls,scripts,globals,get success(){return success},get failure(){return failure},run(data){
  vm.runInNewContext('(function(){'+source+'})()',{require:name=>{assert.ok(name in apis,name);return apis[name];},data:{...data,gtmOnSuccess:()=>success++,gtmOnFailure:()=>failure++}});
 }};
}
test('real Meta template uses lead matching and never opts into CAPI',()=>{
 const harness=metaHarness(),tag=cv.tag.find(tag=>tag.name==='Meta Pixel - Festapp - Lead');
 harness.run(templateData(tag,'festapp_generate_lead',conversionLayer()));
 const event=harness.calls.find(call=>call[0]==='trackSingle');
 assert.deepEqual(clean(event),['trackSingle','000000000000000','Lead',{currency:'CZK',value:0,content_category:'free_registration'}]);
 assert.ok(harness.calls.some(call=>call[0]==='init'&&call[2].em==='buyer@example.test'&&call[2].ph==='420777123456'));
 assert.ok(harness.calls.every(call=>call[0]!=='optinMetaEnabledCapi'));assert.equal(harness.success,1);
 assert.doesNotMatch(JSON.stringify(harness.calls),/never-export|native/);
});
test('real Meta template retains zero-valued lead and public tags supply no matching data',()=>{
 const harness=metaHarness();
 for(const [name,event]of [['Lead','festapp_generate_lead'],['ViewContent','festapp_view_item']]){
  const data=templateData(cv.tag.find(tag=>tag.name==='Meta Pixel - Festapp - '+name),event,conversionLayer());
  harness.run(data);
 }
 const lead=harness.calls.find(call=>call[0]==='trackSingle'&&call[2]==='Lead');
 assert.deepEqual(clean(lead[3]),{currency:'CZK',value:0,content_category:'free_registration'});
 assert.equal(harness.calls.filter(call=>call[0]==='trackSingle').length,2);
 assert.equal(harness.calls.some(call=>call[0]==='trackSingle'&&call[2]==='PageView'),false);
});
test('real template can queue a missing SDK and CAPI opt-out is not a no-dependencies claim',()=>{
 const tag=cv.tag.find(tag=>tag.name==='Meta Pixel - Festapp - ViewContent'),data=templateData(tag,'festapp_view_item',conversionLayer());
 const queued=metaHarness({hasPixel:false});queued.run(data);
 assert.equal(typeof queued.globals.fbq,'function');assert.ok(queued.globals.fbq.queue.some(args=>args[0]==='trackSingle'));
 assert.ok(queued.scripts.includes('https://connect.facebook.net/en_US/fbevents.js'));
 const builder=metaHarness({builderGate:true});builder.run(data);
 assert.ok(builder.scripts.some(url=>url.startsWith('https://cdn.jsdelivr.net/')));
 assert.ok(builder.calls.every(call=>call[0]!=='optinMetaEnabledCapi'));
});

test('paid Pixel Purchase uses the server fact UUID as eventID',()=>{
 const harness=metaHarness(),tag=cv.tag.find(tag=>tag.name==='Meta Pixel - Festapp - Purchase');
 const layer=conversionLayer();layer.ecommerce.transaction_id='50c990cf-c85d-4539-b856-9f9c4ccce0a8';
 harness.run(templateData(tag,'festapp_purchase',layer));
 const call=harness.calls.find(call=>call[0]==='trackSingle'&&call[2]==='Purchase');
 assert.deepEqual(clean(call[4]),{eventID:layer.ecommerce.transaction_id});
 assert.equal(call[3].value,200); assert.equal(call[3].currency,'CZK');
});

test('Pixel Purchase fires only when meta_purchase_allowed is true; GA4 and Ads always receive the purchase',()=>{
 const layer=conversionLayer();layer.meta_purchase_allowed=false;
 const fires=(tag,event)=>tag.firingTriggerId.some(id=>triggerMatches(cv.trigger.find(t=>t.triggerId===id),event,layer));
 const pixel=cv.tag.find(t=>t.name==='Meta Pixel - Festapp - Purchase');
 assert.equal(fires(pixel,'festapp_purchase'),false);
 const google=cv.tag.filter(t=>['gaawe','awct'].includes(t.type)&&fires(t,'festapp_purchase'));
 assert.deepEqual(google.map(t=>t.name).sort(),['GA4 - Festapp - purchase','GAds - Festapp - Purchase']);
 layer.meta_purchase_allowed=true;assert.equal(fires(pixel,'festapp_purchase'),true);
 for(const event of ['purchase','meta_purchase','festapp_meta_purchase'])assert.ok(cv.tag.every(t=>!fires(t,event)),event);
 assert.equal(cv.tag.filter(t=>!['gaawe','awct'].includes(t.type)).some(t=>simple(t).standardEventName==='Purchase'&&t.firingTriggerId.length!==1),false);
});

test('GA4 maps Unit attribution without defaults that replace host URLs',()=>{
 for(const path of ['page_location','page_referrer']) {
  const variable=cv.variable.find(v=>v.name==='dl.'+path);
  assert.ok(variable,path);
  assert.deepEqual(simple(variable),{dataLayerVersion:'2',setDefaultValue:false,name:path});
  for(const tag of cv.tag.filter(t=>t.type==='gaawe')) {
   const row=parameters(tag).eventSettingsTable.list.find(r=>r.map.some(f=>f.key==='parameter'&&f.value===path));
   assert.ok(row,tag.name+' '+path);
   const reference=row.map.find(f=>f.key==='parameterValue').value.slice(2,-2);
   assert.equal(resolver('festapp_view_item',{})(reference),undefined,'host omits attribution rather than supplying an empty URL');
   const url=path==='page_location'?'https://tickets.example/form/concert?utm_source=newsletter':'https://organizer.example/';
   assert.equal(resolver('festapp_view_item',{[path]:url})(reference),url);
  }
 }
});
test('Meta Lead content_category distinguishes each supported lead source',()=>{
 for(const lead_source of ['free_registration','waitlist','sale_opening_notification']) {
  const layer={...conversionLayer(),lead_source};
  assert.equal(resolver('festapp_generate_lead',layer)('cjs - Festapp - Meta properties').content_category,lead_source);
  const harness=metaHarness(),tag=cv.tag.find(t=>t.name==='Meta Pixel - Festapp - Lead');
  harness.run(templateData(tag,'festapp_generate_lead',layer));
  assert.equal(harness.calls.find(c=>c[0]==='trackSingle')[3].content_category,lead_source);
  assert.equal(resolver('festapp_purchase',layer)('cjs - Festapp - Meta properties').content_category,undefined);
 }
});

test('measurement documentation matches the runtime protocol, family selection and campaign allowlist',async t=>{
 const {campaignKeys,measurementProtocol}=await import('../../src/components/forms/form_measurement_contract.js');
 const doc=readFileSync(new URL('docs/integrations/form-datalayer.md',root),'utf8');
 await t.test('T1: explicit selection of event family',()=>{
  assert.doesNotMatch(doc,/not a string-valued switch/);
  assert.match(doc,/FESTAPP_DATALAYER_VERSION=2/);
 });
 await t.test('T2: saved consent exception for card returns',()=>assert.match(doc,/saved local form choice granting analytics or marketing/));
 const list=doc.slice(doc.indexOf('(`campaignKeys`'),doc.indexOf('Each value',doc.indexOf('(`campaignKeys`')));
 await t.test('T11: complete campaign allowlist',()=>assert.deepEqual([...list.matchAll(/`([^`]+)`/g)].map(m=>m[1]).filter(k=>k!=='campaignKeys'),campaignKeys));
 const embed=readFileSync(new URL('docs/integrations/embedded-checkout.md',root),'utf8');
 await t.test('T12: current measurement protocol',()=>{
  assert.doesNotMatch(embed,/Měření používá protokol 2/);
  assert.ok(embed.includes('Měřicí komunikace používá protocol '+measurementProtocol));
 });
 const readme=readFileSync(new URL('integrations/measurement/README.md',root),'utf8');
 await t.test('T10: legacy companion still supported',()=>assert.doesNotMatch(readme,/no longer published to any dataLayer/));
});
