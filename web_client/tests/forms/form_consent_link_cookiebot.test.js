import test from 'node:test';
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {build} from 'esbuild';
import {JSDOM, CookieJar} from 'jsdom';
import {controlConsentPoll, flushConsentMessages} from '../support/consent_link_poll.js';

import {cookiebotFixture, cookiebotConfig, consentRevision} from '../support/cookiebot_fixture.js';

// Modeled Cookiebot SDK, generated website helper, Klaro and FormMeasurementSession
// over asynchronous postMessage. No remote CMP runtime is loaded.
const bundle = await build({stdin:{contents:`
import {startMeasurementConsent} from './src/components/forms/form_measurement_cmp.js';
import {FormMeasurementSession} from './src/components/forms/form_measurement_session.js';
import {LocalizationService} from './src/services/localization_service.js';
window.startLinkedForm = (translations, policySource, transport, includePurchaseConsent = true) => {
 LocalizationService.translations = translations;
 const model = {link:'test', data:{}};
 const consentSource = {connect:(policy, notify) => {
  const cleanup = startMeasurementConsent({model, includePurchaseConsent, setConsent:notify, host:document.querySelector('main')});
  return () => cleanup();
 }};
 const session = new FormMeasurementSession({model, transport, consentSource, entryAllowed:true, policySource});
 session.start();
 return session;
};`,resolveDir:new URL('../../',import.meta.url).pathname},bundle:true,write:false,format:'iife',platform:'browser'});
const translations = JSON.parse(readFileSync(new URL('../../../assets/translations/cs.json',import.meta.url)));
const settle = (ms=30) => new Promise(resolve => setTimeout(resolve, ms));
const none = {analytics:false, marketing:false}, both = {analytics:true, marketing:true};
const HOST = 'https://host.example', PRODUCT = 'https://tickets.example';
const basePolicy = () => ({enabled:true, organization_allowed:true, runtime_supported:true, eligible:true, organization:1, unit:2,
 runtime_origin:'https://festapp-measurement-unit-2.pages.dev', measurement_consent_bridge:true, privacy_url:'https://organizer.example/privacy',
 approved_hosts:[HOST], measurement_protocol:3, form_link:'test', profile:'gtm-v1', required_purposes:['analytics','marketing'],
 consent_revision:consentRevision, processing_revision:'rev-1', runtime_revision:1, policy_revision:1, valid_for_seconds:60});

