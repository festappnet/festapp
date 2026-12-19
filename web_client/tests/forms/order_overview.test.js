import {SupabaseService} from '../../src/services/supabase_service.js';
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { JSDOM } from 'jsdom';
import { LocalizationService } from '../../src/services/localization_service.js';
import { loadOrderOverview, parseOrderLocation, renderOrderOverview, stopOrderOverview, withdrawOverviewPurchaseConsent } from '../../src/components/forms/order_overview.js';
import {DbForms} from '../../src/components/forms/db_forms.js';
import { WaitlistCommands } from '../../src/components/forms/waitlist_commands.js';
const fixture = () => ({ code: 200, root: { id: 1, title: '<script>unsafe</script>', symbol: 'ROOT', hasTickets: true }, serverTime: '2026-10-15T12:00:00Z',
    people: [{ id: 1, label: 'Waiting', effectiveLifecycle: 'offered' }, { id: 2, currentOrderId: 2, label: 'Accepted', effectiveLifecycle: 'admitted' }],
    offers: [{ pendingPlaces: 1, effectiveStatus: 'pending', expiresAt: '2026-10-16T12:00:00Z' }],
    orders: [{ id: 2, symbol: 'CHILD', state: 'paid', total: 1000, currency: 'CZK', items: [],
        payment: { status: 'deposit_paid', received: 300, totalOutstanding: 700, dueNow: 700, returned: 0, overpaid: 0, instructionsAvailable: true, publicAccount: '123/0100', referenceKind: 'VS', reference: '123' },
        tickets: [{ id: 2, label: 'Accepted', displayStatus: 'unused' }] }] });
function setup(t) { const previousClient=SupabaseService.getClient;SupabaseService.getClient=()=>({auth:{onAuthStateChange:()=>({data:{subscription:{unsubscribe(){}}}})}});t.after(()=>{SupabaseService.getClient=previousClient;}); const dom = new JSDOM('<main></main>', { url: 'https://tickets.invalid/form/example' }); globalThis.window = dom.window; globalThis.document = dom.window.document; t.after(() => dom.window.close()); return document.querySelector('main'); }
test('only standalone query capabilities are accepted', () => {
 const token = 'a'.repeat(64);
 for (const path of [`/form/test?order_id=12&token=${token}`, `/form/test#order?order_id=12&token=${token}`, `/order#order?order_id=12&token=${token}`]) {
   assert.equal(parseOrderLocation(new URL(path, 'https://tickets.invalid')), null);
 }
 for (const id of ['0','-1','NaN','9007199254740993']) assert.throws(() => parseOrderLocation(new URL(`/order?order_id=${id}&token=${token}`, 'https://tickets.invalid')));
});
test('partial overview renders separate payment facts and no write controls', t => {
    const host = setup(t); renderOrderOverview(host, fixture());
    assert.equal(host.querySelector('script'), null);
    assert.match(host.textContent, /300,00\s*Kč/); assert.match(host.textContent, /700,00\s*Kč/);
    assert.equal(host.querySelectorAll('button').length, 0);
    assert.equal(host.querySelector('input'), null);
    assert.equal(host.querySelector('img,canvas'), null);
});
test('the organizer is visible beneath the event title in order and waitlist overviews', t => {
    const host = setup(t);
    const translations = LocalizationService.translations;
    LocalizationService.translations = JSON.parse(readFileSync(new URL('../../../assets/translations/cs.json', import.meta.url), 'utf8'));
    t.after(() => { LocalizationService.translations = translations; });
    const data = fixture();
    data.organizerName = 'Horizon <img src=x>';
    for (const orders of [data.orders, []]) {
        renderOrderOverview(host, { ...data, orders });
        const organizer = host.querySelector('.overview-event-title + .overview-organizer');
        assert.equal(organizer.textContent, 'Pořadatel: Horizon <img src=x>');
        assert.equal(organizer.nextElementSibling.classList.contains('overview-status'), true);
        assert.equal(organizer.querySelector('img, button'), null);
    }

    data.organizationIdentity = {
        unitId: 7, revision: 1, legalName: 'Horizon Theatre', countryCode: 'CZ',
        registrationNumber: '01234567', contactEmail: 'info@example.test',
        address: { street: 'Ulice 1', city: 'Praha', postalCode: '11000' },
    };
    renderOrderOverview(host, data);
    const button = host.querySelector('.overview-organizer button');
    assert.equal(button.querySelector('.organization-identity-name').textContent, 'Pořadatel: Horizon Theatre');
    const badge = button.querySelector('.organization-identity-badge');
    assert.equal(badge.textContent, 'Ověřený pořadatel');
    assert.ok(badge.querySelector('svg[aria-hidden="true"]'));

    data.organizationIdentity.registrationNumber = null;
    renderOrderOverview(host, data);
    const organizer = host.querySelector('.overview-organizer');
    assert.equal(organizer.textContent, 'Pořadatel: Horizon <img src=x>');
    assert.equal(organizer.querySelector('button, .organization-identity-badge'), null);
});
test('refresh reads current ticket facts; failure replaces old sensitive data; retry restores', async t => {
    const host = setup(t); let fail = false; let calls = 0;
    const commands = { overview: async () => { calls++; if (fail) throw new Error('offline'); const f = fixture(); f.orders[0].tickets[0].displayStatus = calls === 1 ? 'unused' : 'used'; return f; } };
    await loadOrderOverview(host, commands, {}); assert.match(host.textContent, /CHILD/);
    fail = true; await loadOrderOverview(host, commands, {}); assert.equal(host.textContent.includes('CHILD'), false); assert.ok(host.querySelector('[role=alert]'));
    fail = false; await loadOrderOverview(host, commands, {}); assert.match(host.textContent, /used/);
});
test('out of order responses cannot replace a different root scope', async t => {
    const host = setup(t); let finish;
    const first = loadOrderOverview(host, { overview: () => new Promise(resolve => finish = resolve) }, {});
    const second = fixture(); second.root.symbol = 'NEW';
    await loadOrderOverview(host, { overview: async () => second }, {});
    finish(fixture()); await first; assert.match(host.textContent, /NEW/); assert.equal(host.textContent.includes('ROOT'), false);
});
test('view transport calls only read RPC; resolver remains a separate POST', async () => {
    const calls = [];
    const client = { rpc: async (name, params) => { calls.push({ name, params }); return { data: fixture() }; } };
    const commands = new WaitlistCommands(client); await commands.overview({ token: 'view', orderId: 1 });
    assert.equal(calls[0].name, 'get_customer_order_overview'); assert.deepEqual(calls[0].params, { input_data: {token:'view', order_id:1, client_capabilities:['cash_reservations','no_payment_deadline']} });
    assert.equal(commands.pending.size, 0);
});

