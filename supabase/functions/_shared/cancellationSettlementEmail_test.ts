import { assertStringIncludes, assertEquals } from "jsr:@std/assert@1";
import { cancellationOrderTemplateValues, cancellationPayment, cancellationSettlementEmail, cancellationSettlementFallback, type CancellationEmailSnapshot } from "./cancellationSettlementEmail.ts";
import { renderResolvedEmail } from "./emailDelivery.ts";

const snapshot: CancellationEmailSnapshot = {
  revision: 2, full: false, ticketCount: 1, balance: 4250, pending: 0, directionBlocked: false,
  currency: "CZK", dueOn: "2026-12-29", originalPrice: 8750, originalCurrency: "CZK",
  band: { method: "fixed", value: 4250, currency: "CZK", per: "order" },
  payment: {amount: 170, currency: "EUR", account: "CZ6508000000192000145399",
    creditor: "<Example>", variableSymbol: 2045, creditorReference: "RF72TEST"},
};

Deno.test("custom cancellation templates opt into the detailed block and retain payment instructions", () => {
  const details = cancellationSettlementEmail(snapshot, "en");
  const notice = cancellationSettlementFallback(snapshot, "en");
  for (const [html, detailed] of [
    ["<p>Cancelled {{amount}}</p>", false],
    ["<p>Cancelled {{amount}}</p><!-- {{cancellationSettlement}} -->", false],
    ["<p>Cancelled {{amount}}</p>{{cancellationSettlement}}", true],
    ["<!-- {{cancellationSettlement}} -->{{cancellationSettlement}}<p>Cancelled {{amount}}</p>{{cancellationSettlement}}", true],
  ] as const) {
    const prepared = renderResolvedEmail({
      to: "buyer@example.invalid", templateCode: "TICKET_ORDER_STORNO",
      substitutions: {amount: "8750 CZK", cancellationSettlement: details}, cancellationNotice: notice,
    }, {template: {id: 1, subject: "Cancellation", html}});
    assertStringIncludes(prepared.html, "170 EUR");
    assertStringIncludes(prepared.html, "RF72TEST");
    assertStringIncludes(prepared.html, "&lt;Example&gt;");
    assertStringIncludes(prepared.html, "8750 CZK");
    assertEquals(prepared.html.split("Cancellation summary").length, detailed ? 2 : 1);
    assertEquals(prepared.html.split("170 EUR").length, 2);
    assertEquals(prepared.html.includes("<Example>"), false);
  }
});

Deno.test("a cancellation without terms uses a short notice even where a detailed block is authored", () => {
  const data = {...snapshot, band: null};
  const details = cancellationSettlementEmail(data, "en");
  assertEquals(details, cancellationSettlementFallback(data, "en"));
  assertEquals(details.includes("Cancellation summary"), false);
  assertStringIncludes(details, 'Amount due: <strong style="white-space: nowrap;">4250 CZK</strong>');
  assertStringIncludes(details, "RF72TEST");
});

Deno.test("manual exchange rate shows both conversion directions", () => {
  const html = cancellationSettlementEmail({
    ...snapshot, fx: {rate: 25, units: 1, mode: "manual"}, collectionAmount: 170, collectionCurrency: "EUR",
    fxConversions: [{fromCurrency: "EUR", fromAmount: 50, toCurrency: "CZK", toAmount: 1250}],
  }, "cs");
  assertStringIncludes(html, "Ručně zadaný kurz");
  assertStringIncludes(html, "50 EUR × 25 = 1250 CZK");
  assertStringIncludes(html, "4250 CZK ÷ 25 = 170 EUR");
});

Deno.test("unpaid cancellation without a fee and deferred review send a plain cancellation", () => {
  for (const data of [
    {...snapshot, balance: null, payment: null},
    {...snapshot, balance: 0, fee: 0, paid: 0, returned: 0, payment: null},
  ]) {
    for (const full of [true, false]) {
      const current = {...data, full};
      const block = cancellationSettlementEmail(current, "cs");
      const values = cancellationOrderTemplateValues("Koncert", "A123", "formal", "cs", current);
      assertEquals(block, "");
      assertStringIncludes(values.orderCommunication,
        full ? "byla stornována" : "Zbývající rezervace platí");
      for (const html of ["<p>Custom text</p>{{cancellationSettlement}}", "{{orderCommunication}}{{cancellationSettlement}}"]) {
        const prepared = renderResolvedEmail({
          to: "buyer@example.invalid", templateCode: "TICKET_ORDER_STORNO",
          substitutions: {...values, cancellationSettlement: block},
          cancellationNotice: block || values.orderCommunication,
        }, {template: {id: 1, subject: "Cancellation", html}});
        assertEquals(prepared.html.split(values.orderCommunication).length, 2);
        assertEquals(prepared.html.includes("Vypořádání"), false);
      }
    }
  }
});