async function website({input=cookiebotConfig,blocking='auto'}={}) {
 const dom = new JSDOM('<a data-festapp-consent-link target="_blank" href="https://tickets.example/form/test">Koupit</a>', {url:HOST,runScripts:'outside-only',pretendToBeVisual:true});
 const win = dom.window;
 const poll = controlConsentPoll(win);
 const cmp = await cookiebotFixture(win,{blocking});
 let leasePulse;const interval=win.setInterval.bind(win);
 win.setInterval=(fn,ms,...args)=>{if(ms===20000)leasePulse=fn;return interval(fn,ms,...args);};
 const script=win.document.createElement('script');script.src=PRODUCT+'/embed.js';
 script.setAttribute('data-festapp-consent',JSON.stringify(input));
 Object.defineProperty(win.document,'currentScript',{value:script});
 win.eval(readFileSync(new URL('../../public/embed.js',import.meta.url),'utf8'));
 return {win, poll, renewLease:()=>leasePulse?.(), cmp:cmp.cmp, loader:cmp.script, store:cmp.store, choose:cmp.choose, renew:cmp.renew, requests:[], sent:[], closed:false, close() { win.dispatchEvent(new win.Event('pagehide')); win.close(); }};
}
function transportLog() {
 const log = {activations:[], stops:0, updates:[], renews:[]};
 log.transport = {
  selection:() => 'runtime',
  activate(grant) { log.activations.push({consent:{...grant.consent}, leaseId:grant.leaseId, expiresAt:grant.expiresAt}); grant.onReady(); },
  stop() { log.stops++; },
  updateConsent(value) { log.updates.push({analytics:value.analytics, marketing:value.marketing}); },
  renew(deadline) { log.renews.push(deadline); },
  track:() => true,
 };
 return log;
}
// Opens the form from a click on the website, like a real visitor.
function linkedForm(site, {jar = new CookieJar(), policy = basePolicy(), opener = true, includePurchaseConsent = true} = {}) {
 const dom = new JSDOM('<html lang="cs"><body style="overflow:auto"><main></main></body></html>',
  {url:PRODUCT + '/form/test', referrer:HOST + '/event', cookieJar:jar, runScripts:'outside-only', pretendToBeVisual:true});
 const win = dom.window, grants = [];
 const form = {win, grants, policy, closed:false, poll:controlConsentPoll(win)};
 const clone = data => JSON.parse(JSON.stringify(data));
 const hostProxy = {get closed() { return site.closed; }, postMessage(data, origin) {
  if (origin !== HOST || site.closed) return;
  site.requests.push(clone(data));
  setTimeout(() => site.win.dispatchEvent(new site.win.MessageEvent('message', {source:childProxy, origin:PRODUCT, data:clone(data)})), 0);
 }};
 const childProxy = {get closed() { return form.closed; }, postMessage(data, origin) {
  if (origin !== PRODUCT || form.closed) return;
  site.sent.push(clone(data));
  setTimeout(() => form.deliver(data), 0);
 }};
 form.deliver = data => { if (!form.closed) win.dispatchEvent(new win.MessageEvent('message', {source:site.unloading ? null : hostProxy, origin:HOST, data:clone(data)})); };
 if (opener) {
  site.win.open = () => childProxy;
  site.win.document.querySelector('a').dispatchEvent(new site.win.MouseEvent('click', {bubbles:true, cancelable:true}));
  win.name = 'festapp-consent-link-00000000-0000-0000-0000-000000000000';
  win.opener = hostProxy;
 }
 win.eval(bundle.outputFiles[0].text);
 form.log = transportLog();
 const transport = {...form.log.transport, activate:grant => { form.log.transport.activate(grant); }};
 form.session = win.startLinkedForm(translations, () => form.policy, transport, includePurchaseConsent);
 // The session reports consent to the transport; read it there, like the runtime does.
 form.consent = () => { const s = form.session; return {analytics:s.consent.analytics, marketing:s.consent.marketing}; };
 form.notice = () => !!win.document.querySelector('.cookie-modal-notice');
 form.fab = () => win.document.querySelector('.festapp-consent-fab');
 form.close = () => { form.closed = true; form.session.dispose(); win.close(); };
 return form;
}
// Ready once the session has a manifest and the first website answer (if any) was applied.
const ready = async form => {
 for (let i = 0; i < 100 && !form.session.manifest; i++) await settle(10);
 for (let i = 0; i < 100 && form.win.document.querySelector('.festapp-consent-fab')?.hidden !== false && !form.notice(); i++) await settle(10);
 await settle(100);
};

test('Cookiebot link: a saved website choice reaches the transport with its lease and writes no cookie', async () => {
 const site = await website(), form = (site.choose(both), linkedForm(site));
 try {
  await ready(form);
  assert.deepEqual(form.consent(), both);
  assert.equal(form.notice(), false); assert.equal(form.fab().hidden, false);
  const active = form.log.activations.at(-1);
  assert.equal(typeof active.leaseId, 'string', 'the grant is bound to the source lease');
  assert.deepEqual(form.log.updates.at(-1), both, 'the transport receives the imported choice');
  assert.ok(active.expiresAt <= Date.now() + 60000, 'transport never outlives the source lease');
  assert.equal(form.win.document.cookie, '', 'the import writes no cookie');
 } finally { form.close(); site.close(); }
});