test('customer operations send the scoped token on the guest transport and admin stays signed in', async t => {
    const guestRpc = t.mock.fn(async () => ({data: fixture()}));
    const guestInvoke = t.mock.fn(async () => ({data: {code: 200, file: 'JVBERg=='}}));
    const accountInvoke = t.mock.fn(async () => ({data: {code: 200, url: 'https://tickets.invalid/order'}}));
    t.mock.method(SupabaseService, 'getGuestClient', () => ({rpc: guestRpc, functions: {invoke: guestInvoke}}));
    t.mock.method(SupabaseService, 'getClient', () => ({functions: {invoke: accountInvoke}}));
    const scope = {orderId: 1, token: 'a'.repeat(64)};
    const commands = new WaitlistCommands();
    await commands.overview(scope);
    await commands.downloadTicket(scope, 3);
    await commands.accept(scope, [3], {tickets: []});
    await commands.command('withdraw', {...scope, ticketIds: [3]});
    await commands.overviewAccess({admin: true, orderId: 1});
    assert.equal(guestRpc.mock.calls[0].arguments[1].input_data.token, scope.token);
    assert.deepEqual(guestInvoke.mock.calls.map(call => call.arguments[0]), ['download-ticket', 'send-ticket-order', 'waitlist-commands']);
    assert.equal(accountInvoke.mock.calls.length, 1);
    assert.equal(accountInvoke.mock.calls[0].arguments[1].body.admin, true);
});

test('canonical query keeps the root token and rejects ambiguous scope', () => {
    const scope = { orderId: 12, token: 'a'.repeat(64) };
    assert.deepEqual(parseOrderLocation(new URL(`https://example.invalid/order?order_id=12&token=${scope.token}`)), scope);
    assert.equal(parseOrderLocation({ pathname: '/order', search: '?waitlist=1&order_id=12&token=bad' }), null);
    assert.throws(() => parseOrderLocation({ pathname: '/order', search: `?order_id=12&order_id=13&token=${scope.token}` }));
});
test('history and received transactions include changes without interpreting refunds as payments', t => {
    const host = setup(t), data = fixture();
    data.timeline = [{ kind: 'order_changed', at: data.serverTime, previousTotal: 1000, total: 1500, currency: 'CZK', itemsChanged: true, itemsBefore: [{ title: 'Old', price: 1000 }], itemsAfter: [{ title: 'New', price: 1500 }] }];
    data.orders[0].payment.transactions = [{ kind: 'payment_received', amount: 300, currency: 'CZK', date: '2026-10-15' }, { kind: 'refund', amount: -100, currency: 'CZK', date: null }];
    data.timeline.push(...data.orders[0].payment.transactions.map(t => ({...t, at: data.serverTime})));
    renderOrderOverview(host, data);
    assert.equal(host.querySelector('.overview-transactions'), null);
    assert.match(host.querySelector('.overview-history-card').textContent, /payment_received.*refund/);
    assert.match(host.textContent, /Old/); assert.match(host.textContent, /New/);
    assert.ok(host.querySelector('.overview-timeline time'));
});

test('automatic refresh pauses in hidden tabs, resumes on return and stops on cleanup', async t => {
    const host = setup(t), doc = host.ownerDocument, win = doc.defaultView;
    let visibility = 'visible', calls = 0, nextId = 0;
    host.getClientRects = () => [{}];
    Object.defineProperty(doc, 'visibilityState', { get: () => visibility });
    const timers = new Map();
    win.setTimeout = (callback, delay) => { assert.equal(delay, 30000); timers.set(++nextId, callback); return nextId; };
    win.clearTimeout = id => timers.delete(id);
    const commands = { overview: async () => { calls++; return fixture(); } };
    await loadOrderOverview(host, commands, {});
    assert.equal(calls, 1); assert.equal(timers.size, 1);
    const heading = host.querySelector('h1');
    const tick = [...timers.values()][0]; await tick();
    assert.equal(calls, 2); assert.equal(host.querySelector('h1'), heading, 'unchanged reads do not rebuild content');
    visibility = 'hidden'; doc.dispatchEvent(new win.Event('visibilitychange'));
    assert.equal(timers.size, 0); assert.equal(calls, 2);
    visibility = 'visible'; doc.dispatchEvent(new win.Event('visibilitychange'));
    await new Promise(resolve => setImmediate(resolve));
    assert.equal(calls, 3); assert.equal(timers.size, 1);
    stopOrderOverview(host); assert.equal(timers.size, 0);
    doc.dispatchEvent(new win.Event('visibilitychange')); assert.equal(calls, 3);
});

