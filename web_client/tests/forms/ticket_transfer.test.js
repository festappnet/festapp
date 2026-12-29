import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { JSDOM } from 'jsdom';
import { renderCustomerOrderChanges } from '../../src/components/forms/customer_order_changes.js';
import { mountTicketTransferRecipient } from '../../src/components/forms/ticket_transfer_recipient.js';
import { LocalizationService } from '../../src/services/localization_service.js';

const token = 'b'.repeat(64);
const url = 'https://tickets.test/form/ples-u-lipy';
const scope = {orderId: 10, token: 'a'.repeat(64)};
const fixture = {root: {id: 10}, people: [{id: 42, label: 'Eva Nováková'}],
    orders: [{items: [{ticketId: 42, title: 'Vstupné', spotTitle: '12'}]}],
    ticketTransfers: {eligibleTicketIds: [42], priceLimits: {42: {maximum: '1500.00', currency: 'CZK'}}, methods: ['free', 'bank', 'stripe'], offers: []}};
const pause = () => new Promise(resolve => setImmediate(resolve));
const findButton = (host, label) => [...host.querySelectorAll('button')].find(button => button.textContent === label);
const openingScript = readFileSync(new URL('../../index.html', import.meta.url), 'utf8').match(/<script>([\s\S]*?)<\/script>/)[1];

function setup(t, location = url) {
    const dom = new JSDOM('<main></main>', {url: location, runScripts: 'outside-only'});
    globalThis.window = dom.window;
    globalThis.document = dom.window.document;
    LocalizationService.currentLocale = 'cs';
    LocalizationService.translations = JSON.parse(readFileSync(new URL('../../../assets/translations/cs.json', import.meta.url)));
    t.after(() => dom.window.close());
    return document.querySelector('main');
}
function client(handler) {
    return {functions: {invoke: async (name, {body}) => ({data: await handler(name, body)})}};
}

test('seller offer selects exactly one ticket and collects payout details only for paid resale', async t => {
    const host = setup(t);
    const calls = [];
    renderCustomerOrderChanges(host, fixture, scope, client((name, body) => {
        calls.push({name, body}); return {code: 202};
    }), async () => {});
    findButton(host, 'Předat nebo prodat vstupenku').click();
    const form = host.querySelector('form');
    form.elements.ticketId.value = '42';
    form.elements.ticketId.dispatchEvent(new window.Event('change', {bubbles: true}));
    form.elements.buyerEmail.value = 'jan@example.net';
    assert.equal(form.elements.sellerIban.disabled, true);
    form.querySelector('[value="stripe"]').click();
    assert.equal(form.elements.sellerIban.required, true);
    form.elements.sellerIban.value = 'CZ6508000000192000145399';
    form.elements.sellerName.value = 'Eva Nováková';
    assert.match(host.textContent, /Nejvyšší cena za tuto vstupenku je 1\s500,00/);
    const price = form.elements.amount;
    price.value = '1500,01';
    price.dispatchEvent(new window.Event('input', {bubbles: true}));
    form.requestSubmit();
    assert.equal(price.validity.customError, true);
    assert.deepEqual(calls, []);
    price.value = '1500,00';
    price.dispatchEvent(new window.Event('input', {bubbles: true}));
    assert.equal(price.validity.customError, false);
    price.value = '1000,50';
    price.dispatchEvent(new window.Event('input', {bubbles: true}));
    form.requestSubmit();
    await pause();
    assert.equal(calls.length, 2);
    const {commandId, ...challenge} = calls[0].body;
    assert.equal(calls[0].name, 'customer-order-changes');
    assert.match(commandId, /^[0-9a-f-]{36}$/);
    assert.deepEqual(calls[1].body, {action: 'challenge_status', token: scope.token, orderId: 10, commandId});
    assert.deepEqual(challenge, {
        action: 'challenge', token: scope.token, orderId: 10, operation: 'transfer',
        payload: {ticketId: 42, buyerEmail: 'jan@example.net', method: 'stripe', amount: '1000.50',
            sellerIban: 'CZ6508000000192000145399', sellerName: 'Eva Nováková'},
    });
    assert.match(host.textContent, /Doručení se nepodařilo potvrdit/);
});

test('verified seller reviews the server amounts and explicitly creates the offer', async t => {
    const host = setup(t);
    window.__festappCustomerChangeToken = token;
    const calls = [];
    const amount = {gross: '500.00', fee: '12.30', sellerNet: '487.70', currency: 'CZK'};
    const payload = {ticketId: 42, buyerEmail: 'jan@example.net', method: 'stripe'};
    renderCustomerOrderChanges(host, fixture, scope, client((name, body) => {
        calls.push(body);
        if (body.action === 'resolve') return {code: 200, orderId: 10, operation: 'transfer', payload};
        if (body.action === 'preview') return {code: 200, ...amount, fingerprint: 'c'.repeat(64)};
        return {code: 200};
    }), async () => {});
    await pause();
    assert.deepEqual(calls.map(body => body.action), ['resolve', 'preview']);
    assert.match(host.textContent, /487,70/);
    assert.match(host.textContent, /Srážka z výplaty/);
    findButton(host, 'Potvrdit vytvoření nabídky').click();
    await pause();
    assert.equal(calls[2].action, 'command');
    assert.equal(calls[2].fingerprint, 'c'.repeat(64));
    assert.deepEqual(calls[2].payload, payload);
});

