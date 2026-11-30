import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { JSDOM } from 'jsdom';
import {CardPaymentController} from '../../src/components/forms/card_payment_controller.js';

const source = fs.readFileSync(new URL('../../../web/index.html', import.meta.url), 'utf8');
const bootstrap = [...source.matchAll(/<script\b[^>]*>([\s\S]*?)<\/script>/g)]
  .map(match => match[1]).find(script => script.includes('__festappPaymentLink'));
assert.ok(bootstrap, 'the real payment callback bootstrap must be present');
for (const restored of [false, true]) {
  test(`A02 callback credentials removed before bootstrap, restored=${restored}`, () => {
    const callback = '/stripe/connect/callback?code=fixture_code&state=fixture_state&error_description=private&context=kept';
    const dom = new JSDOM('', { url: `https://tickets.example${restored ? '/flutter.html?redirect=' + encodeURIComponent(callback) : callback}`, runScripts: 'outside-only' });
    try {
      dom.window.eval(bootstrap);
      assert.deepEqual(JSON.parse(dom.window.__festappStripeConnectCallback), { code: 'fixture_code', state: 'fixture_state' });
      assert.equal(dom.window.location.pathname, '/stripe/connect/callback');
      assert.equal(dom.window.location.search, '?context=kept');
      assert.equal(dom.window.localStorage.length, 0);
      assert.equal(dom.window.sessionStorage.length, 0);
    } finally { dom.window.close(); }
  });
}
test('A02 callback capture does not consume unrelated login or foreign redirects', () => {
  for (const path of ['/google-auth?code=other', '/flutter.html?redirect=' + encodeURIComponent('https://foreign.example/stripe/connect/callback?code=other')]) {
    const dom = new JSDOM('', { url: 'https://tickets.example' + path, runScripts: 'outside-only' });
    try {
      dom.window.eval(bootstrap);
      assert.equal(dom.window.__festappStripeConnectCallback, undefined);
      assert.equal(dom.window.location.href, 'https://tickets.example' + path);
    } finally { dom.window.close(); }
  }
});
test('A08/A11 pay and return scopes are captured separately before analytics with safe browser Back recovery',()=>{
  const token='a'.repeat(64);
  for(const [path,kind] of [[`/stripe/pay#pay=${token}`,'pay'],[`/stripe/return?return_handle=${token}`,'return']]) {
    const dom=new JSDOM('',{url:'https://tickets.example'+path,runScripts:'outside-only'});
    try{
      dom.window.eval(bootstrap);
      assert.deepEqual(JSON.parse(dom.window.__festappPaymentLink),{provider:'stripe',kind,token});
      assert.equal(dom.window.location.hash,'');assert.equal(dom.window.location.search,'');
      assert.equal(dom.window.sessionStorage.length,0);assert.equal(dom.window.localStorage.length,0);
      if(kind==='pay'){
        delete dom.window.__festappPaymentLink;
        dom.window.history.replaceState({festappStripePayment:{provider:'stripe',kind,token}},'','/stripe/pay');
        dom.window.eval(bootstrap);
        assert.equal(JSON.parse(dom.window.__festappPaymentLink).token,token);
      }
    }finally{dom.window.close();}
  }
});

test('A20 handoff is captured as its own single-use scope and never restored from pay history',()=>{
 const token='c'.repeat(64);const dom=new JSDOM('',{url:'https://tickets.example/stripe/pay#handoff='+token,runScripts:'outside-only'});
 try{dom.window.eval(bootstrap);assert.deepEqual(JSON.parse(dom.window.__festappPaymentLink),{provider:'stripe',kind:'handoff',token});assert.equal(dom.window.location.hash,'');assert.equal(dom.window.history.state,null);assert.equal(dom.window.sessionStorage.length,0);delete dom.window.__festappPaymentLink;dom.window.eval(bootstrap);assert.equal(dom.window.__festappPaymentLink,undefined);}finally{dom.window.close();}
});


