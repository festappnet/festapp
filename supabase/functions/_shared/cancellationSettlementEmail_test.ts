import { assertStringIncludes, assertEquals } from "jsr:@std/assert@1";
import { cancellationOrderTemplateValues, cancellationSettlementEmail, type CancellationEmailSnapshot } from "./cancellationSettlementEmail.ts";
import { renderResolvedEmail } from "./emailDelivery.ts";

const snapshot: CancellationEmailSnapshot = {
  revision: 2, full: false, ticketCount: 1, balance: 4250, pending: 0, directionBlocked: false,
  currency: "CZK", dueOn: "2026-12-29", originalPrice: 8750, originalCurrency: "CZK",
  payment: {amount: 170, currency: "EUR", account: "CZ6508000000192000145399",
    creditor: "<Example>", variableSymbol: 2045, creditorReference: "RF72TEST"},
};

Deno.test("current settlement and payment currency come from one snapshot in custom templates", () => {
  const details = cancellationSettlementEmail(snapshot, "en");
  for (const html of ["<p>Cancelled {{amount}}</p>", "<p>Cancelled {{amount}}</p>{{cancellationSettlement}}"]) {
    const prepared = renderResolvedEmail({
      to: "buyer@example.invalid", templateCode: "TICKET_ORDER_STORNO",
      substitutions: {amount: "8750 CZK", cancellationSettlement: details}, cancellationNotice: details,
    }, {template: {id: 1, subject: "Cancellation", html}});
    assertStringIncludes(prepared.html, "170 EUR");
    assertStringIncludes(prepared.html, "RF72TEST");
    assertStringIncludes(prepared.html, "&lt;Example&gt;");
    assertStringIncludes(prepared.html, "8750 CZK");
    assertEquals(prepared.html.split("170 EUR").length, 2);
    assertEquals(prepared.html.includes("<Example>"), false);
  }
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
  assertStringIncludes(cancellationSettlementEmail(unpaid, "en"), "Amount due: 170 EUR");
  const even = {...snapshot, balance: 0, paid: 100, fee: 100, returned: 0, payment: null};
  assertStringIncludes(cancellationSettlementEmail(even, "en"), "There is no balance due");
});

Deno.test("a reverse-direction message contains no payment instructions", () => {
  const blocked = cancellationSettlementEmail({...snapshot, directionBlocked: true}, "en");
  assertStringIncludes(blocked, "A previous refund is still pending");
  assertEquals(blocked.includes("RF72TEST"), false);
});