for (const hasTickets of [false, true]) test(`overview uses feature terminology: tickets=${hasTickets}`, t => {
    const host = setup(t), data = fixture(); data.root.hasTickets = hasTickets;
    data.people = [{ effectiveLifecycle: 'admitted' }]; data.offers = [];
    data.orders[0].payment.status = 'unpaid';
    renderOrderOverview(host, data);
    assert.match(host.querySelector('.overview-people h3').textContent, hasTickets ? /ticket/ : /registration/);
    assert.match(host.querySelector('.overview-timeline-current').textContent, /unpaid/);
    assert.doesNotMatch(host.textContent, /statusAbove|participant|people/);
});
for (const currency of ['CZK', 'EUR']) test(`overview shares collapsed payable QR and removes it after full payment: ${currency}`, async t => {
    const host = setup(t), data = fixture(); data.orders[0].currency = currency;
    const payment = data.orders[0].payment;
    payment.qrPayment = { amount: 700, currency_code: currency, account_number: 'CZ6508000000192000145399', variable_symbol: '123', creditor_name: 'Example', creditor_reference: 'RF18539007547034' };
    renderOrderOverview(host, data);
    for (let i=0;i<30 && !host.querySelector('.result-payment-qr');i++) await new Promise(resolve => setTimeout(resolve,20));
    assert.match(host.querySelector('.result-payment-qr')?.src || '', /^data:image\/png;base64,/);
    assert.equal(host.querySelector('.result-payment-more').open, false);
    assert.match(host.querySelector('.result-payment-total').textContent, /700/);
    assert.equal(host.querySelector('.result-download').href, host.querySelector('.result-payment-qr').src);
    payment.status = 'fully_paid'; payment.instructionsAvailable = false; payment.dueNow = 0; payment.qrPayment = null;
    renderOrderOverview(host, data);
    assert.equal(host.querySelector('.result-payment-qr'), null);
    assert.match(host.querySelector('.overview-timeline-current').textContent, /fully_paid/);
});

test('opening payment options loads and downloads the email-style artwork', async t => {
    const host = setup(t), data = fixture();
    data.orders[0].payment.qrPayment = {
        amount: 700, currency_code: 'CZK', account_number: 'CZ6508000000192000145399', variable_symbol: '123',
    };
    const png = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAACklEQVR4nGNgAAAAAgABSK+kcQAAAABJRU5ErkJggg==';
    const loadArtwork = t.mock.fn(async () => png);
    renderOrderOverview(host, data, null, false, null, null, loadArtwork);
    assert.equal(loadArtwork.mock.calls.length, 0);
    const details = host.querySelector('.result-payment-more');
    details.open = true;
    details.dispatchEvent(new window.Event('toggle'));
    await new Promise(resolve => setImmediate(resolve));
    assert.equal(loadArtwork.mock.calls.length, 1);
    assert.equal(loadArtwork.mock.calls[0].arguments[0], data.orders[0].id);
    const image = host.querySelector('.result-payment-qr.is-artwork');
    assert.equal(image?.src, `data:image/png;base64,${png}`);
    assert.equal(host.querySelector('.result-download')?.href, image.src);
});

for (const hasTickets of [true, false]) test(`items stay with their admission, payment belongs to order: ${hasTickets}`, t => {
    const host = setup(t), data = fixture(); data.root.hasTickets = hasTickets;
    data.people = [1, 2].map(id => ({ id, currentOrderId: 10, effectiveLifecycle: 'admitted' }));
    data.orders[0].id = 10;
    data.orders[0].tickets = [1, 2].map(id => ({ id, displayStatus: 'awaiting_payment' }));
    data.orders[0].items = [1, 2].map(id => ({ ticketId: id, title: `Product ${id}`, price: 100, currency: 'CZK' }));
    data.timeline = [{ kind: 'registration_received', at: data.serverTime }, { kind: 'order_ordered', at: data.serverTime }];
    renderOrderOverview(host, data);
    const rows = host.querySelectorAll('.overview-people > li');
    assert.equal(rows.length, 2);
    assert.match(rows[0].textContent, /Product 1/);
    assert.doesNotMatch(rows[0].textContent, /Product 2|awaiting_payment|admitted/);
    assert.match(rows[1].textContent, /Product 2/);
    assert.equal(host.querySelector('.order-overview-card').textContent.includes('Product'), true);
    assert.equal(host.querySelector('.overview-timeline').textContent.includes('registration_received'), false);
    assert.match(host.querySelector('.overview-timeline').textContent, /order_ordered/);
    data.orders[0].tickets[0].displayStatus = 'used';
    renderOrderOverview(host, data);
    assert.equal(host.querySelector('.overview-people').textContent.includes('OrderOverview.used'), hasTickets);
});

