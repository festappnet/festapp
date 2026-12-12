import { assertEquals, assertRejects, assertThrows } from "jsr:@std/assert";
import { createFakturoidGateway } from "./fakturoid.ts";
import {
  assertFakturoidVariableSymbol,
  buildFakturoidInvoicePayload,
} from "./fakturoidPayload.ts";

const config = {
  client_id: "test",
  client_secret: "test",
  slug: "test",
  subject_id: 1,
};

function order(currency: string, variableSymbol: string) {
  return {
    data: {},
    payment_info: {
      amount: 125.5,
      currency_code: currency,
      variable_symbol: variableSymbol,
      creditor_reference: currency === "EUR" ? "RF572441" : undefined,
      account_number: "CZ0000000000000000000000",
      account_number_human_readable: "000000-0000000000/0000",
    },
  };
}

function gateway(
  reply: (url: string, method: string, body?: Record<string, unknown>) => Response,
) {
  return createFakturoidGateway(((input: string | URL | Request, init?: RequestInit) => {
    const body = init?.body ? JSON.parse(String(init.body)) : undefined;
    return Promise.resolve(reply(String(input), init?.method ?? "GET", body));
  }) as typeof fetch);
}

Deno.test("EUR proforma prints the order RF and disables Fakturoid QR", () => {
  const payload = buildFakturoidInvoicePayload(
    order("EUR", "2441"), "Hvezda morska", "command-1", 42,
    "Tenant note", "2026-08-23",
  );
  assertEquals(payload.variable_symbol, "2441");
  assertEquals(payload.note, "SEPA reference: RF572441\n\nTenant note");
  assertEquals(payload.qr_payment, false);
  assertThrows(
    () => buildFakturoidInvoicePayload(order("EUR", "42"), "Event", "cmd", 42),
    Error, "FAKTUROID_EUR_REFERENCE_INVALID",
  );
});

Deno.test("CZK proforma lets Fakturoid assign its variable symbol", () => {
  const payload = buildFakturoidInvoicePayload(
    order("CZK", "987654"), "Long tenant unit", "command-2", 43,
    undefined, "2026-08-23",
  );
  assertEquals(payload.variable_symbol, undefined);
  assertEquals(payload.qr_payment, false);
  assertEquals(
    (payload.lines as Array<{ unit_name: string }>)[0].unit_name,
    "Long tenan",
  );
});

Deno.test("EUR invoice must preserve the RF numeric VS", () => {
  assertFakturoidVariableSymbol({ variable_symbol: 987654 }, "987654");
  assertThrows(
    () => assertFakturoidVariableSymbol({ variable_symbol: "20260950" }, "987654"),
    Error, "FAKTUROID_VARIABLE_SYMBOL_MISMATCH",
  );
});

Deno.test("checkout adopts the Fakturoid CZK VS without mutating its input", async () => {
  const sent: Record<string, unknown>[] = [];
  const client = gateway((url, method, body) => {
    if (url.endsWith("/oauth/token")) return Response.json({ access_token: "token" });
    if (method === "GET") return Response.json([]);
    sent.push(body!);
    return Response.json({ id: 55, variable_symbol: "20260950", qr_payment: false });
  });
  const input = order("CZK", "987654");
  const variableSymbol = await client.preparePayment({
    config, order: input, unitName: "Test unit", commandId: "command-1",
  });
  assertEquals(variableSymbol, "20260950");
  assertEquals(input.payment_info.variable_symbol, "987654");
  assertEquals(sent.length, 1);
  assertEquals(sent[0].variable_symbol, undefined);
  assertEquals(sent[0].qr_payment, false);
});

Deno.test("email phase cannot create a second proforma", async () => {
  const client = gateway((url) => url.endsWith("/oauth/token")
    ? Response.json({ access_token: "token" })
    : Response.json([]));
  await assertRejects(
    () => client.getEmailAttachment({ config, order: order("CZK", "1"), commandId: "command-1" }),
    Error, "FAKTUROID_INVOICE_NOT_READY",
  );
});

