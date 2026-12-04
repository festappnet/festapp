import test from 'node:test';
import assert from 'node:assert/strict';
import {overviewItemChanges} from '../../src/components/forms/order_overview_details.js';
test('history diff preserves duplicate instances and separates tickets',()=>{
 const a={ticketId:1,id:10,title:'Dinner',price:100}, b={...a,ticketId:2};
 const result=overviewItemChanges([a,a,b],[a,{...b,price:150},{ticketId:2,id:11,title:'Seat',price:50}]);
 assert.deepEqual(result.map(c=>c.kind),['removed','changed','added']);
 assert.equal(result[0].before.ticketId,1);
 assert.equal(result[1].before.price,100); assert.equal(result[1].after.price,150);
 assert.deepEqual(overviewItemChanges([a,b],[b,a]),[]);
});

test('product row shows table and seat beside the correct price without interpreting labels as HTML', async () => {
 const {JSDOM}=await import('jsdom');
 const {renderOverviewProducts}=await import('../../src/components/forms/order_overview_details.js');
 const dom=new JSDOM('<main></main>'); globalThis.document=dom.window.document;
 try {
  const host=document.querySelector('main');
  renderOverviewProducts(host,[{title:'Místo',price:450,spotGroupTitle:'7',spotTitle:'<b>3</b>'},{title:'Lunch',price:100}],'CZK',(price,currency)=>`${price} ${currency}`);
  const details=host.querySelectorAll('.overview-product-seating');
  assert.equal(details.length,1); assert.match(details[0].textContent,/7.*<b>3<\/b>/);
  assert.equal(details[0].querySelector('b'),null);
  assert.match(details[0].closest('li').textContent,/450 CZK/);
 } finally {dom.window.close();delete globalThis.document;}
});

test('original prices are explicit for discounted order rows; history keeps net prices', async () => {
 const {JSDOM}=await import('jsdom');
 const {renderOverviewProducts}=await import('../../src/components/forms/order_overview_details.js');
 const dom=new JSDOM('<main></main>'); globalThis.document=dom.window.document;
 try {
  const host=document.querySelector('main');
  const items=[{title:'Vstupné',basePrice:100,price:70},{title:'Bezplatný doprovod',basePrice:0,price:0},{title:'Starší položka',price:25}];
  renderOverviewProducts(host,items,'CZK',value=>String(value),{originalPrices:true});
  assert.deepEqual([...host.querySelectorAll('.overview-product-price')].map(n=>n.textContent),['100','0','25']);
  host.replaceChildren();
  renderOverviewProducts(host,items,'CZK',value=>String(value));
  assert.deepEqual([...host.querySelectorAll('.overview-product-price')].map(n=>n.textContent),['70','0','25']);
  assert.equal(items[0].price,70);
 } finally {dom.window.close();delete globalThis.document;}
});

test('answer-only changes use the exact sold unit and render changed labels as text', async () => {
    const {JSDOM} = await import('jsdom');
    const {renderOverviewChanges} = await import('../../src/components/forms/order_overview_details.js');
    const dom = new JSDOM('<main></main>');
    globalThis.document = dom.window.document;
    try {
        const first = {ticketId:1, id:10, orderItemId:41, title:'Festival shirt', price:250};
        const second = {...first, orderItemId:42};
        const after = {...second, buyerAnswersChanged:true, changedBuyerFieldLabels:['<b>Dedication</b>']};
        const host = document.querySelector('main');
        renderOverviewChanges(host, {itemsBefore:[first, second], itemsAfter:[first, after]}, 'Guest', [], String, false);
        assert.equal(host.querySelectorAll('.overview-change').length, 1);
        assert.match(host.textContent, /<b>Dedication<\/b>/);
        assert.equal(host.querySelector('b'), null);
    } finally {
        dom.window.close();
        delete globalThis.document;
    }
});