test('single registration shows one heading, collapsed answers and no ticket wording', t => {
    const host = setup(t), data = fixture(); data.root.hasTickets = false;
    data.people = [{id:2,currentOrderId:2,effectiveLifecycle:'admitted',symbol:'T123',answers:[{title:'Diet',value:'<b>vegetarian</b>'}]}];
    data.timeline = [{kind:'registration_received',at:data.serverTime},{kind:'order_sent',at:data.serverTime}];
    renderOrderOverview(host,data);
    assert.match(host.querySelector('.overview-people h3').textContent,/registration/);
    assert.equal(host.querySelector('.overview-answers').open,false);
    assert.equal(host.querySelector('.overview-answers b'),null);
    assert.match(host.textContent,/confirmation_sent/);
    assert.doesNotMatch(host.textContent,/T123|registration_received|order_sent/);
    data.root.hasTickets=true;
    renderOrderOverview(host,data);
    assert.match(host.querySelector('.overview-people h3').textContent,/T123/);
});

test('payments show exact timestamps once in history',t=>{
    const host=setup(t),data=fixture();
    data.timeline=[{kind:'payment_received',at:'2026-10-15T19:30:31Z',timeKind:'recorded',amount:300,currency:'CZK'}];
    data.orders[0].payment.transactions=[{kind:'payment_received',recordedAt:'2026-10-15T19:30:31Z',date:'2026-10-15',amount:300,currency:'CZK'}];
    renderOrderOverview(host,data);
    const timestamp=host.querySelector('.overview-timeline time');
    assert.equal(timestamp.dateTime,'2026-10-15T19:30:31Z');
    assert.match(timestamp.textContent,/\d{1,2}:\d{2}/);
    assert.doesNotMatch(timestamp.textContent,/recordedAt|Zaevidováno/);
    assert.ok(host.querySelector('.overview-history-card'));
    assert.equal(host.querySelector('.overview-transactions'),null);
});

test('one order has its reference in the status heading and a standalone paid status',t=>{
    const host=setup(t),data=fixture();data.people=[];data.orders[0].payment.status='fully_paid';
    renderOrderOverview(host,data);
    assert.equal(host.querySelector('.overview-status h2').textContent,'OrderOverview.currentOrderStatus CHILD');
    assert.doesNotMatch(host.querySelector('.overview-state-row').textContent,/CHILD|check_circle/);
    assert.ok(host.querySelector('.overview-state-complete svg'));
    assert.match(host.querySelector('.order-overview-card h2').textContent,/orderDetails CHILD/);
});

test('payment status distinguishes awaiting, overdue and completed without an overdue warning for paid orders',t=>{
 const host=setup(t),data=fixture(),p=data.orders[0].payment;
 p.status='unpaid';p.dueAt='2026-10-18T12:00Z';p.overdue=false;
 renderOrderOverview(host,data);
 assert.match(host.querySelector('.overview-status').textContent,/withinDeadline/);
 p.overdue=true;renderOrderOverview(host,data);
 assert.ok(host.querySelector('.overview-status .overview-state-overdue'));
 p.status='fully_paid';renderOrderOverview(host,data);
 assert.ok(host.querySelector('.overview-status .overview-state-complete'));
 assert.equal(host.querySelector('.overview-status .overview-state-deadline'),null);
});

test('refresh preserves each disclosure by identity and keeps newly added answers collapsed', async t=>{
 const host=setup(t),data=fixture();data.people[1].answers=[{title:'Name',value:'A'}];
 const commands={overview:async()=>data};
 await loadOrderOverview(host,commands,{});
 host.querySelector('.overview-answers').open=true;
 data.people.unshift({id:99,currentOrderId:2,effectiveLifecycle:'admitted',answers:[{title:'Name',value:'B'}]});
 await loadOrderOverview(host,commands,{},null,false,true);
 assert.equal(host.querySelector('[data-overview-key="answers:ticket:2"]').open,true);
 assert.equal(host.querySelector('[data-overview-key="answers:ticket:99"]').open,false);
});

test('direct waitlist and partial admission show submitted details inline only for waiting registrations', t => {
    const host = setup(t), data = fixture();
    data.root.answers = [{ type: 'email', value: 'alex@example.test' }, { type: 'note', value: '<b>Note</b>' }];
    data.people[0].answers = [{ title: 'Meal', value: ['Soup', 'Salad'] }];
    data.people[1].answers = [{ title: 'Meal', value: 'Rice' }];
    data.timeline = [{ kind: 'waitlist_entered', at: data.serverTime }];
    for (const partial of [false, true]) {
        renderOrderOverview(host, partial ? data : { ...data, orders: [], people: [data.people[0]] });
        const card = host.querySelector('.order-overview-card');
        assert.equal(card.closest('details'), null);
        assert.equal(card.querySelector('details, b'), null);
        assert.equal(card.querySelector('.overview-customer a').href, 'mailto:alex@example.test');
        assert.deepEqual([...card.querySelectorAll('.overview-answers dd')].map(node => node.textContent), ['<b>Note</b>', 'Soup, Salad']);
        if (partial) assert.equal(host.querySelector('details.overview-answers').open, false);
        else {
            assert.equal(host.querySelectorAll('h1').length, 1);
            assert.ok(host.querySelector('.overview-status'));
            assert.ok(host.querySelector('.overview-history-card time'));
        }
    }
});

