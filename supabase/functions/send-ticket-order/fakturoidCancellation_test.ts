import { assertEquals, assertRejects } from "jsr:@std/assert";
import {
  createFakturoidGateway,
  FakturoidInvoiceCreateRejected,
} from "./fakturoid.ts";

const config = {
  client_id: "test",
  client_secret: "test",
  slug: "demo",
  subject_id: 33,
};
const original = {
  config,
  checkoutCommand: "checkout",
  expectedSymbol: 2441,
  expectedCurrency: "CZK",
  expectedAmount: 125.5,
};
const payment = {
  account: "CZ6508000000192000145399",
  accountNumberHumanReadable: "19-2000145399/0800",
  variableSymbol: 2441,
  currency: "CZK",
  amount: 125.5,
  dueOn: "2099-01-05",
};
const args = { config, commandId: "revision", payment, label: "Storno" };
const invoice = {
  custom_id: "checkout",
  subject_id: 33,
  id: 8,
  variable_symbol: "2441",
  currency: "CZK",
  total: "125.50",
  remaining_amount: "125.5",
  document_type: "proforma",
  status: "open",
  paid_on: null,
  related_id: null,
  cancelled_at: null,
  payments: [],
  paid_advances: [],
  iban: payment.account,
  bank_account: payment.accountNumberHumanReadable,
  due_on: payment.dueOn,
  proforma_followup_document: "none", payment_method: "bank",
  qr_payment: false,
};
function stub(handle: (path: string, init?: RequestInit) => Response) {
  return createFakturoidGateway((input, init) => {
    const url = new URL(String(input));
    if (url.pathname === "/api/v3/oauth/token") {
      return Promise.resolve(Response.json({ access_token: "mock" }));
    }
    return Promise.resolve(handle(url.pathname + url.search, init));
  });
}
const base = "/api/v3/accounts/demo/invoices";

function read(detail: Record<string, unknown>, key = "checkout") {
  return stub((path, init) => {
    assertEquals(init?.method ?? "GET", "GET");
    if (path === base + ".json?custom_id=" + key) {
      return Response.json([{ id: 8 }]);
    }
    assertEquals(path, base + "/8.json");
    return Response.json({ ...invoice, custom_id: key, ...detail });
  });
}

Deno.test("original proof requires matching identity and complete payment evidence", async () => {
  for (
    const fields of [
      { custom_id: "foreign" },
      { id: 9 },
      { subject_id: 34 },
      { variable_symbol: "2461" },
      { currency: "EUR" },
      { payments: undefined },
      { paid_advances: undefined },
      { related_id: undefined },
      { paid_on: undefined },
      { status: "unknown" },
      { remaining_amount: "125.49" },
      { total: "125.51", remaining_amount: "125.51" },
      { cancelled_at: "2026-10-10" },
      { status: "cancelled" },
    ]
  ) {
    await assertRejects(
      () => read(fields).lookUpCancellationOriginal(original),
      Error,
      "EVIDENCE_INVALID",
    );
  }
  for (
    const fields of [
      { status: "paid" },
      { paid_on: "2026-10-10" },
      { payments: [{ amount: "0.01" }] },
      { related_id: 9 },
      { document_type: "tax_document" },
      { document_type: "invoice" },
      { paid_advances: [{ id: 19 }] },
      { tax_document_ids: [19] },
    ]
  ) {
    assertEquals(await read(fields).lookUpCancellationOriginal(original), {
      id: 8,
      state: "accounting",
    });
  }
  assertEquals(await read({}).lookUpCancellationOriginal(original), {
    id: 8,
    state: "unpaid",
  });
  assertEquals(
    await read({ status: "cancelled", cancelled_at: "2026-12-01T10:05:00Z" })
      .lookUpCancellationOriginal(original),
    { id: 8, state: "cancelled" },
  );
});

Deno.test("empty and ambiguous lookup never dispatch writes", async () => {
  const absent = stub(() => Response.json([]));
  assertEquals(await absent.lookUpCancellationOriginal(original), null);
  assertEquals(await absent.lookUpCancellationReplacement(args), null);
  const many = stub(() => Response.json([{ id: 8 }, { id: 10 }]));
  await assertRejects(
    () => many.lookUpCancellationOriginal(original),
    Error,
    "AMBIGUOUS",
  );
});

Deno.test("cancel only fires the cancel action once", async () => {
  let calls = 0;
  await stub((path, init) => {
    calls++;
    assertEquals(path, base + "/8/fire.json?event=cancel");
    assertEquals(init?.method, "POST");
    return new Response(null, { status: 204 });
  }).cancelCancellationOriginal({ config, id: 8 });
  assertEquals(calls, 1);
});