test('generic payment bootstrap binds private scopes and history to its provider',()=>{
 const token='d'.repeat(64);
 const dom=new JSDOM('',{url:`https://tickets.example/payments/another_gateway/pay#pay=${token}`,runScripts:'outside-only'});
 try {
  dom.window.eval(bootstrap);
  assert.deepEqual(JSON.parse(dom.window.__festappPaymentLink),{provider:'another_gateway',kind:'pay',token});
  assert.equal(dom.window.location.hash,'');
  delete dom.window.__festappPaymentLink;
  dom.window.history.replaceState({festappPayment:{provider:'foreign_gateway',kind:'pay',token}},'','/payments/another_gateway/pay');
  dom.window.eval(bootstrap);assert.equal(dom.window.__festappPaymentLink,undefined);
 } finally {dom.window.close();}
});

test('Barion departure and real shell bootstrap share the provider-bound history contract',()=>{
 const dom=new JSDOM('',{url:'https://tickets.example/payments/barion/pay',runScripts:'outside-only'});
 const previous={window:globalThis.window,document:globalThis.document};
 Object.assign(globalThis,{window:dom.window,document:dom.window.document});
 const token='e'.repeat(64), navigation=[];
 const controller=CardPaymentController.fromResult({payment:{method:'barion',status:'open'},
  payment_access:{token,url:`https://tickets.example/payments/barion/pay#pay=${token}`}},
  {navigate:url=>navigation.push(url),invoke:async()=>({})});
 try {
  assert.ok(controller);
  controller.openPrepared('https://secure.test.barion.com/Pay?Id='+'a'.repeat(32));
  assert.equal(navigation.length,1);
  assert.deepEqual(dom.window.history.state.festappPayment,{provider:'barion',kind:'pay',token});
  dom.window.eval(bootstrap);
  assert.deepEqual(JSON.parse(dom.window.__festappPaymentLink),{provider:'barion',kind:'pay',token});
 } finally {controller?.dispose();dom.window.close();Object.assign(globalThis,previous);}
});