test('overview groups contacts, admissions and total with history last', t=>{
 const host=setup(t),data=fixture();data.people=[data.people[1]];
 data.orders[0].answers=[{type:'name',value:'Jane'},{type:'surname',value:'Doe'},{type:'email',value:'jane@example.invalid'},{type:'phone',value:'+420 123 456 789'},{type:'note',value:'Extra details'}];
 data.orders[0].items=[{ticketId:2,title:'Dinner',price:100,currency:'CZK'}];
 renderOrderOverview(host,data);
 assert.equal(host.querySelector('h1').textContent,'OrderOverview.title ROOT');
 assert.equal(host.querySelector('.overview-event-title').textContent,data.root.title);
 assert.equal(host.querySelector('.overview-status').nextElementSibling.className,'overview-updated');
 const card=host.querySelector('.order-overview-card');
 assert.equal(card.querySelector('.overview-customer strong').textContent,'Jane Doe');
 assert.equal(card.querySelector('.overview-customer a').getAttribute('href'),'mailto:jane@example.invalid');
 assert.equal(card.querySelector('.overview-answers').open,false);
 assert.match(card.querySelector('.overview-people').textContent,/Dinner/);
 assert.equal(card.querySelector('.overview-customer').compareDocumentPosition(card.querySelector('.overview-people')) & 4,4);
 assert.equal(card.querySelector('.overview-people').compareDocumentPosition(card.querySelector('.overview-order-total')) & 4,4);
 assert.equal(card.querySelector('.overview-transactions'),null);
 assert.equal(host.lastElementChild.className,'overview-history-card');
 assert.equal(host.querySelector('.overview-payments-card'),null);
});

test('usage summary counts issued tickets without granting admission controls', t=>{
 const host=setup(t),data=fixture();
 data.orders[0].tickets=Array.from({length:8},(_,id)=>({id,displayStatus:id<7?'used':'unused'}));
 data.orders[0].tickets.push({id:9,displayStatus:'cancelled'},{id:10,displayStatus:'awaiting_payment'});
 renderOrderOverview(host,data);
 assert.match(host.querySelector('.overview-status .overview-usage').textContent,/7 \/ 8/);
 assert.equal(host.querySelector('button,input'),null);
 data.root.hasTickets=false;renderOrderOverview(host,data);
 assert.equal(host.querySelector('.overview-usage'),null);
});
test('history distinguishes each bank, cash and unknown movement safely', t=>{
 const host=setup(t),data=fixture();
 data.timeline=[{kind:'payment_received',at:data.serverTime,amount:200,currency:'CZK',paymentMethod:'bank',recipientAccount:'<b>123/0100</b>'},{kind:'payment_received',at:data.serverTime,amount:100,currency:'CZK',paymentMethod:'cash'},{kind:'refund',at:data.serverTime,amount:-50,currency:'CZK'}];
 renderOrderOverview(host,data);
 const entries=host.querySelectorAll('.overview-timeline > li');
 assert.match(entries[0].textContent,/bankPayment.*123\/0100/);
 assert.equal(entries[0].querySelector('b'),null);
 assert.match(entries[1].textContent,/cashPayment/);
 assert.doesNotMatch(entries[2].textContent,/cashPayment|bankPayment/);
 assert.equal(entries.length,4);
});

test('cancelled orders hide stale payment instructions and keep payments and refunds visible', t => {
    const host = setup(t), data = fixture();
    const order = data.orders[0];
    order.state = 'storno';
    Object.assign(order.payment, {received: 500, net: 500, totalOutstanding: 400, dueNow: 400});
    renderOrderOverview(host, data);
    assert.match(host.querySelector('.overview-amounts').textContent, /received.*500,00/);
    assert.doesNotMatch(host.textContent, /totalOutstanding/);
    assert.equal(host.querySelector('.overview-payment-details,.overview-payment-link,.result-payment-qr'), null);
    Object.assign(order.payment, {totalOutstanding: 0, pending: 500});
    renderOrderOverview(host, data);
    assert.match(host.querySelector('.overview-amounts').textContent, /pendingRefund.*500,00/);
    Object.assign(order.payment, {pending: 0, returned: 500, net: 0});
    renderOrderOverview(host, data);
    assert.match(host.querySelector('.overview-amounts').textContent, /returned.*500,00/);
});

test('only recorded positive refunds appear in current states', t=>{
 const host=setup(t),data=fixture(),order=data.orders[0];
 order.state='storno';order.payment.received=1900;order.payment.returned=null;
 renderOrderOverview(host,data);
 assert.equal(host.querySelector('.overview-refunded'),null);
 order.payment.returned=0;renderOrderOverview(host,data);
 assert.equal(host.querySelector('.overview-refunded'),null);
 order.payment.returned=500;
 data.timeline=[{kind:'refund',at:data.serverTime,amount:-500,currency:'CZK'}];
 renderOrderOverview(host,data);
 assert.match(host.querySelector('.overview-refunded').textContent,/500,00/);
 assert.match(host.querySelector('.overview-timeline > li').textContent,/refund.*500,00/);
 order.state='sent';renderOrderOverview(host,data);
 assert.match(host.querySelector('.overview-refunded').textContent,/500,00/);
 order.payment.returned=0;renderOrderOverview(host,data);
 assert.equal(host.querySelector('.overview-refunded'),null);
});