Deno.test("checkout keeps Fakturoid client when the form has no name", async () => {
  const methods: string[] = [];
  const client = gateway((url, method) => {
    methods.push(method);
    return url.endsWith("/oauth/token")
      ? Response.json({ access_token: "token" })
      : Response.json([{ id: 55, variable_symbol: "987654", qr_payment: false }]);
  });
  const result = await client.preparePayment({
    config, order: order("CZK", "987654"), unitName: "Test unit",
    commandId: "command-1",
  });
  assertEquals(result, "987654");
  assertEquals(methods, ["POST", "GET"]);
});

Deno.test("checkout completes the client update before accepting a named buyer", async () => {
  const requests: Array<{ method: string; body?: Record<string, unknown> }> = [];
  const client = gateway((url, method, body) => {
    requests.push({ method, body });
    if (url.endsWith("/oauth/token")) return Response.json({ access_token: "token" });
    if (method === "GET") return Response.json([{
      id: 55, variable_symbol: "2441", note: "Existing note", qr_payment: true,
    }]);
    return Response.json({
      id: 55, variable_symbol: "2441", note: body!.note, qr_payment: body!.qr_payment,
    });
  });
  const input = order("EUR", "2441");
  input.data = { name: "Eva", surname: "Nováková" };
  const result = await client.preparePayment({
    config, order: input, unitName: "Test unit", commandId: "command-1",
  });
  assertEquals(result, "2441");
  assertEquals(requests.map((item) => item.method), ["POST", "GET", "PUT"]);
  assertEquals(requests[2].body?.client_name, "Eva Nováková");
  assertEquals(requests[2].body?.variable_symbol, "2441");
  assertEquals(requests[2].body?.note, "SEPA reference: RF572441\n\nExisting note");
  assertEquals(requests[2].body?.qr_payment, false);
});

Deno.test("EUR checkout rejects a proforma when Fakturoid keeps its QR enabled", async () => {
  const client = gateway((url, method) => {
    if (url.endsWith("/oauth/token")) return Response.json({ access_token: "token" });
    if (method === "GET") return Response.json([]);
    return Response.json({
      id: 55, variable_symbol: "2441", note: "SEPA reference: RF572441", qr_payment: true,
    });
  });
  await assertRejects(
    () => client.preparePayment({
      config, order: order("EUR", "2441"), unitName: "Test unit", commandId: "command-1",
    }),
    Error, "FAKTUROID_INVOICE_QR_NOT_DISABLED",
  );
});

Deno.test("failed client update rejects checkout", async () => {
  const client = gateway((url, method) => {
    if (url.endsWith("/oauth/token")) return Response.json({ access_token: "token" });
    if (method === "GET") return Response.json([{ id: 55, variable_symbol: "123456" }]);
    return new Response("unavailable", { status: 503 });
  });
  const input = order("CZK", "123456");
  input.data = { name: "Eva" };
  await assertRejects(
    () => client.preparePayment({
      config, order: input, unitName: "Test unit", commandId: "command-1",
    }),
    Error, "Fakturoid patch failed 503",
  );
});

Deno.test("EUR invoice mismatch is rejected before any patch", async () => {
  const client = gateway((url, method) => url.endsWith("/oauth/token")
    ? Response.json({access_token:"token"}) : method === "GET"
    ? Response.json([{id:1,variable_symbol:"99"}]) : (()=>{throw Error("must not patch");})());
  await assertRejects(()=>client.preparePayment({config,order:order("EUR","2441"),unitName:"Test",commandId:"same"}),Error,"FAKTUROID_VARIABLE_SYMBOL_MISMATCH");
});
Deno.test("ambiguous invoice lookup cannot select the first document or create another", async () => {
  const client=gateway(url=>url.endsWith("/oauth/token")?Response.json({access_token:"token"}):Response.json([{id:1},{id:2}]));
  await assertRejects(()=>client.preparePayment({config,order:order("CZK","42"),unitName:"Test",commandId:"same"}),Error,"FAKTUROID_INVOICE_LOOKUP_AMBIGUOUS");
});

