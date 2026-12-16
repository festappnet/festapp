import { strict as assert } from "node:assert";
import { AuthError } from "../_shared/authError.ts";
import { PaymentRegistry } from "../_shared/payments/registry.ts";
import { routeReconciliation } from "./routeReconciliation.ts";
import { assertEquals } from "jsr:@std/assert@1";
import { reconcileCancellationInvoice } from "./cancellationInvoicePreparation.ts";

function fixture(mode = "replace_unpaid", amount = 100) {
  const calls: string[] = [];
  const job = {
    order: 11,
    serviceId: 7,
    mode,
    checkoutCommand: "original-order",
    commandId: "settlement-revision",
    originalId: null as number | null,
    cancelDispatched: false,
    createDispatched: false,
    payment: amount
      ? {
        amount,
        currency: "CZK",
        dueOn: "2026-12-30",
        account: "CZ6508000000192000145399",
        variableSymbol: 457,
      }
      : null,
  };
  let originalState: "unpaid" | "cancelled" | "accounting" = "unpaid";
  let replacement = false;
  let unknownCreate = false;
  let latePayment = false;
  const gateway: Parameters<typeof reconcileCancellationInvoice>[1] = {
    lookUpCancellationOriginal() {
      calls.push("read original");
      return Promise.resolve({ id: 12, state: originalState });
    },
    cancelCancellationOriginal() {
      calls.push("cancel API");
      originalState = "cancelled";
      return Promise.resolve();
    },
    lookUpCancellationReplacement() {
      calls.push("read replacement");
      return Promise.resolve(replacement ? { id: 91 } : null);
    },
    createCancellationReplacement() {
      calls.push("create API");
      replacement = true;
      return unknownCreate
        ? Promise.reject(new Error("network lost"))
        : Promise.resolve();
    },
  };
  const rpc: Parameters<typeof reconcileCancellationInvoice>[0] = (
    name,
    args,
  ) => {
    if (name === "claim_cancellation_invoice_preparation") {
      return Promise.resolve(job);
    }
    if (name === "get_external_services") {
      return Promise.resolve([{
        id: 7,
        type: "FAKTUROID",
        data: { slug: "fixture" },
      }]);
    }
    const action = String(args.p_action);
    calls.push(action);
    if (latePayment || action === "accounting_document") {
      return Promise.resolve(false);
    }
    if (action === "cancel") {
      job.cancelDispatched = true;
      job.originalId = 12;
    } else if (action === "create") {
      job.createDispatched = true;
    }
    return Promise.resolve(true);
  };
  return {
    run: () => reconcileCancellationInvoice(rpc, gateway),
    calls,
    late: () => latePayment = true,
    loseCreateResponse: () => unknownCreate = true,
    linked: () => originalState = "accounting",
  };
}

Deno.test("verified original is retired before publishing the replacement", async () => {
  const f = fixture();
  assertEquals(await f.run(), { state: "progress" });
  assertEquals(f.calls, [
    "read original",
    "cancel",
    "cancel API",
    "read original",
    "read replacement",
    "create",
    "create API",
    "read replacement",
    "read original",
    "ready",
  ]);
});

Deno.test("a lost create response is recovered once by reading the same document", async () => {
  const f = fixture();
  f.loseCreateResponse();
  await f.run();
  assertEquals(f.calls.at(-1), "retry");
  assertEquals(await f.run(), { state: "progress" });
  assertEquals(f.calls.filter((call) => call === "create API").length, 1);
  assertEquals(f.calls.filter((call) => call === "cancel API").length, 1);
  assertEquals(f.calls.at(-1), "ready");
});

Deno.test("a late payment or accounting document prevents provider writes", async () => {
  const late = fixture();
  late.late();
  assertEquals(await late.run(), { state: "attention" });
  assertEquals(late.calls, ["read original", "cancel"]);
  const linked = fixture();
  linked.linked();
  assertEquals(await linked.run(), { state: "attention" });
  assertEquals(linked.calls, ["read original", "accounting_document"]);
});

Deno.test("zero balance retires the proforma; accounting approval creates only the replacement", async () => {
  const zero = fixture("replace_unpaid", 0);
  assertEquals(await zero.run(), { state: "progress" });
  assertEquals(zero.calls, [
    "read original",
    "cancel",
    "cancel API",
    "read original",
    "ready",
  ]);
  const paid = fixture("collect_after_accounting");
  assertEquals(await paid.run(), { state: "progress" });
  assertEquals(paid.calls, [
    "read replacement",
    "create",
    "create API",
    "read replacement",
    "ready",
  ]);
});

Deno.test("scoped invoice wake authenticates first and never runs providers or refunds", async () => {
  const calls: string[] = [];
  const registry = new PaymentRegistry([["other", () => {
    calls.push("provider");
    throw new Error("unexpected");
  }]]);
  const run = (scope: unknown, authorized: boolean, state: string) =>
    routeReconciliation(
      new Request("https://test/reconcile", {
        method: "POST",
        body: JSON.stringify({ scope, requestSecret: "proof" }),
      }),
      registry,
      async (input) => {
        calls.push("auth");
        assert.equal(input.requestSecret, "proof");
        if (!authorized) throw new AuthError("Denied", 403);
      },
      async () => {
        calls.push("refund");
        throw new Error("unexpected");
      },
      async () => {
        calls.push("invoice");
        if (state === "failure") throw new Error("private provider failure");
        return { state };
      },
    );
  for (
    const [scope, authorized, state, status] of [
      ["cancellation_invoices", false, "idle", 403],
      ["typo", true, "idle", 400],
      [null, true, "idle", 400],
      ["cancellation_invoices", true, "idle", 200],
      ["cancellation_invoices", true, "failure", 503],
    ] as const
  ) {
    calls.length = 0;
    const response = await run(scope, authorized, state);
    assert.equal(response.status, status);
    const executed = authorized && scope === "cancellation_invoices";
    assert.deepEqual(calls, executed ? ["auth", "invoice"] : ["auth"]);
    if (executed) {
      assert.deepEqual(await response.json(), {
        results: [{
          provider: "cancellation_invoices",
          results: [{ state: status === 503 ? "uncertain" : state }],
        }],
      });
    }
  }
});

Deno.test("unscoped machine recovery remains generic and oversized bodies never start work", async () => {
  const calls: string[] = [];
  const registry = new PaymentRegistry([]);
  const run = (body: string) =>
    routeReconciliation(
      new Request("https://test/reconcile", { method: "POST", body }),
      registry,
      async (input) => {
        assert.equal(input.requestSecret, "proof");
        calls.push("auth");
      },
      undefined,
      async () => {
        calls.push("invoice");
        return { state: "idle" };
      },
    );
  assert.equal((await run(" ".repeat(1025))).status, 503);
  assert.deepEqual(calls, []);
  const response = await run('{"requestSecret":"proof"}');
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { results: [] });
  assert.deepEqual(calls, ["auth"]);
});