test('individual downloads show progress, recover from errors and exclude unavailable tickets', async t=>{
 const host=setup(t),data=fixture();let finish;
 const download=(id,symbol)=>{assert.equal(id,2);assert.equal(symbol,2);return new Promise(resolve=>finish=resolve);};
 renderOrderOverview(host,data,null,false,download);
 const button=host.querySelector('.overview-ticket-download');assert.ok(button);
 const pending=button.onclick();assert.equal(button.disabled,true);assert.match(button.textContent,/downloadingTicket/);
 finish();await pending;assert.equal(button.disabled,false);
 renderOrderOverview(host,data,null,false,async()=>{throw new Error('denied');});
 await host.querySelector('.overview-ticket-download').onclick();
 assert.ok(host.querySelector('.overview-download-error[role=alert]'));
 assert.equal(host.querySelector('.overview-ticket-download').disabled,false);
 for(const state of ['storno','ordered']) {data.orders[0].state=state;renderOrderOverview(host,data,null,false,download);assert.equal(host.querySelector('.overview-ticket-download'),null);}
 data.orders[0].state='sent';data.root.hasTickets=false;renderOrderOverview(host,data,null,false,download);
 assert.equal(host.querySelector('.overview-ticket-download'),null);
});
test('download transport sends the capability and ticket ID in a POST body',async()=>{
 let received;
 const commands=new WaitlistCommands({functions:{invoke:async(name,options)=>{received={name,...options};return {data:{file:'JVBERg=='},error:null};}}});
 assert.equal(await commands.downloadTicket({token:'secret',orderId:1},7),'JVBERg==');
 assert.deepEqual(received,{name:'download-ticket',body:{token:'secret',orderId:1,ticketId:7}});
});

 test('payment shortcut expands the matching order and moves focus without changing capability URL', t => {
    const host = setup(t), data = fixture();
    data.orders[0].payment.qrPayment = { amount: 700, currency_code: 'CZK', account_number: '123/0100' };
    renderOrderOverview(host, data);
    const link = host.querySelector('.overview-status .overview-payment-link');
    const details = host.querySelector('details[data-overview-key="payment:2"]');
    let scrolled = false;
    details.scrollIntoView = () => { scrolled = true; };
    const before = window.location.href;
    assert.equal(details.open, false);
    link.click();
    assert.equal(details.open, true);
    assert.equal(scrolled, true);
    assert.equal(document.activeElement, details.querySelector('summary'));
    assert.equal(window.location.href, before);
    data.orders[0].payment.status = 'fully_paid';
    renderOrderOverview(host, data);
    assert.equal(host.querySelector('.overview-payment-link'), null);
 });

test('unavailable order clears stale details and offers organizer guidance without retry polling', async t => {
    const host = setup(t);
    await loadOrderOverview(host, { overview: async () => fixture() }, {});
    const commands = new WaitlistCommands({ rpc: async () => ({ data: { code: 403, errorCode: 'INVALID_CAPABILITY' }, error: null }) });
    await loadOrderOverview(host, commands, {});
    assert.equal(host.textContent.includes('CHILD'), false);
    assert.match(host.querySelector('h1').textContent, /unavailableTitle/);
    assert.match(host.querySelector('[role=alert]').textContent, /unavailable/);
    assert.equal(host.querySelector('button'), null);
});
test('overview transport failures remain retryable and do not imply a deleted order', async () => {
    const commands = new WaitlistCommands({ rpc: async () => ({ data: null, error: { message: 'offline' } }) });
    await assert.rejects(commands.overview({}), /OVERVIEW_LOAD_FAILED/);
});

test('overview displays identity document number and formatted expiry', t => {
 const host=setup(t), data=fixture();
 data.orders[0].answers=[{type:'id_document',title:'Passport',value:{id_document_number:'AB123456',id_document_expiry_date:'2031-06-30'}}];
 renderOrderOverview(host,data);
 const answer=host.querySelector('.overview-answers dd').textContent;
 assert.match(answer,/AB123456/); assert.match(answer,/2031/);
 assert.doesNotMatch(answer,/\[object Object\]|id_document_/);
});

test('submitted answers localize gender and calendar dates without exposing storage values', t => {
 const host=setup(t),data=fixture();
 const previous=LocalizationService.translations;
 LocalizationService.translations={PersonFields:{female:'Žena',male:'Muž'}};
 t.after(()=>{LocalizationService.translations=previous;});
 data.orders[0].answers=[{type:'sex',title:'Jsem',value:'female'},{type:'birth_date',title:'Datum narození',value:'1990-01-24T00:00:00.000'}];
 renderOrderOverview(host,data);
 const values=[...host.querySelectorAll('.overview-answers dd')].map(x=>x.textContent);
 assert.deepEqual(values,['Žena','24. 1. 1990']);
});

test('standing tickets display the saved area name beside the unchanged product and price', t => {
    const host = setup(t);
    const data = fixture();
    data.orders[0].items = [{ticketId:2,id:9,title:'Místo',price:500,currency:'CZK',isStanding:true,standingAreaTitle:'Parket <VIP>'}];
    renderOrderOverview(host,data);
    const seating = host.querySelector('.overview-product-seating');
    assert.ok(seating);
    assert.match(seating.textContent,/Parket <VIP>/);
    assert.equal(seating.querySelector('vip'),null);
    assert.match(host.textContent,/Místo/);
    assert.match(host.textContent,/500,00/);
});

test('cash overview preserves remaining balance and instructions with no bank or deadline facts',t=>{
 const host=setup(t),data=fixture();
 data.orders[0].payment={method:'cash',status:'partially_paid',received:250.50,totalOutstanding:749.50,dueNow:749.50,returned:0,overpaid:0,instructionsAvailable:true,dueAt:null,instructions:{cashInstructions:'U vstupu <script>unsafe</script>'}};
 renderOrderOverview(host,data);
 assert.match(host.textContent,/U vstupu <script>/);assert.match(host.textContent,/749,50/);
 assert.equal(host.querySelector('script'),null);assert.equal(host.querySelector('.overview-state-deadline'),null);
 assert.equal(host.querySelector('.result-payment-qr'),null);assert.doesNotMatch(host.textContent,/123\/0100|VS:|IBAN/);
});