Deno.test("invoice deletion uses checkout identity and DELETE, never POST invoice creation", async () => {
  const calls: string[] = [];
  const client = gateway((url, method) => {
    if (url.endsWith('/oauth/token')) return Response.json({ access_token: 'token' });
    calls.push(`${method} ${url}`);
    return method === 'DELETE' ? new Response(null, { status: 204 })
      : Response.json([{ id: 55, variable_symbol: '123' }]);
  });
  await client.deleteInvoice({ config, commandId: 'checkout', variableSymbol: '123' });
  assertEquals(calls, [
    'GET https://app.fakturoid.cz/api/v3/accounts/test/invoices.json?custom_id=checkout',
    'DELETE https://app.fakturoid.cz/api/v3/accounts/test/invoices/55.json',
  ]);
});

for (const status of [403, 422, 429, 500]) {
  Deno.test(`invoice deletion rejects provider status ${status}`, async () => {
    const client = gateway((url, method) => url.endsWith('/oauth/token')
      ? Response.json({ access_token: 'token' })
      : method === 'DELETE' ? new Response(null, { status })
      : Response.json([{ id: 55, variable_symbol: '123' }]));
    await assertRejects(() => client.deleteInvoice({ config, commandId: 'checkout', variableSymbol: '123' }), Error, `Fakturoid delete failed ${status}`);
  });
}

Deno.test('invoice deletion is idempotent when the invoice is already absent', async () => {
  const client = gateway((url) => url.endsWith('/oauth/token')
    ? Response.json({ access_token: 'token' }) : Response.json([]));
  await client.deleteInvoice({ config, commandId: 'checkout', variableSymbol: '123' });
});

Deno.test('legacy deletion uses fulltext search and verifies the detailed VS', async () => {
  const calls: string[] = [];
  const client = gateway((url, method) => {
    calls.push(`${method} ${url}`);
    if (url.endsWith('/oauth/token')) return Response.json({ access_token: 'token' });
    if (url.includes('/search.json?query=123')) return Response.json([{ id: 55 }]);
    if (method === 'DELETE') return new Response(null, { status: 204 });
    return Response.json({ id: 55, variable_symbol: '123' });
  });
  await client.deleteInvoice({ config, variableSymbol: '123' });
  assertEquals(calls.at(-1), 'DELETE https://app.fakturoid.cz/api/v3/accounts/test/invoices/55.json');
  assertEquals(calls.length, 4);
});

Deno.test('invoice deletion rejects ambiguous lookup and a mismatched VS', async () => {
  for (const invoices of [[{ id: 1 }, { id: 2 }], [{ id: 1, variable_symbol: '999' }]]) {
    let deleted = false;
    const client = gateway((url, method) => {
      if (method === 'DELETE') deleted = true;
      return url.endsWith('/oauth/token') ? Response.json({ access_token: 'token' }) : Response.json(invoices);
    });
    await assertRejects(() => client.deleteInvoice({ config, commandId: 'checkout', variableSymbol: '123' }));
    assertEquals(deleted, false);
  }
});

Deno.test("discount invoice uses the immutable net lines and rejects a mismatched total", () => {
  const discounted = {
    ...order("CZK", "123456"),
    data: { discount: {code:"SAVE",base:150,discount:24.5,net:125.5,currency:"CZK"},
      tickets: [{products:[{title:"Admission",price:80.25},{title:"Dinner",price:45.25}]}] },
  };
  const payload=buildFakturoidInvoicePayload(discounted,"Event","command",1);
  assertEquals(payload.lines,[{name:"Admission",quantity:1,unit_price:"80.25",vat_rate:0},{name:"Dinner",quantity:1,unit_price:"45.25",vat_rate:0}]);
  assertThrows(()=>buildFakturoidInvoicePayload({...discounted,payment_info:{...discounted.payment_info,amount:150}},"Event","command",1),Error,"FAKTUROID_ORDER_SNAPSHOT_INVALID");
});