// A: a changed processing scope mid-visit ends the import for good.
const changes = {
 processing_revision:p => { p.processing_revision = 'rev-2'; },
 policy_revision:p => { p.policy_revision = 2; },
 runtime_revision:p => { p.runtime_revision = 2; },
 bridge_disabled:p => { p.measurement_consent_bridge = false; p.processing_revision = 'rev-2'; },
 host_removed:p => { p.approved_hosts = ['https://other.example']; p.processing_revision = 'rev-2'; },
};
for (const [name, change] of Object.entries(changes)) test(`Cookiebot link: ${name} mid-visit ends the import, denies the transport and never re-imports`, async () => {
 const site = await website(); site.choose(none); site.choose(both);
 const form = linkedForm(site);
 try {
  await ready(form);
  assert.deepEqual(form.consent(), both);
  const requests = site.requests.filter(m => m.type === 'request').length;
  const stops = form.log.stops;
  change(form.policy);
  await form.session.refresh(); await settle(60);
  assert.ok(form.log.stops > stops, 'the old grant is stopped');
  assert.deepEqual(form.consent(), none, 'the transport has no imported consent');
  assert.ok(form.log.activations.slice(-1).every(a => !a.consent.analytics && !a.consent.marketing), 'any new grant is denied');
  assert.ok(form.notice(), 'the form asks with its own notice');
  assert.equal(site.requests.filter(m => m.type === 'request').length, requests, 'no new request to the website');
  assert.ok(site.requests.some(m => m.type === 'detach'), 'the old channel is detached');
  // The website choice changes again; the new scope stays local.
  site.choose(none); site.choose(both); await site.poll();
  assert.deepEqual(form.consent(), none);
  assert.equal(form.win.document.cookie, '');
 } finally { form.close(); site.close(); }
});

test('Cookiebot link: approved hosts change without a new revision keeps the server-derived scope', async () => {
 // processing_revision hashes parent_origins, so the server never changes hosts
 // alone. Documented here so a future contract change is noticed.
 const site = await website(); site.choose(both);
 const form = linkedForm(site);
 try {
  await ready(form);
  form.policy.approved_hosts = ['https://other.example'];
  await form.session.refresh(); await settle(60);
  assert.deepEqual(form.consent(), both, 'unchanged manifest keeps the live lease');
 } finally { form.close(); site.close(); }
});

// B: the explicit-source regressions, over the Cookiebot path.
test('Cookiebot link: replayed and out-of-order host messages cannot restore an old grant', async () => {
 const site = await website(); site.choose(both);
 const form = linkedForm(site);
 try {
  await ready(form);
  const granted = site.sent.find(m => m.type === 'response' && m.choice.analytics);
  site.choose(none); await site.poll();
  assert.deepEqual(form.consent(), none);
  form.deliver(granted); form.deliver({...granted}); await settle();
  assert.deepEqual(form.consent(), none, 'an old sequence is inert');
 } finally { form.close(); site.close(); }
});

test('Cookiebot link: absolute lease deadline revokes after a suspended timer, and policy renewal never extends it', async () => {
 const site = await website(); site.choose(both);
 const form = linkedForm(site);
 const realNow = form.win.Date.now.bind(form.win.Date);
 try {
  await ready(form);
  const lease = form.log.activations.at(-1).expiresAt;
  assert.ok(form.log.renews.every(deadline => deadline <= lease), 'renewal is clamped to the lease');
  // Freeze the website so no heartbeat renews, then jump past the lease.
  site.closed = true;
  const skew = lease - realNow() + 1000;
  form.win.Date.now = () => realNow() + skew;
  await form.session.refresh(); await settle(60);
  assert.equal(form.session.permitted(), false, 'policy renewal cannot extend an expired source lease');
  form.deliver(site.sent.at(-1)); await flushConsentMessages();
  assert.deepEqual(form.consent(), none);
  assert.ok(form.notice(), 'expiry restores the local notice');
 } finally { form.win.Date.now = realNow; form.close(); site.close(); }
});

test('Cookiebot link: a local choice in another tab wins over later website updates', async () => {
 const jar = new CookieJar(), site = await website(); site.choose(both);
 const a = linkedForm(site, {jar});
 let b;
 try {
  await ready(a);
  assert.deepEqual(a.consent(), both);
  b = linkedForm(site, {jar, opener:false}); await ready(b);
  b.win.document.querySelector('.cn-decline').click(); await settle();
  site.choose({marketing:false}); await site.poll();
  assert.deepEqual(a.consent(), none, 'the newer local decline is adopted');
  site.choose(both); await site.poll();
  assert.deepEqual(a.consent(), none, 'the website no longer controls this visit');
 } finally { a.close(); b?.close(); site.close(); }
});