for (const [provider, path, extraQuery] of [
  ['stripe', '/stripe/return', ''],
  ['gopay', '/app/payments/gopay/return', '&id=private-order'],
  ['barion', '/payments/barion/return', '&paymentId=private-order'],
]) {
  test(`${provider} paid return uses the isolated runtime once with the existing consent and frozen event ID`, async t => {
    const token = 'a'.repeat(64);
    const { window: win } = new JSDOM('', {
      url: `https://tickets.example${path}?return_handle=${token}${extraQuery}&gclid=untrusted#private`,
      referrer: 'https://provider.example/checkout', runScripts: 'outside-only', pretendToBeVisual: true,
    });
    const { createPaymentReturnMeasurement } = await import('../../src/components/forms/payment_return_measurement.js');
    const { measurementManifest, measurementProtocol, measurementNamespace } = await import('../../src/components/forms/form_measurement_contract.js');
    const { policy, purchase, settle } = await import('../support/measurement_fixture.js');
    const update = createPaymentReturnMeasurement(win);
    win.__FESTAPP_BUILD_VERSION__ = '0.20.664+1227';
    win.measurementModule = Promise.resolve({updatePaymentReturnMeasurement:update});
    let importedModuleUrl;
    win.loadMeasurementModule = url => { importedModuleUrl = url; return win.measurementModule; };
    const execute = bootstrap.replace('import(measurementModuleUrl)', 'window.loadMeasurementModule(measurementModuleUrl)');
    assert.notEqual(execute, bootstrap, 'invoke the actual return bootstrap adapter');
    win.eval(execute);
    assert.deepEqual(JSON.parse(win.__festappPaymentLink), {provider, kind:'return', token});
    assert.equal(win.location.href, 'https://tickets.example' + path);
    delete win.__festappPaymentLink; // Flutter consumes this before it asks for status.
    t.after(() => {update(null);win.close();});
    const read = win.__festappUpdatePaymentReturnMeasurement;
    let currentPolicy = {...policy};
    const readPolicy = async () => JSON.stringify(currentPolicy);
    const consentCookie = `festapp-measurement-1-2-${policy.processing_revision}`;
    const fact = JSON.stringify({formLink:'summer',purchase:{
      ...purchase, payment_status:'paid', meta_purchase_allowed:false, user_data:{email:'private@example.test'},
      ecommerce:{...purchase.ecommerce,payment_type:'card'},
    }});
    const cookie = value => win.document.cookie = consentCookie + '=' + encodeURIComponent(JSON.stringify(value)) + '; Path=/';
    read(null, readPolicy);await settle();
    assert.equal(win.document.querySelector('iframe'), null, 'an unpaid return has no runtime');
    read(fact, readPolicy);await settle();
    assert.equal(win.document.querySelector('iframe'), null, 'no local choice means no return measurement');
    read(null);await settle();
    cookie({analytics:true,marketing:false});
    currentPolicy.visitor_role = 'staff';
    read(fact, readPolicy);await settle();
    assert.equal(win.document.querySelector('iframe'), null, 'staff are excluded');
    read(null);await settle();
    currentPolicy = {...policy};
    win.document.cookie = consentCookie + '-source=legacy; Path=/';
    read(fact, readPolicy);await settle();
    assert.equal(win.document.querySelector('iframe'), null, 'an imported host choice cannot be reused here');
    read(null);await settle();
    win.document.cookie = consentCookie + '-source=; Max-Age=0; Path=/';

    read(fact, readPolicy);await settle();
    assert.equal(importedModuleUrl, '/payment-return-measurement.js?v=0.20.664%2B1227');
    const frame = win.document.querySelector('iframe');
    assert.ok(frame);
    assert.equal(frame.referrerPolicy, 'no-referrer');
    assert.equal(frame.getAttribute('sandbox'), 'allow-scripts allow-same-origin');
    const sent = [];
    Object.defineProperty(frame.contentWindow,'postMessage',{value:(data, origin) => sent.push({data,origin})});
    const manifest = measurementManifest(policy, 'summer');
    const reply = (type, fields={}) => win.dispatchEvent(new win.MessageEvent('message', {
      source:frame.contentWindow, origin:policy.runtime_origin,
      data:{namespace:measurementNamespace,protocol:measurementProtocol,manifest,type,...fields},
    }));
    reply('ready');
    const init = sent[0].data;
    assert.deepEqual(init.context, {page_location:'https://tickets.example/form/summer',form_embedded:false});
    assert.deepEqual(init.consent, {analytics:true,marketing:false});
    reply('ack',{instance:init.instance,generation:init.generation});
    read(fact, readPolicy);await settle();
    assert.equal(win.document.querySelector('iframe'), frame, 'a repeated status read retains the same runtime');
    const wireEvents = sent.filter(message => message.data.type === 'event');
    assert.deepEqual(wireEvents.map(message => message.data.payload.event), [undefined,'purchase'], 'the legacy receiver can restore the confirmation context');
    const events = wireEvents.filter(message => message.data.payload.event === 'purchase');
    assert.equal(events.length, 1);
    assert.equal(events[0].data.payload.event_id, purchase.event_id);
    assert.equal(events[0].data.payload.ecommerce.transaction_id, purchase.event_id);
    assert.equal(events[0].data.payload.meta_purchase_allowed, false);
    assert.doesNotMatch(JSON.stringify(sent), /untrusted|private-order|provider\.example|private@example|aaaaaaa/);
    cookie({analytics:false,marketing:true});
    win.document.dispatchEvent(new win.Event('visibilitychange'));await settle();
    assert.deepEqual(sent.filter(message => message.data.type === 'consent').at(-1).data.consent,
      {analytics:false,marketing:true}, 'renews both purposes on the current frame');
    assert.equal(sent.filter(message => message.data.payload?.event === 'purchase').length, 1);
    read(null);await settle();
    assert.equal(win.document.querySelector('iframe'), null);
    read(fact, readPolicy);await settle();
    assert.equal(win.document.querySelector('iframe'), null, 'same-document retry preserves deduplication');
    assert.equal(win.localStorage.length, 0);
    assert.equal(win.sessionStorage.length, 0);
  });
}