Deno.test("a confirmed fee can be due on an unpaid order, and a paid settlement can be even", () => {
  const unpaid = {...snapshot, paid: 0, fee: 4250, returned: 0};
  const request = cancellationSettlementEmail(unpaid, "en");
  for (const text of ["Please pay", "Dec 29, 2026", "170 EUR", "4250 CZK", "Payment Details:", "CZ65 0800"]) {
    assertStringIncludes(request, text);
  }
  const even = {...snapshot, balance: 0, paid: 100, fee: 100, returned: 0, payment: null};
  assertStringIncludes(cancellationSettlementEmail(even, "en"), "There is no balance due");
});

Deno.test("a reverse-direction message contains no payment instructions", () => {
  const blocked = cancellationSettlementEmail({...snapshot, directionBlocked: true}, "en");
  assertStringIncludes(blocked, "A previous refund is still pending");
  assertEquals(blocked.includes("RF72TEST"), false);
});

Deno.test("confirmed cancellation shows the applicable rule and credits only payments allocated to cancelled places", () => {
  const settlement: CancellationEmailSnapshot = {
    ...snapshot, balance: 400, calculatedFee: 550, fee: 550, paid: 200, returned: 50,
    days: 3, band: { method: "percent", value: "50", from: 0, to: 7 }, basis: "net",
    calculationBasisAmount: 1000, surchargeTotal: 50, showBreakdown: true,
    priceSummary: [{ currency: "CZK", gross: 1250, discount: 250, net: 1000 }],
    payment: { ...snapshot.payment!, amount: 400, currency: "CZK", account: "123/0100", creditorReference: null },
  };
  const cs = cancellationSettlementEmail(settlement, "cs");
  for (const text of ["3 dny před akcí", "50 % z ceny stornovaných míst po slevách", "Základ pro výpočet poplatku", "1000 CZK × 50 % + 50 CZK = 550 CZK",
    "1250 CZK", "-250 CZK", "550 CZK", "-200 CZK", "+50 CZK", "400 CZK", "uhraďte", "29. 12. 2026",
    "Variabilní symbol", "2045", "Zbývající rezervace platí"]) assertStringIncludes(cs, text);
  assertEquals(cs.includes("8750"), false);
  const en = cancellationSettlementEmail({...settlement, showBreakdown: false, basis: "gross"}, "en");
  assertStringIncludes(en, "before discounts");
  assertEquals(en.includes("1250 CZK"), false);
  const adjusted = cancellationSettlementEmail({
    ...settlement, showBreakdown: false, balance: -250, fee: 4100, paid: 4400, returned: 50,
    calculationBasisAmount: 8750, calculatedFee: 4375, surchargeTotal: 0, payment: null,
    onSiteCharges: [{amount: 170, currency: "EUR", convertedAmount: 4250}],
  }, "cs");
  for (const text of ["individuálně", "Základ pro výpočet poplatku (po slevách)", "8750 CZK × 50 % = 4375 CZK",
    "Storno poplatek po úpravě", "Výpočet vratky", "4400 CZK − 4100 CZK − 50 CZK = 250 CZK"]) {
    assertStringIncludes(adjusted, text);
  }
});