test('Cookiebot link: a website change during open settings never re-enables a switched-off purpose', async () => {
 const site = await website(); site.choose(both);
 const form = linkedForm(site);
 try {
  await ready(form);
  form.fab().click(); await settle();
  form.win.document.querySelector('#service-item-analytics').click(); await settle();
  assert.deepEqual(form.consent(), {analytics:false, marketing:true}, 'a draft refusal applies immediately');
  site.choose({marketing:false}); await site.poll();
  assert.deepEqual(form.consent(), none, 'the website narrows marketing; the draft keeps analytics off');
  assert.equal(form.win.document.cookie, '');
 } finally { form.close(); site.close(); }
});

test('Cookiebot link: renew on the website keeps the import and the new choice reaches the open form', async () => {
 const site = await website(); site.choose(both);
 const form = linkedForm(site);
 try {
  await ready(form);
  // Real Cookiebot switches to inline opt-in while its renewal dialog is open.
  site.cmp.responseMode='inlineoptin';site.renew(); await site.poll();
  assert.deepEqual(form.consent(), both, 'an open renew dialog is not a withdrawal');
  assert.equal(form.notice(), false);
  site.choose({analytics:true, marketing:false}); await site.poll();
  assert.deepEqual(form.consent(), {analytics:true, marketing:false});
  assert.equal(form.win.document.cookie, '');
 } finally { form.close(); site.close(); }
});

test('Cookiebot link: Escape in settings restores the website choice without cookies', async () => {
 const site = await website(); site.choose(both);
 const form = linkedForm(site);
 try {
  await ready(form);
  form.fab().click(); await settle();
  form.win.document.querySelector('#service-item-analytics').click(); await settle();
  assert.deepEqual(form.consent(), {analytics:false, marketing:true});
  form.win.document.activeElement.dispatchEvent(new form.win.KeyboardEvent('keydown', {key:'Escape', bubbles:true, cancelable:true})); await settle(100);
  assert.deepEqual(form.consent(), both, 'Escape restores the imported choice');
  assert.equal(form.win.document.cookie, '', 'Escape writes no cookie');
  assert.equal(form.notice(), false);
 } finally { form.close(); site.close(); }
});

test('Cookiebot link: closing the website ends the import within a second', async () => {
 const site = await website(); site.choose(both);
 const form = linkedForm(site);
 try {
  await ready(form);
  site.closed = true; await form.poll();
  assert.deepEqual(form.consent(), none); assert.ok(form.notice());
 } finally { form.close(); site.close(); }
});

test('Cookiebot link: a website revoke followed by a reload ends the import and asks locally', async () => {
 // A website may reload after revocation: denial streams first, then the page leaves.
 const site = await website(); site.choose(both);
 const form = linkedForm(site);
 try {
  await ready(form);
  site.choose(none); await site.poll();
  assert.deepEqual(form.consent(), none); assert.equal(form.notice(), false);
  // Browsers report another source for messages posted by an unloading page.
  site.unloading = true; site.win.dispatchEvent(new site.win.Event('pagehide')); await settle(100);
  assert.equal(site.sent.at(-1).type, 'end');
  assert.ok(form.notice(), 'the form asks with its own notice after the website left');
 } finally { form.close(); site.close(); }
});

test('Cookiebot link: an undecided website leaves the form notice; a saved refusal does not', async () => {
 const fresh = await website(); fresh.choose(null);
 const a = linkedForm(fresh);
 try {
  await ready(a);
  assert.ok(a.notice(), 'a fresh website visit is undecided: the form asks');
  assert.equal(fresh.sent.at(-1)?.type, 'end');
  assert.deepEqual(a.consent(), none);
 } finally { a.close(); fresh.close(); }
 const refused = await website(); refused.choose(none);
 const b = linkedForm(refused);
 try {
  await ready(b);
  assert.equal(b.notice(), false, 'an explicit refusal is taken over without a notice');
  assert.equal(b.fab().hidden, false); assert.deepEqual(b.consent(), none);
  assert.equal(b.win.document.cookie, '');
 } finally { b.close(); refused.close(); }
});