for (const locale of ['cs', 'sk', 'de', 'uk', 'en', 'pl', 'es']) {
    test(`overview uses effective tone in waiting, offers and refresh errors: ${locale}`, async t => {
        const host = setup(t);
        const original = LocalizationService.translations;
        LocalizationService.translations = JSON.parse(readFileSync(new URL(`../../../assets/translations/${locale}.json`, import.meta.url), 'utf8'));
        t.after(() => { LocalizationService.translations = original; });
        const strings = LocalizationService.translations.OrderOverview;
        for (const tone of ['formal', 'informal', undefined, 'invalid']) {
            const data = fixture();
            data.root.communicationTone = tone;
            data.orders = []; data.offers = [];
            const suffix = tone === 'informal' ? '_informal' : '';
            renderOrderOverview(host, data);
            const waitlist = LocalizationService.translations.Waitlist;
            const status = host.querySelector('.customer-waitlist-status');
            assert.ok(status.textContent.includes(waitlist[`customerWaitingExplanation${suffix}`] ?? waitlist.customerWaitingExplanation));
            assert.equal(host.querySelector('.order-overview-card').closest('details'), null);
            assert.equal(host.querySelector('.overview-timeline-current'), null);
            data.offers = [{ pendingPlaces: 1, expiresAt: data.serverTime }];
            renderOrderOverview(host, data);
            assert.ok(host.querySelector('.customer-waitlist-status').textContent.includes(waitlist.activeOffer));
            assert.ok(host.textContent.includes(waitlist[`customerOfferEmail${suffix}`] ?? waitlist.customerOfferEmail));
            await loadOrderOverview(host, { overview: async () => { throw new Error('offline'); } }, {}, null, false, true);
            assert.equal(host.querySelector('[role=alert]').textContent, strings[`failed${suffix}`]);
        }
    });
}

test('pending refund remains separate from confirmed received and net facts', t => {
    const host = setup(t), data = fixture();
    Object.assign(data.orders[0].payment, {received:1000,returned:0,net:1000,pending:300,totalOutstanding:0,dueNow:0,instructionsAvailable:false});
    renderOrderOverview(host,data);
    const amounts = host.querySelector('.overview-amounts');
    assert.ok(amounts);
    assert.match(amounts.textContent,/net/);
    assert.match(amounts.textContent,/pendingRefund/);
    assert.match(amounts.textContent,/300,00/);
    assert.equal(host.querySelector('.overview-refunded'),null);
    assert.equal(host.querySelectorAll('button').length,0);
});

test('discounted overview shows original admission then one three-row reduction summary', t => {
 const host=setup(t),data=fixture();
 data.people=[{id:2,currentOrderId:2,label:'Host',effectiveLifecycle:'admitted'}];data.offers=[];
 Object.assign(data.orders[0],{total:70,payment:null,discount:{code:'SAVE<unsafe>',base:100,discount:30,net:70,currency:'CZK'},items:[{ticketId:2,title:'Vstupné',basePrice:100,price:70,currency:'CZK'}]});
 renderOrderOverview(host,data);
 assert.match(host.querySelector('.overview-product-price').textContent,/100/);
 assert.equal(host.querySelector('.overview-order-total'),null);
 const summary=host.querySelector('.discount-summary');
 assert.equal(summary.querySelectorAll('.discount-summary-row').length,3);
 assert.match(summary.querySelector('.discount-summary-row:nth-child(2) dd').textContent,/^−30/);
 assert.match(summary.querySelector('.discount-summary-total dd').textContent,/70/);
 assert.equal(summary.querySelector('.discount-summary-code strong').textContent,'SAVE<unsafe>');
 assert.equal(summary.querySelector('unsafe'),null);
 assert.ok(host.querySelector('.overview-products').compareDocumentPosition(summary)&window.Node.DOCUMENT_POSITION_FOLLOWING);
 assert.equal(data.orders[0].items[0].price,70);
 data.orders[0].contribution={title:'Podpora <festivalu>',amount:15,currency:'CZK'};
 data.orders[0].total=85;
 renderOrderOverview(host,data);
 const contribution=host.querySelector('.order-contribution');
 assert.equal(contribution.querySelector('dt span').textContent,'Podpora <festivalu>');
 assert.equal(contribution.querySelector('festivalu'),null);
 assert.ok(contribution.querySelector('svg[aria-hidden="true"]'));
 assert.match(contribution.querySelector('dd').textContent,/15/);
 assert.ok(host.querySelector('.discount-summary').compareDocumentPosition(contribution)&window.Node.DOCUMENT_POSITION_FOLLOWING);
 assert.match(host.querySelector('.overview-order-total').textContent,/85/);
 delete data.orders[0].contribution;
 data.orders[0].state='storno';data.orders[0].total=0;
 renderOrderOverview(host,data);
 assert.match(host.querySelector('.discount-summary-total').textContent,/70/);
 assert.match(host.querySelector('.overview-order-total').textContent,/0/);
});

test('Meta consent is withdrawn using the scoped buyer capability and supports retry', async t => {
    const host = setup(t);
    const scope = { orderId: 1, token: 'a'.repeat(64) };
    const data = { ...fixture(), metaPurchaseConsent: true };
    const calls = [];
    const commands = {
        overview: async () => data,
        client: { rpc: async (name, params) => {
            calls.push({ name, params });
            return { data: calls.length === 2 };
        } },
    };
    await loadOrderOverview(host, commands, scope);
    const control = [...host.querySelectorAll('button')].find(button =>
        button.textContent.includes('metaPurchaseConsentWithdraw'));
    assert.ok(control);
    await control.onclick();
    assert.equal(control.disabled, false, 'a failure leaves withdrawal available to retry');
    await control.onclick();
    assert.equal(control.hidden, true);
    assert.deepEqual(calls, Array(2).fill({
        name: 'revoke_meta_purchase_consent',
        params: { p_token: scope.token, p_order_id: scope.orderId },
    }));
});

