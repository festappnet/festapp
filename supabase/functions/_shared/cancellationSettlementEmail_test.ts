import { assertStringIncludes, assertEquals } from "jsr:@std/assert@1";
import { cancellationSettlementEmail, type CancellationEmailSnapshot } from "./cancellationSettlementEmail.ts";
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
      substitutions: {amount: "8750 CZK", cancellationSettlement: details}, cancellationSettlement: details,
    }, {template: {id: 1, subject: "Cancellation", html}});
    assertStringIncludes(prepared.html, "170 EUR");
    assertStringIncludes(prepared.html, "RF72TEST");
    assertStringIncludes(prepared.html, "&lt;Example&gt;");
    assertStringIncludes(prepared.html, "8750 CZK");
    assertEquals(prepared.html.split("170 EUR").length, 2);
    assertEquals(prepared.html.includes("<Example>"), false);
  }
});

Deno.test("unresolved and reverse-direction messages issue no payment instructions", () => {
  const unresolved = cancellationSettlementEmail({...snapshot, balance: null}, "cs");
  assertStringIncludes(unresolved, "Částku sdělíme samostatně");
  assertEquals(unresolved.includes("RF72TEST"), false);
  const blocked = cancellationSettlementEmail({...snapshot, directionBlocked: true}, "en");
  assertStringIncludes(blocked, "A previous refund is still pending");
  assertEquals(blocked.includes("RF72TEST"), false);
});