for(const otherTab of [false,true])test('Cookiebot link: a fresh form cannot import cached acceptance after '+(otherTab?'another-tab refusal':'cookie removal'),async()=>{
 const site=await website();site.choose(both);
 // Establish a matching read before storage changes, without advancing time.
 const first=linkedForm(site);await ready(first);first.close();
 if(otherTab)site.store({stamp:'b3RoZXI=',necessary:true,statistics:false,marketing:false});
 else site.win.document.cookie='CookieConsent=;max-age=0;path=/';
 const form=linkedForm(site);
 try{
  await ready(form);assert.deepEqual(form.consent(),none);assert.ok(form.notice());
  for(const grant of form.log.activations)assert.deepEqual(grant.consent,none,'the runtime must never receive stale acceptance');
 }finally{form.close();site.close()}
});

test('Cookiebot link: a fresh form cannot relabel an old choice with a new semantic scope', async () => {
 const site = await website(); site.choose(both);
 const form = linkedForm(site, {policy:{...basePolicy(), consent_revision:'b'.repeat(32), processing_revision:'new-processing'}});
 try { await ready(form); assert.deepEqual(form.consent(), none); assert.ok(form.notice()); }
 finally { form.close(); site.close(); }
});
test('Cookiebot link: a fresh form after a runtime-only deploy can reuse the same notice', async () => {
 const site = await website(); site.choose(both);
 const form = linkedForm(site, {policy:{...basePolicy(), runtime_revision:2, processing_revision:'new-runtime'}});
 try { await ready(form); assert.deepEqual(form.consent(), both); assert.equal(form.notice(), false); }
 finally { form.close(); site.close(); }
});

for(const blocking of ['auto','none'])for(const choice of [both,{analytics:true,marketing:false},{analytics:false,marketing:true}])
 test('Cookiebot link: '+blocking+' loader and '+JSON.stringify(choice)+' transfer through generated helper',async()=>{
  const site=await website({blocking});site.choose(choice);const form=linkedForm(site);
  try{await ready(form);assert.deepEqual(form.consent(),choice);assert.equal(form.notice(),false);assert.equal(form.win.document.cookie,'')}
  finally{form.close();site.close()}
 });
for(const kind of ['implied','old-cutoff','invalid-config','TCF','cookie-removed'])
 test('Cookiebot link: '+kind+' remains conservative in real form/session',async()=>{
  const site=await website({input:kind==='invalid-config'?{...cookiebotConfig,cbid:'invalid'}:cookiebotConfig});site.choose(both);
  if(kind==='implied')site.cmp.consent.method='implied';
  if(kind==='old-cutoff')site.cmp.consentUTC=new site.win.Date('2025-01-01');
  if(kind==='TCF')site.loader.setAttribute('data-framework','TCF');
  const form=linkedForm(site);
  try{
   await ready(form);
   if(kind==='TCF'){assert.deepEqual(form.consent(),{analytics:true,marketing:false});assert.equal(form.notice(),false)}
   else if(kind==='cookie-removed'){
    assert.deepEqual(form.consent(),both);site.win.document.cookie='CookieConsent=;max-age=0;path=/';
    // The first poll must revoke the import even with a cached accepting API.
    await site.poll();assert.deepEqual(form.consent(),none);assert.ok(form.notice());
   }else{assert.deepEqual(form.consent(),none);assert.ok(form.notice())}
   assert.equal(form.win.document.cookie,'');
  }finally{form.close();site.close()}
 });