test('private invitation and return scrub secrets and consume tab-scoped storage once', t => {
    setup(t, url + '?lang=cs&utm_source=removed#ticket-transfer=' + token);
    window.eval(openingScript);
    assert.equal(window.__festappPrivateTicketTransfer, true);
    assert.equal(window.__festappTicketTransferToken, token);
    assert.equal(window.location.href, url + '?lang=cs');
    assert.equal(window.localStorage.length, 0);
    const scopeKey = 'festapp:ticket-transfer:/form/ples-u-lipy';
    const otherScope = 'festapp:ticket-transfer:/form/other';
    window.sessionStorage.setItem(scopeKey, token);
    window.sessionStorage.setItem(otherScope, 'e'.repeat(64));
    window.history.replaceState(null, '', url + '?ticket-transfer-return=1');
    window.eval(openingScript);
    assert.equal(window.location.href, url);
    assert.equal(window.__festappTicketTransferToken, token);
    assert.equal(window.sessionStorage.getItem(scopeKey), null);
    assert.equal(window.sessionStorage.getItem(otherScope), 'e'.repeat(64));
    window.history.replaceState(null, '', url + '?ticket-transfer-return=1');
    window.eval(openingScript);
    assert.equal(window.__festappTicketTransferToken, '');
});

test('recipient sees the new ticket only once their offer has completed', async t => {
    const host = setup(t);
    const calls = [];
    const data = {method: 'bank', eventTitle: 'Ples u Lípy', ticketLabel: 'Stůl 3, místo 12',
        gross: '500.00', currency: 'CZK'};
    await mountTicketTransferRecipient(host, client((name, body) => {
        assert.equal(name, 'ticket-transfer');
        calls.push(body);
        if (body.action === 'accept') return {status: 'awaiting_payment', ...data, bankInstructions: {
            iban: 'CZ6508000000192000145399', variableSymbol: '2400123',
        }};
        return {status: calls.length > 1 ? 'completed' : 'offered', ...data};
    }), token);
    assert.match(host.textContent, /Ples u Lípy/);
    assert.equal(findButton(host, 'Stáhnout vstupenku (PDF)'), undefined);
    findButton(host, 'Přijmout a pokračovat k platbě').click();
    await pause();
    assert.match(host.textContent, /2400123/);
    assert.equal(findButton(host, 'Stáhnout vstupenku (PDF)'), undefined);
    findButton(host, 'Ověřit aktuální stav').click();
    await pause();
    assert.ok(findButton(host, 'Stáhnout vstupenku (PDF)'));
    assert.deepEqual(calls.map(body => body.action), ['status', 'accept', 'status']);
    assert.ok(calls.every(body => body.token === token));
});

test('recipient refuses a forged Stripe origin without sending the capability', async t => {
    const host = setup(t);
    await mountTicketTransferRecipient(host, client(() => ({
        status: 'awaiting_payment', method: 'stripe', gross: '500', currency: 'CZK',
        checkoutUrl: 'https://checkout.stripe.com.evil.test/pay',
    })), token);
    assert.equal(host.querySelector('a[href]'), null);
    assert.ok(findButton(host, 'Načíst platbu kartou'));
    assert.equal(window.sessionStorage.length, 0);
});

test('seller can request a verification email for a withdrawable offer only', async t => {
    const host = setup(t);
    const calls = [];
    const id = '1c117e76-9bc5-4c50-9a7a-f4302900e6ea';
    const data = {...fixture, ticketTransfers: {eligibleTicketIds: [], methods: [], offers: [
        {id, ticketId: 42, status: 'offered', canWithdraw: true},
        {id: 'another-offer', ticketId: 42, status: 'completed', canWithdraw: false},
    ]}};
    renderCustomerOrderChanges(host, data, scope, client((name, body) => {
        calls.push(body); return {code: 202};
    }), async () => {});
    const controls = [...host.querySelectorAll('button')].filter(button => button.textContent === 'Zrušit nabídku');
    assert.equal(controls.length, 1);
    controls[0].click();
    await pause();
    assert.equal(calls.length, 2);
    const {commandId, ...challenge} = calls[0];
    assert.deepEqual(challenge, {action: 'challenge', token: scope.token, orderId: 10, operation: 'transfer',
        payload: {withdrawTransferId: id}});
    assert.deepEqual(calls[1], {action: 'challenge_status', token: scope.token, orderId: 10, commandId});
});

test('completed recipient can open the same-origin Wallet with a fragment-only credential', async t => {
    const host = setup(t);
    const completed = {status: 'completed', method: 'free'};
    await mountTicketTransferRecipient(host, client(() => ({...completed, walletOrigin: 'https://other.invalid'})), token);
    assert.equal(host.querySelector('a[href]'), null);
    host.replaceChildren();
    await mountTicketTransferRecipient(host, client(() => ({...completed, walletOrigin: 'https://tickets.test'})), token);
    const link = host.querySelector('a[href]');
    assert.equal(link.href, 'https://tickets.test/wallet?lang=cs#' + token);
    assert.equal(link.rel, 'noopener noreferrer');
});

test('card checkout leaves the capability only in the current tab and consumes it on return', async t => {
    const host = setup(t);
    const checkout = 'https://checkout.stripe.com/c/pay/cs_test_synthetic';
    await mountTicketTransferRecipient(host, client(() => ({
        status: 'awaiting_payment', method: 'stripe', gross: '500', currency: 'CZK', checkoutUrl: checkout,
    })), token);
    const link = host.querySelector('a[href]');
    assert.equal(link.href, checkout);
    assert.equal(link.rel, 'noreferrer');
    assert.equal(window.sessionStorage.length, 0);
    link.addEventListener('click', event => event.preventDefault());
    link.click();
    assert.equal(window.sessionStorage.getItem('festapp:ticket-transfer:/form/ples-u-lipy'), token);
    assert.equal(window.localStorage.length, 0);
    window.history.replaceState(null, '', url + '?ticket-transfer-return=1');
    window.eval(openingScript);
    assert.equal(window.location.href, url);
    assert.equal(window.__festappTicketTransferToken, token);
    assert.equal(window.sessionStorage.length, 0);
});