test('a later explicit advertising denial withdraws Meta consent; unknown consent never does', async t => {
    const host = setup(t);
    const scope = { orderId: 1, token: 'a'.repeat(64) };
    const results = [{error: new Error('scope unavailable')}, {data: true}];
    const calls = [];
    const commands = {
        overview: async () => ({ ...fixture(), metaPurchaseConsent: true }),
        client: { rpc: async (name, params) => { calls.push({ name, params }); return results.shift(); } },
    };
    await loadOrderOverview(host, commands, scope);
    const settle = () => new Promise(resolve => setTimeout(resolve, 0));
    const granted = {
        source: 'klaro', capturedAt: new Date(Date.now()-1000).toISOString(), consentRevision: 'b'.repeat(32),
        websiteOrigin: 'https://tickets.example', ad_storage: true, ad_user_data: true, ad_personalization: true,
    };
    const denied = {...granted, ad_user_data: false};
    for (const choice of [null, false, { marketing: false }, { marketing: true, purchaseConsent: null },
        { marketing: true, purchaseConsent: granted }, { purchaseConsent: {...denied, ad_storage:undefined} },
        { purchaseConsent: denied, expiresAt:1 }]) {
        withdrawOverviewPurchaseConsent(host, choice); await settle();
    }
    assert.equal(calls.length, 0, 'missing, disconnected or granted consent keeps the order consent');
    withdrawOverviewPurchaseConsent(host, { marketing: false, purchaseConsent: denied }); await settle();
    assert.equal(calls.length, 1);
    withdrawOverviewPurchaseConsent(host); await settle();
    assert.equal(calls.length, 2, 'a failed withdrawal is retried on the next poll');
    withdrawOverviewPurchaseConsent(host); await settle();
    assert.equal(calls.length, 2, 'a confirmed withdrawal is not repeated');
    assert.deepEqual(calls[0], { name: 'revoke_meta_purchase_consent', params: { p_token: scope.token, p_order_id: scope.orderId, p_denial: denied } });
    stopOrderOverview(host);
});

test('overview cleanup uses runtime destroy on stop and scope change',async t=>{
 const host=setup(t);let disposed=0,destroyed=0;
 const attach=()=>{host._purchaseSession={dispose:()=>disposed++};host._purchaseRuntime={destroy:()=>destroyed++};host._purchaseScope='old';};
 attach();stopOrderOverview(host);
 assert.equal(disposed,1);assert.equal(destroyed,1);assert.equal(host._purchaseScope,undefined);
 const original=DbForms.getMeasurementPolicy;DbForms.getMeasurementPolicy=async()=>null;
 t.after(()=>{stopOrderOverview(host);DbForms.getMeasurementPolicy=original;});
 attach();const data={...fixture(),measurementFormLink:'summer'};
 await loadOrderOverview(host,{overview:async()=>data},{orderId:17,token:'a'.repeat(64)});
 assert.equal(disposed,2);assert.equal(destroyed,2);assert.notEqual(host._purchaseScope,'old');
});
test('overview failure clears runtime scope and a successful retry recreates it',async t=>{
 const host=setup(t);let destroyed=0;
 const original=DbForms.getMeasurementPolicy;DbForms.getMeasurementPolicy=async()=>null;
 t.after(()=>{stopOrderOverview(host);DbForms.getMeasurementPolicy=original;});
 host._purchaseSession={dispose(){}};host._purchaseRuntime={destroy:()=>destroyed++};host._purchaseScope='old';
 await loadOrderOverview(host,{overview:async()=>{throw new Error('NETWORK');}},{orderId:17,token:'a'.repeat(64)});
 assert.equal(destroyed,1);assert.equal(host._purchaseScope,undefined);
 await loadOrderOverview(host,{overview:async()=>({...fixture(),measurementFormLink:'summer'})},{orderId:17,token:'a'.repeat(64)});
 assert.ok(host._purchaseSession);assert.ok(host._purchaseRuntime);assert.ok(host._purchaseScope);
});

test('overview subscribes to real auth boundary and account switch immediately retires grant',async t=>{
 const host=setup(t);let changed,unsubscribed=0;
 SupabaseService.getClient=()=>({auth:{onAuthStateChange:callback=>{changed=callback;return {data:{subscription:{unsubscribe:()=>unsubscribed++}}};}}});
 const original=DbForms.getMeasurementPolicy;DbForms.getMeasurementPolicy=async()=>null;
 t.after(()=>{stopOrderOverview(host);DbForms.getMeasurementPolicy=original;});
 await loadOrderOverview(host,{overview:async()=>({...fixture(),measurementFormLink:'summer'})},{orderId:17,token:'a'.repeat(64)});
 const session=host._purchaseSession;assert.ok(session);assert.equal(typeof changed,'function');
 session.grant={};session.state='active';const epoch=session.contextEpoch;
 changed('SIGNED_IN',{user:{id:'different-account'}});
 assert.equal(session.grant,null);assert.equal(session.contextEpoch,epoch+1);assert.equal(session.identity(),'different-account');
 stopOrderOverview(host);assert.equal(unsubscribed,1);
});