Deno.test("fixed fee and pending refund do not invite a second payment", () => {
  const refund: CancellationEmailSnapshot = {
    ...snapshot, balance: -100, pending: 40, paid: 150, fee: 50, calculatedFee: 50,
    ticketCount: 2, band: {method: "fixed", per: "ticket", currency: "CZK", value: 25},
  };
  const html = cancellationSettlementEmail(refund, "en");
  for (const text of ["25 CZK per cancelled place", "100 CZK", "40 CZK", "Dec 29, 2026"]) assertStringIncludes(html, text);
  for (const current of [refund, {...snapshot, invoiceReview: true}, {...snapshot, payment: null}, {...snapshot, directionBlocked: true},
    {...snapshot, balance: 0}, {...snapshot, balance: null}]) {
    assertEquals(cancellationPayment(current), null);
    const block = cancellationSettlementEmail(current, "en");
    assertEquals(block.includes("Please pay"), false);
    assertEquals(block.includes("RF72TEST"), false);
  }
  const accounting = cancellationSettlementEmail({...snapshot, invoiceReview: true}, "cs");
  assertStringIncludes(accounting, "Platební údaje obdržíte společně s dokladem");
  assertEquals(accounting.includes("Zatím nic neplaťte"), false);
  assertStringIncludes(cancellationSettlementEmail({...snapshot, invoiceReplaced:true}, "cs"),
    "Původní platební výzva byla stornována. Použijte nové údaje níže.");
  assertStringIncludes(cancellationSettlementEmail({...snapshot, payment: null}, "cs"), "Zatím nic neplaťte");
});

Deno.test("cancellation explains the on-site base and identifies refund routing without exposing full accounts", () => {
  const refund = {
    ...snapshot, balance: -125, fee: 4375, paid: 4500, payment: null,
    onSiteCharges: [{currency: "EUR", amount: 170, convertedAmount: 4250}],
    refundRouting: {state: "in_progress" as const, destinationEnding: "5399", originalEndings: ["4321"]},
  };
  const rendered = cancellationSettlementEmail(refund, "cs");
  assertStringIncludes(rendered, "170 EUR → 4250 CZK");
  for (const text of ["Účet původní platby", "•••• 4321", "Způsob probíhající vratky", "Bankovní převod",
    "•••• 5399", "kontaktujte pořadatele", "overflow-wrap: anywhere", "Poplatek a platby"]) {
    assertStringIncludes(rendered, text);
  }
});

Deno.test("suggested and active refunds display the full labelled destination", () => {
  const settlement = {...snapshot, balance: -100, payment: null};
  const route = {destinationEnding: "5399", originalEndings: ["5399"],
    bankName: "Banka <test> & Co", destinationLabel: "19-2000145399/0800"};
  const suggested = cancellationSettlementEmail({...settlement, refundRouting: {...route, state: "suggested"}}, "cs");
  assertStringIncludes(suggested, "Navrhovaný účet");
  assertStringIncludes(suggested, "19-2000145399/0800");
  assertEquals(suggested.includes("•••• 5399"), false);
  assertStringIncludes(suggested, "Banka &lt;test&gt; &amp; Co");
  assertEquals(suggested.includes("probíhající"), false);
  for (const [destinationLabel, display] of [[route.destinationLabel, route.destinationLabel],
    ["SK3112000000198742637541", "SK31 1200 0000 1987 4263 7541"]]) {
    const active = cancellationSettlementEmail({...settlement, pending: 25,
      refundRouting: {...route, state: "in_progress", destinationLabel}}, "en");
    for (const text of [display, "Pending refund method", "Bank transfer", "25 CZK", "Banka &lt;test&gt; &amp; Co"]) {
      assertStringIncludes(active, text);
    }
    assertEquals(active.includes("•••• 5399"), false);
    assertEquals(active.includes("Please pay"), false);
  }
});

Deno.test("unresolved refund distinguishes the original payment from a refund instruction", () => {
  for (const [paymentMethod, text] of [["cash", "Cash"], ["bank", "Bank transfer"], ["stripe", "Online via payment gateway"]]) {
    const html = cancellationSettlementEmail({...snapshot, balance: -100, refundRouting: {
      state: "review", paymentMethod, destinationLabel: "123/0100", destinationEnding: "1234", originalEndings: [],
    }}, "en");
    assertStringIncludes(html, text);
    assertStringIncludes(html, "To be confirmed by the organizer");
    for (const forbidden of ["card", "123/0100", "1234", "RF72TEST"]) assertEquals(html.includes(forbidden), false);
  }
});

Deno.test("inconsistent refund amount suppresses routing and the planned date", () => {
  const html = cancellationSettlementEmail({...snapshot, balance: -50, pending: 100,
    refundRouting: {state: "in_progress", destinationLabel: "123/0100", destinationEnding: "0123", originalEndings: []}}, "en");
  assertStringIncludes(html, "reviewing the amount");
  for (const forbidden of ["123/0100", "0123", "Dec 29"]) assertEquals(html.includes(forbidden), false);
});