Deno.test('email overview renders the same base discount and net without subtracting twice',async()=>{
  const {generateFullOrder}=await import('../_shared/orderOverview.ts');
  for (const lang of ['cs','en'] as const) {
    const html=generateFullOrder({discount:{code:'SAVE10',base:100,discount:19.75,net:80.25,currency:'CZK'}},
      [{ticket_symbol:'TICKET1',products:[{title:'Admission',price:80.25,currency_code:'CZK'}]}],[],lang);
    assertEquals(html.includes('SAVE10'),true);
    assertEquals(/80[,.]25/.test(html),true);
    assertEquals(/19[,.]75/.test(html),true);
    assertEquals(/60[,.]50/.test(html),false);
  }
});

Deno.test("CZK customer update preserves the provider symbol and email requires the committed symbol", async () => {
  const patches: Record<string, unknown>[] = [];
  const client = gateway((url, method, body) => {
    if (url.endsWith("/oauth/token")) return Response.json({ access_token: "token" });
    if (method === "GET") return Response.json([{ id: 55, variable_symbol: "20260950", qr_payment: false }]);
    patches.push(body!);
    return Response.json({ id: 55, variable_symbol: "20260950", qr_payment: false });
  });
  const input = { ...order("CZK", "4830"), data: { name: "Eva" } };
  assertEquals(await client.preparePayment({ config, order: input, commandId: "same", unitName: "Test" }), "20260950");
  assertEquals(patches[0].variable_symbol, undefined);
  await assertRejects(() => client.getEmailAttachment({ config, order: input, commandId: "same" }), Error, "FAKTUROID_VARIABLE_SYMBOL_MISMATCH");
  input.payment_info.variable_symbol = "20260950";
  assertEquals((await client.getEmailAttachment({ config, order: input, commandId: "same" })).variableSymbol, "20260950");
});

Deno.test("contribution appears once on a discounted proforma and confirmation email", async () => {
  const contribution = {fieldId: 7, title: "Support <the festival>", amount: 30.25, currency: "CZK"};
  const sale = order("CZK", "123456");
  const tickets = [{ticket_symbol: "TICKET1", products: [{title: "Admission", price: 80.25, currency_code: "CZK"}]}];
  const data = {contribution, tickets, discount: {code: "SAVE", base: 100, discount: 19.75, net: 80.25, currency: "CZK"}};
  const payment_info = {...sale.payment_info, amount: 110.5};
  const payload = buildFakturoidInvoicePayload({...sale, data, payment_info}, "Event", "id", 1);
  assertEquals(payload.lines, [
    {name: "Admission", quantity: 1, unit_price: "80.25", vat_rate: 0},
    {name: contribution.title, quantity: 1, unit_price: "30.25", vat_rate: 0},
  ]);
  const {generateFullOrder} = await import("../_shared/orderOverview.ts");
  const body = generateFullOrder(data, tickets, [], "en");
  assertEquals(body.split("Support &lt;the festival&gt;").length, 2);
  assertEquals(body.includes("Support <the festival>"), false);
  assertEquals(body.indexOf("Discounted price") < body.indexOf("order-contribution-summary"), true);
  const summary = body.split('class="order-contribution-summary"')[1].split("</table>")[0];
  assertEquals(summary.includes('aria-hidden="true"'), true);
  assertEquals(summary.match(/text-align:right/g)?.length, 2);
  assertEquals(summary.indexOf("Support &lt;the festival&gt;") < summary.indexOf("Total Price"), true);
  assertEquals(body.split("Total Price").length, 2);
  assertEquals(/110[,.]5/.test(body), true);
  assertEquals(/Original sale before cancellation/.test(body), false);
  const plain = generateFullOrder({contribution: {...contribution, title: " "}}, tickets, [], "cs");
  assertEquals(plain.includes("Příspěvek"), true);
  assertEquals(plain.split("Celková cena").length, 2);
  const cancelledBody = generateFullOrder(data, [], [], "en");
  assertEquals(cancelledBody.includes("order-contribution-summary"), false);
  assertEquals(cancelledBody.includes("Support &lt;the festival&gt;"), false);
});