Deno.test("replacement readback verifies all collection instructions", async () => {
  for (
    const fields of [
      { total: "1", remaining_amount: "1" },
      { iban: "DE123" },
      { bank_account: "123/0100" },
      { due_on: "2099-01-06" },
      { payment_method: "card" },
      { qr_payment: true },
      { variable_symbol: "233" },
      { payments: [{ amount: 1 }] },
      { currency: "EUR" },
    ]
  ) {
    await assertRejects(
      () => read(fields, "revision").lookUpCancellationReplacement(args),
      Error,
      "EVIDENCE_INVALID",
    );
  }
  assertEquals(await read({}, "revision").lookUpCancellationReplacement(args), {
    id: 8,
  });
});

Deno.test("an unpaid replacement with Fakturoid's contact name is repaired and verified", async () => {
  const request = {
    ...args,
    buyer: { client_name: "Jana Nováková", client_city: "Praha" },
  };
  const writes: unknown[] = [];
  let clientName = "Výchozí odběratel";
  const gateway = stub((path, init) => {
    if (path === base + ".json?custom_id=revision") {
      return Response.json([{ id: 8 }]);
    }
    assertEquals(path, base + "/8.json");
    if (init?.method === "PATCH") {
      const body = JSON.parse(String(init.body));
      writes.push(body);
      clientName = body.client_name;
    }
    return Response.json({
      ...invoice,
      custom_id: "revision",
      locked_at: null,
      client_name: clientName,
      client_city: "Praha",
    });
  });
  await assertRejects(
    () => gateway.lookUpCancellationReplacement(request),
    Error,
    "EVIDENCE_INVALID",
  );
  await assertRejects(
    () =>
      gateway.lookUpCancellationReplacement(
        request,
        () => Promise.resolve(false),
      ),
    Error,
    "EVIDENCE_INVALID",
  );
  assertEquals(writes, []);
  const authorize = (id: number) => Promise.resolve(id === 8);
  assertEquals(
    await gateway.lookUpCancellationReplacement(request, authorize),
    { id: 8 },
  );
  assertEquals(
    await gateway.lookUpCancellationReplacement(request, authorize),
    { id: 8 },
  );
  assertEquals(writes, [{ client_name: "Jana Nováková" }]);
});

Deno.test("a buyer name mismatch cannot authorize a change to an unsafe document", async () => {
  const request = {
    ...args,
    buyer: { client_name: "Jana Nováková", client_city: "Praha" },
  };
  for (
    const fields of [
      { client_city: "Brno" },
      { total: "126", remaining_amount: "126" },
      { locked_at: "2026-12-16T19:00:00Z" },
      { status: "sent" },
      { status: "paid" },
    ]
  ) {
    await assertRejects(
      () =>
        read({
          locked_at: null,
          client_name: "Výchozí odběratel",
          client_city: "Praha",
          ...fields,
        }, "revision").lookUpCancellationReplacement(request, () => {
          throw new Error("An unsafe document must not request authorization");
        }),
      Error,
      "EVIDENCE_INVALID",
    );
  }
});

Deno.test("lost POST response is reconciled by revision with reserved CZK/EUR references", async () => {
  for (const currency of ["CZK", "EUR"]) {
    const request = {
      ...args,
      payment: {
        ...payment,
        currency,
        creditorReference: currency === "EUR" ? "RF572441" : null,
      },
    };
    let calls = 0;
    const note = currency === "EUR" ? "SEPA reference: RF572441" : undefined;
    const gateway = stub((path, init) => {
      calls++;
      assertEquals(path, base + ".json");
      assertEquals(init?.method, "POST");
      const data = JSON.parse(String(init?.body));
      assertEquals(data.custom_id, "revision");
      assertEquals(data.document_type, "proforma");
      assertEquals(data.lines, [{
        name: "Storno",
        quantity: 1,
        unit_price: "125.50",
        vat_rate: 0,
      }]);
      assertEquals(data.currency, currency);
      assertEquals(data.variable_symbol, "2441");
      assertEquals(data.note, note ?? "");
      assertEquals(data.iban, payment.account);
      assertEquals(data.qr_payment, false);
      assertEquals(
        Date.parse(data.issued_on) + data.due * 86400000,
        Date.parse(payment.dueOn),
      );
      throw new Error("lost response");
    });
    await assertRejects(
      () => gateway.createCancellationReplacement(request),
      Error,
      "lost response",
    );
    assertEquals(calls, 1);
    assertEquals(
      await read({ currency, note }, "revision").lookUpCancellationReplacement(
        request,
      ),
      { id: 8 },
    );
    if (currency === "EUR") {
      await assertRejects(() =>
        read({ currency }, "revision").lookUpCancellationReplacement(request)
      );
    }
  }
});