for(const date of ['missing','before-coverage'])test('managed Cookiebot link carries CAPI independently of ordinary '+date,async()=>{
 const binding={id:'11111111-1111-1111-1111-111111111111',version:1};
 const input={schemaVersion:1,serviceOrigin:PRODUCT,websiteOrigin:HOST,binding,providerConfig:cookiebotConfig};
 const site=await website({input});site.choose(both);
 site.cmp.consentUTC=date==='missing'?undefined:new site.win.Date('2020-01-01');
 const form=linkedForm(site,{policy:{...basePolicy(),website_consent_bindings:[{...binding,effective:true,websiteOrigin:HOST}]}});
 try {
  await ready(form);await settle(100);
  assert.deepEqual(form.consent(),none);assert.ok(form.notice(),'ordinary notice remains visible');
  const snapshot=form.session.consent.purchaseConsent;
  assert.equal(snapshot.source,'cookiebot');assert.equal(snapshot.ad_storage,true);
  assert.equal(snapshot.binding.id,binding.id);assert.equal(snapshot.websiteOrigin,HOST);
  assert.equal(form.win.document.cookie,'','remote CAPI never persists a local choice');
  site.win.dispatchEvent(new site.win.Event('pagehide'));await settle(100);
  assert.equal(form.session.consent.purchaseConsent,null,'disconnected CAPI lease is retired');
 }finally{form.close();site.close()}
});

for(const existing of [false,true])test('non-CAPI link retires ordinary-invalid state, existing import='+existing,async()=>{
 const site=await website();site.choose(both);
 if(!existing)site.cmp.consentUTC=new site.win.Date('2020-01-01');
 const form=linkedForm(site,{includePurchaseConsent:false});
 try{
  await ready(form);
  if(existing){assert.deepEqual(form.consent(),both);site.cmp.consentUTC=new site.win.Date('2020-01-01');site.renewLease();await settle(100);}
  assert.deepEqual(form.consent(),none);assert.ok(form.notice());
  assert.equal(site.sent.at(-1).type,'end','non-CAPI visits must not receive CAPI-only state');
 }finally{form.close();site.close()}
});
function managedCapiOnly(){
 const binding={id:'11111111-1111-1111-1111-111111111111',version:1};
 return {input:{schemaVersion:1,serviceOrigin:PRODUCT,websiteOrigin:HOST,binding,providerConfig:cookiebotConfig},
  policy:{...basePolicy(),website_consent_bindings:[{...binding,effective:true,websiteOrigin:HOST}]}};
}
test('local Klaro save after a CAPI-only link owns its lifetime and capture observation',async()=>{
 const config=managedCapiOnly(),site=await website({input:config.input});site.choose(both);site.cmp.consentUTC=new site.win.Date('2020-01-01');
 const form=linkedForm(site,{policy:config.policy});
 try{
  await ready(form);assert.equal(form.session.consent.purchaseConsent.source,'cookiebot');
  form.win.document.querySelector('.cm-btn-success').click();await settle(100);
  const saved=form.session.consent;
  assert.equal(saved.purchaseConsent.source,'klaro');assert.ok(Number.isFinite(Date.parse(saved.purchaseConsent.capturedAt)));
  assert.equal(saved.leaseId,undefined);assert.equal(saved.expiresAt,undefined);
  site.win.dispatchEvent(new site.win.Event('pagehide'));await settle(100);
  form.win.Date.now=()=>Date.now()+61000;form.win.dispatchEvent(new form.win.Event('pageshow'));await settle(100);
  assert.equal(form.session.consent.purchaseConsent.source,'klaro');
  assert.equal(form.session.consent.purchaseConsent.capturedAt,saved.purchaseConsent.capturedAt);
  assert.equal(form.session.consent.expiresAt,undefined);
 }finally{form.close();site.close()}
});
test('CAPI-only lease heartbeat preserves open local settings and focus',async()=>{
 const config=managedCapiOnly(),site=await website({input:config.input});site.choose(both);site.cmp.consentUTC=new site.win.Date('2020-01-01');
 const form=linkedForm(site,{policy:config.policy});
 try{
  await ready(form);form.win.document.querySelector('.cm-btn-lern-more').click();await settle();
  const control=form.win.document.querySelector('#service-item-analytics');control.click();control.focus();await settle();
  assert.ok(form.win.document.querySelector('.cm-modal'));
  site.renewLease();await settle(100);
  assert.ok(form.win.document.querySelector('.cm-modal'),'heartbeat must not replace settings with the initial notice');
  assert.equal(form.win.document.activeElement,control);
 }finally{form.close();site.close()}
});