Deno.test("documented create rejection and uncertain server error stay distinct", async () => {
  for (const status of [422, 500]) {
    const gateway = stub(() => new Response(null, { status }));
    const failure = await assertRejects(
      () => gateway.createCancellationReplacement(args),
      FakturoidInvoiceCreateRejected,
    );
    assertEquals(failure.definitelyNotCreated, status === 422);
  }
});

Deno.test("the cancellation attachment comes from the exact confirmed proforma", async () => {
  const pdf = new Uint8Array([37, 80, 68, 70, 45]);
  let downloads = 0;
  let pdfReadyAt = 2;
  const gateway = stub((path, init) => {
    assertEquals(init?.method ?? "GET", "GET");
    if (path === base + ".json?custom_id=revision") return Response.json([{ id: 8 }]);
    if (path === base + "/8.json") return Response.json({ ...invoice, custom_id: "revision" });
    assertEquals(path, base + "/8/download.pdf");
    assertEquals(init?.redirect, "error");
    downloads++;
    return downloads >= pdfReadyAt
      ? new Response(pdf, { headers: { "content-type": "application/pdf" } })
      : new Response(null, { status: 204 });
  });
  for (const mismatch of [{ ...args, documentId: 9 },
    { ...args, documentId: 8, payment: { ...payment, amount: 125.51 } }]) {
    await assertRejects(() => gateway.getCancellationEmailAttachment(mismatch), Error, "EVIDENCE_INVALID");
  }
  assertEquals(downloads, 0);
  assertEquals(await gateway.getCancellationEmailAttachment({ ...args, documentId: 8 }), {
    filename: "proforma-storno-8.pdf", content: pdf, encoding: "binary", contentType: "application/pdf",
  });
  assertEquals(downloads, 2);
  pdfReadyAt = Infinity;
  await assertRejects(() => gateway.getCancellationEmailAttachment({ ...args, documentId: 8 }),
    Error, "FAKTUROID_INVOICE_PDF_NOT_READY");
  assertEquals(downloads, 4);
});

const deletionOriginal = {
  commandId: "checkout",
  documentId: 8,
  variableSymbol: 2441,
  currency: "CZK",
  amount: 125.5,
};
const deletionReplacement = {
  commandId: "revision",
  variableSymbol: 2441,
  currency: "CZK",
  amount: 125.5,
  dispatched: true,
};

Deno.test("deletion verifies both documents, records their identities, then deletes both", async () => {
  const calls: string[] = [];
  const gateway = stub((path, init) => {
    if (init?.method === "DELETE") {
      calls.push("delete " + path);
      return new Response(null, { status: 204 });
    }
    if (path === base + ".json?custom_id=revision") return Response.json([{ id: 9 }]);
    if (path === base + "/9.json") return Response.json({ ...invoice, id: 9, custom_id: "revision" });
    assertEquals(path, base + "/8.json");
    return Response.json({ ...invoice, status: "cancelled", cancelled_at: "2026-12-01" });
  });
  await gateway.deleteCancellationInvoices(config, [deletionOriginal, deletionReplacement], (key, id) => {
    calls.push(`remember ${key} ${id}`);
    return Promise.resolve();
  });
  assertEquals(calls, [
    "remember checkout 8", "remember revision 9",
    "delete " + base + "/8.json", "delete " + base + "/9.json",
  ]);
});

Deno.test("deletion leaves both documents alone when the replacement is paid or uncertain", async () => {
  for (const paid of [true, false]) {
    const gateway = stub((path, init) => {
      assertEquals(init?.method ?? "GET", "GET");
      if (path === base + ".json?custom_id=revision") {
        return Response.json(paid ? [{ id: 9 }] : []);
      }
      if (path === base + "/9.json") {
        return Response.json({ ...invoice, id: 9, custom_id: "revision", status: "paid" });
      }
      assertEquals(path, base + "/8.json");
      return Response.json(invoice);
    });
    await assertRejects(
      () => gateway.deleteCancellationInvoices(config, [deletionOriginal, deletionReplacement], () => {
        throw new Error("Unexpected provider deletion proof");
      }),
      Error,
      "EVIDENCE_INVALID",
    );
  }
});

Deno.test("deletion retry can resolve a known replacement already removed by the provider", async () => {
  const gateway = stub((path, init) => {
    assertEquals(path, base + "/9.json");
    assertEquals(init?.method ?? "GET", "GET");
    return new Response(null, { status: 404 });
  });
  await gateway.deleteCancellationInvoices(config, [{ ...deletionReplacement, documentId: 9 }], () => {
    throw new Error("Unexpected proof for missing document");
  });
});
