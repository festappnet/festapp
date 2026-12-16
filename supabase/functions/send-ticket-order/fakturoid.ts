import { isValidIban } from "../_shared/paymentPresentation.ts";
import {
  assertFakturoidVariableSymbol,
  buildFakturoidInvoicePayload,
  fakturoidSepaReferenceLine,
} from "./fakturoidPayload.ts";

export interface FakturoidConfig {
  client_id: string;
  client_secret: string;
  slug: string;
  subject_id: number;
  note?: string;
}

export interface FakturoidOrder {
  data?: {
    discount?: {code: string; base: number; discount: number; net: number; currency: string};
    tickets?: Array<{products: Array<{title: string; price: number}>}>;
    name?: string;
    surname?: string;
    street?: string;
    city?: string;
    zip?: string;
    country?: string;
    phone?: string;
  };
  payment_info: {
    amount: number;
    currency_code: string;
    variable_symbol: string | number;
    creditor_reference?: string | null;
    account_number: string;
    account_number_human_readable: string;
  };
}

export type FakturoidAttachment = {
  filename: string;
  content: Uint8Array;
  contentType: "application/pdf";
  encoding: "binary";
};

export type CancellationPayment = {
  amount: number;
  currency: string;
  dueOn: string;
  account: string;
  accountNumberHumanReadable?: string;
  variableSymbol: number;
  creditorReference?: string | null;
};

export type CancellationInvoiceBuyer = Partial<Record<
  "client_name" | "client_street" | "client_city" | "client_zip" | "client_country",
  string
>>;

type CancellationReplacement = {
  config: FakturoidConfig;
  commandId: string;
  payment: CancellationPayment;
  buyer?: CancellationInvoiceBuyer;
};

function requireEvidence(condition: unknown): asserts condition {
  if (!condition) throw new Error("FAKTUROID_CANCELLATION_EVIDENCE_INVALID");
}

function checkedAmount(value: unknown): string {
  requireEvidence(typeof value === "number" || typeof value === "string");
  const match = /^(\d+)(?:\.(\d{1,2})0*)?$/.exec(String(value));
  requireEvidence(match && Number(value) > 0);
  return match[1] + "." + (match[2] ?? "").padEnd(2, "0");
}

function cancellationState(doc: Record<string, unknown>): "accounting" | "cancelled" | "unpaid" {
  if (
    ["partial_proforma", "invoice", "tax_document", "final_invoice", "correction"].includes(String(doc.document_type)) ||
    doc.status === "paid" || doc.paid_on != null || doc.related_id != null ||
    (Array.isArray(doc.payments) && doc.payments.length) ||
    (Array.isArray(doc.paid_advances) && doc.paid_advances.length) ||
    (Array.isArray(doc.tax_document_ids) && doc.tax_document_ids.length)
  ) return "accounting";

  requireEvidence(
    doc.document_type === "proforma" && doc.paid_on === null && doc.related_id === null &&
    Array.isArray(doc.payments) && Array.isArray(doc.paid_advances) &&
    (doc.tax_document_ids === undefined || Array.isArray(doc.tax_document_ids)) &&
    checkedAmount(doc.total) === checkedAmount(doc.remaining_amount)
  );
  if (doc.status === "cancelled") {
    requireEvidence(typeof doc.cancelled_at === "string" && Number.isFinite(Date.parse(doc.cancelled_at)));
    return "cancelled";
  }
  requireEvidence(doc.cancelled_at === null &&
    (doc.status === "open" || doc.status === "sent" || doc.status === "overdue"));
  return "unpaid";
}

function cancellationFields(payment: CancellationPayment) {
  const iban = payment.account.replace(/\s/g, "").toUpperCase();
  requireEvidence(isValidIban(iban) && ["CZK", "EUR"].includes(payment.currency) &&
    /^[1-9]\d{0,9}$/.test(String(payment.variableSymbol)) &&
    /^\d{4}-\d{2}-\d{2}$/.test(payment.dueOn) &&
    new Date(payment.dueOn).toISOString().slice(0, 10) === payment.dueOn);
  return {
    iban,
    bank_account: payment.accountNumberHumanReadable?.trim() || iban,
    currency: payment.currency,
    variable_symbol: String(payment.variableSymbol),
    note: payment.currency === "EUR"
      ? fakturoidSepaReferenceLine({
        variable_symbol: payment.variableSymbol,
        creditor_reference: payment.creditorReference,
      })
      : "",
  };
}

type Invoice = {
  id: number;
  variable_symbol?: unknown;
  pdf_url?: string;
  note?: string | null;
  qr_payment?: boolean;
};
type InvoiceRequest = {
  config: FakturoidConfig;
  order: FakturoidOrder;
  commandId: string;
};

// Only documented provider rejections prove that invoice creation did not run.
export class FakturoidInvoiceCreateRejected extends Error {
  readonly definitelyNotCreated: boolean;
  constructor(status: number) {
    super(`Fakturoid create failed ${status}`);
    this.definitelyNotCreated = [402, 403, 422, 429].includes(status);
  }
}

/** The checkout phase alone may create an invoice; the email phase only reads it. */
export function createFakturoidGateway(fetcher: typeof fetch = fetch) {
  // Finish API failures inside the checkout worker so it can cancel the order.
  const request: typeof fetch = (input, init) =>
    fetcher(input, { ...init, signal: AbortSignal.timeout(30_000) });

  async function access(config: FakturoidConfig) {
    const response = await request(
      "https://app.fakturoid.cz/api/v3/oauth/token",
      {
        method: "POST",
        headers: {
          Authorization: `Basic ${
            btoa(`${config.client_id}:${config.client_secret}`)
          }`,
          "Content-Type": "application/json",
          Accept: "application/json",
          "User-Agent": "Festapp (no-reply@festapp.net)",
        },
        body: JSON.stringify({ grant_type: "client_credentials" }),
      },
    );
    if (!response.ok) throw new Error(`Token failed ${response.status}`);
    const { access_token } = await response.json();
    if (!access_token) throw new Error("FAKTUROID_TOKEN_MISSING");
    return {
      token: String(access_token),
      headers: {
        Authorization: `Bearer ${access_token}`,
        "Content-Type": "application/json",
        "User-Agent": "Festapp (no-reply@festapp.net)",
      },
    };
  }

  async function findInvoice(
    config: FakturoidConfig,
    commandId: string,
    headers: Record<string, string>,
  ): Promise<Invoice | undefined> {
    const url = new URL(
      `https://app.fakturoid.cz/api/v3/accounts/${config.slug}/invoices.json`,
    );
    url.searchParams.set("custom_id", commandId);
    const response = await request(url, { headers });
    if (!response.ok) {
      throw new Error(`Fakturoid lookup failed ${response.status}`);
    }
    const invoices = await response.json();
    if (
      !Array.isArray(invoices) || invoices.length > 1 ||
      response.headers.get("Link")?.includes('rel="next"')
    ) {
      throw new Error("FAKTUROID_INVOICE_LOOKUP_AMBIGUOUS");
    }
    return invoices[0];
  }

  function variableSymbol(invoice: Invoice, order: FakturoidOrder, preparing = false): string {
    const value = String(invoice.variable_symbol ?? "");
    if (!/^\d{1,10}$/.test(value)) {
      throw new Error("FAKTUROID_VARIABLE_SYMBOL_INVALID");
    }
    if (!preparing || String(order.payment_info.currency_code).toUpperCase() !== "CZK") {
      assertFakturoidVariableSymbol(invoice, order.payment_info.variable_symbol);
    }
    return value;
  }

  async function preparePayment(
    { config, order, commandId, unitName, allowCreate = true, beforeCreate }:
      & InvoiceRequest
      & {
        unitName: string;
        allowCreate?: boolean;
        beforeCreate?: () => Promise<void>;
      },
  ): Promise<string> {
    const referenceLine =
      String(order.payment_info.currency_code).toUpperCase() === "EUR"
        ? fakturoidSepaReferenceLine(order.payment_info)
        : undefined;
    const hasReferenceLine = (document: Invoice, line: string) =>
      document.note?.split(/\r?\n/).includes(line) === true;
    const { headers } = await access(config);
    let invoice = await findInvoice(config, commandId, headers);
    if (!invoice) {
      if (!allowCreate) {
        throw new Error("FAKTUROID_OUTCOME_UNKNOWN_RECONCILE_FIRST");
      }
      if (beforeCreate) await beforeCreate();
      const response = await request(
        `https://app.fakturoid.cz/api/v3/accounts/${config.slug}/invoices.json`,
        {
          method: "POST",
          headers,
          body: JSON.stringify(buildFakturoidInvoicePayload(
            order,
            unitName,
            commandId,
            config.subject_id,
            config.note,
          )),
        },
      );
      if (!response.ok) {
        throw new FakturoidInvoiceCreateRejected(response.status);
      }
      invoice = await response.json();
    }
    if (!invoice) throw new Error("FAKTUROID_INVOICE_NOT_READY");
    const preparedSymbol = variableSymbol(invoice, order, true);
    const data = order.data ?? {};
    const clientName = `${data.name || ""} ${data.surname || ""}`.trim();
    const patchBody: Record<string, unknown> = {};
    if (clientName) {
      Object.assign(patchBody, {
        client_name: clientName,
        client_street: data.street,
        client_city: data.city,
        client_zip: data.zip,
        client_country: data.country,
        client_has_delivery_address: false,
        client_phone: data.phone,
      });
      if (referenceLine) patchBody.variable_symbol = preparedSymbol;
    }
    if (referenceLine && !hasReferenceLine(invoice, referenceLine)) {
      patchBody.note = invoice.note
        ? `${referenceLine}\n\n${invoice.note}`
        : referenceLine;
    }
    if (invoice.qr_payment !== false) patchBody.qr_payment = false;
    if (Object.keys(patchBody).length) {
      const response = await request(
        `https://app.fakturoid.cz/api/v3/accounts/${config.slug}/invoices/${invoice.id}.json`,
        { method: "PUT", headers, body: JSON.stringify(patchBody) },
      );
      if (!response.ok) {
        throw new Error(`Fakturoid patch failed ${response.status}`);
      }
      invoice = await response.json();
    }
    if (!invoice) throw new Error("FAKTUROID_INVOICE_NOT_READY");
    assertFakturoidVariableSymbol(invoice, preparedSymbol);
    if (invoice.qr_payment !== false) {
      throw new Error("FAKTUROID_INVOICE_QR_NOT_DISABLED");
    }
    if (referenceLine && !hasReferenceLine(invoice, referenceLine)) {
      throw new Error("FAKTUROID_EUR_INSTRUCTIONS_MISMATCH");
    }
    return variableSymbol(invoice, order, true);
  }

  async function getEmailAttachment(
    { config, order, commandId }: InvoiceRequest,
  ): Promise<{
    variableSymbol: string;
    invoiceQrDisabled: boolean;
    attachment?: FakturoidAttachment;
  }> {
    const { headers, token } = await access(config);
    const invoice = await findInvoice(config, commandId, headers);
    if (!invoice) throw new Error("FAKTUROID_INVOICE_NOT_READY");

    const result = {
      variableSymbol: variableSymbol(invoice, order),
      invoiceQrDisabled: invoice.qr_payment === false,
      attachment: undefined as FakturoidAttachment | undefined,
    };
    if (invoice.pdf_url) {
      await new Promise((resolve) => setTimeout(resolve, 1000));
      let response = await request(invoice.pdf_url, {
        headers: { Authorization: `Bearer ${token}` },
      });
      if (response.status === 204) {
        await new Promise((resolve) => setTimeout(resolve, 1000));
        response = await request(invoice.pdf_url, {
          headers: { Authorization: `Bearer ${token}` },
        });
      }
      if (response.ok) {
        result.attachment = {
          filename: `proforma-${invoice.id}.pdf`,
          content: new Uint8Array(await response.arrayBuffer()),
          contentType: "application/pdf",
          encoding: "binary",
        };
      } else {
        console.error("Could not fetch PDF, status:", response.status);
      }
    }
    return result;
  }

  async function removeInvoice(config: FakturoidConfig, id: number, headers: Record<string, string>) {
    const response = await request(
      `https://app.fakturoid.cz/api/v3/accounts/${config.slug}/invoices/${id}.json`,
      { method: "DELETE", headers, redirect: "error" },
    );
    if (response.status !== 204 && response.status !== 404) {
      throw new Error(`Fakturoid delete failed ${response.status}`);
    }
  }

  async function deleteInvoice(
    { config, commandId, variableSymbol: expected }: {
      config: FakturoidConfig;
      commandId?: string | null;
      variableSymbol: string | number;
    },
  ): Promise<void> {
    const { headers } = await access(config);
    let invoice: Invoice | undefined;
    if (commandId) {
      invoice = await findInvoice(config, commandId, headers);
    } else {
      // Historical invoices predate checkout UUIDs. Never guess among matches.
      if (!/^\d{1,10}$/.test(String(expected))) {
        throw new Error("FAKTUROID_VARIABLE_SYMBOL_INVALID");
      }
      const url = new URL(
        `https://app.fakturoid.cz/api/v3/accounts/${config.slug}/invoices/search.json`,
      );
      url.searchParams.set("query", String(expected));
      const response = await request(url, { headers });
      if (!response.ok) {
        throw new Error(`Fakturoid lookup failed ${response.status}`);
      }
      const invoices = await response.json();
      if (
        !Array.isArray(invoices) || invoices.length > 1 ||
        response.headers.get("Link")?.includes('rel="next"')
      ) {
        throw new Error("FAKTUROID_INVOICE_LOOKUP_AMBIGUOUS");
      }
      if (invoices[0]) {
        const id = invoices[0].id;
        if (!Number.isSafeInteger(id) || id <= 0) {
          throw new Error("FAKTUROID_INVOICE_ID_INVALID");
        }
        const detail = await request(
          `https://app.fakturoid.cz/api/v3/accounts/${config.slug}/invoices/${id}.json`,
          { headers },
        );
        // It may have been removed independently after the search returned it.
        if (detail.status === 404) return;
        if (!detail.ok) {
          throw new Error(`Fakturoid lookup failed ${detail.status}`);
        }
        invoice = await detail.json();
      }
    }
    // Also completes retries after the invoice was removed but SQL failed.
    if (!invoice) return;
    assertFakturoidVariableSymbol(invoice, expected);
    if (!Number.isSafeInteger(invoice.id) || invoice.id <= 0) {
      throw new Error("FAKTUROID_INVOICE_ID_INVALID");
    }
    await removeInvoice(config, invoice.id, headers);
  }

  // The list proves uniqueness. Only the authenticated detail of the same
  // account and checkout can prove whether a proforma may be cancelled.
  async function cancellationDocument(
    config: FakturoidConfig,
    commandId: string,
    symbol: string | number,
    currency: string,
    authenticatedHeaders?: Record<string, string>,
    knownId?: number | null,
  ) {
    requireEvidence(commandId?.trim() && /^\d{1,10}$/.test(String(symbol)) &&
      ["CZK", "EUR"].includes(currency));
    const headers = authenticatedHeaders ?? (await access(config)).headers;
    let id = knownId;
    if (id == null) {
      const match = await findInvoice(config, commandId, headers);
      if (match === undefined) return null;
      id = match.id;
    }
    requireEvidence(Number.isSafeInteger(id) && id > 0);
    const response = await request(
      `https://app.fakturoid.cz/api/v3/accounts/${config.slug}/invoices/${id}.json`,
      { headers },
    );
    if (knownId != null && response.status === 404) return null;
    if (!response.ok) throw new Error(`Fakturoid detail failed ${response.status}`);
    const doc: Record<string, unknown> = await response.json();
    requireEvidence(doc?.id === id && doc.custom_id === commandId &&
      doc.subject_id === config.subject_id && doc.variable_symbol === String(symbol) &&
      doc.currency === currency);
    return { id, doc, state: cancellationState(doc) };
  }

  async function deleteCancellationInvoices(
    config: FakturoidConfig,
    documents: {
      commandId: string;
      variableSymbol: string | number;
      currency: string;
      amount: string | number;
      documentId?: number | null;
      dispatched?: boolean;
    }[],
    remember: (commandId: string, documentId: number) => Promise<void>,
  ) {
    const { headers } = await access(config);
    const verified = new Map<number, string>();
    for (const document of documents) {
      const found = await cancellationDocument(
        config, document.commandId, document.variableSymbol, document.currency, headers, document.documentId,
      );
      if (!found) {
        // An uncertain create is not proof of absence. A known document can be
        // absent on replay after a successful external deletion.
        requireEvidence(!document.dispatched || document.documentId);
        continue;
      }
      requireEvidence(found.state !== "accounting" &&
        (document.documentId == null || document.documentId === found.id) &&
        checkedAmount(found.doc.total) === checkedAmount(document.amount));
      verified.set(found.id, document.commandId);
    }
    for (const [id, commandId] of verified) await remember(commandId, id);
    for (const id of verified.keys()) await removeInvoice(config, id, headers);
  }

  async function lookUpCancellationOriginal(args: {
    config: FakturoidConfig;
    checkoutCommand: string;
    expectedSymbol: string | number;
    expectedCurrency: string;
    expectedAmount: number;
  }) {
    const found = await cancellationDocument(
      args.config, args.checkoutCommand, args.expectedSymbol, args.expectedCurrency,
    );
    if (!found) return null;
    requireEvidence(checkedAmount(found.doc.total) === checkedAmount(args.expectedAmount));
    return { id: found.id, state: found.state };
  }

  async function cancelCancellationOriginal({ config, id }: { config: FakturoidConfig; id: number }) {
    requireEvidence(Number.isSafeInteger(id) && id > 0);
    const { headers } = await access(config);
    const response = await request(
      `https://app.fakturoid.cz/api/v3/accounts/${config.slug}/invoices/${id}/fire.json?event=cancel`,
      { method: "POST", headers, redirect: "error" },
    );
    if (response.status !== 204) throw new Error(`Fakturoid cancel failed ${response.status}`);
  }

  async function lookUpCancellationReplacement(
    { config, commandId, payment, buyer }: CancellationReplacement,
    authorizeBuyerNameRepair?: (documentId: number) => Promise<boolean>,
  ) {
    const fields = cancellationFields(payment);
    const headers = (await access(config)).headers;
    const read = () =>
      cancellationDocument(config, commandId, payment.variableSymbol, payment.currency, headers);
    const found = await read();
    if (!found) return null;
    const verify = ({ doc, state }: NonNullable<Awaited<ReturnType<typeof read>>>) => {
      requireEvidence(state === "unpaid" && doc.qr_payment === false && doc.payment_method === "bank" &&
        doc.proforma_followup_document === "none" &&
        Object.entries(buyer ?? {}).every(([field, value]) => field === "client_name" || doc[field] === value) &&
        doc.due_on === payment.dueOn && checkedAmount(doc.total) === checkedAmount(payment.amount) &&
        typeof doc.iban === "string" && doc.iban.replace(/\s/g, "").toUpperCase() === fields.iban &&
        typeof doc.bank_account === "string" &&
        doc.bank_account.replace(/\s/g, "") === fields.bank_account.replace(/\s/g, "") &&
        (doc.note ?? "") === (fields.note ?? ""));
    };

    verify(found);
    const name = buyer?.client_name;
    if (name !== undefined && found.doc.client_name !== name) {
      requireEvidence(name.trim() && found.doc.locked_at === null && found.doc.status !== "sent" &&
        authorizeBuyerNameRepair && await authorizeBuyerNameRepair(found.id));
      const response = await request(
        `https://app.fakturoid.cz/api/v3/accounts/${config.slug}/invoices/${found.id}.json`,
        { method: "PATCH", headers, body: JSON.stringify({ client_name: name }), redirect: "error" },
      );
      if (!response.ok) throw new Error(`Fakturoid buyer name update failed ${response.status}`);
      const updated = await read();
      requireEvidence(updated?.id === found.id && updated.doc.client_name === name);
      verify(updated);
    }
    return { id: found.id };
  }

  async function getCancellationEmailAttachment(
    { config, commandId, payment, documentId }: CancellationReplacement & { documentId: number },
  ): Promise<FakturoidAttachment> {
    requireEvidence(Number.isSafeInteger(documentId) && documentId > 0);
    const { headers } = await access(config);
    const found = await cancellationDocument(config, commandId, payment.variableSymbol, payment.currency, headers);
    const doc = found?.doc;
    requireEvidence(found?.id === documentId && found.state === "unpaid" && doc?.qr_payment === false &&
      doc.due_on === payment.dueOn && checkedAmount(doc.total) === checkedAmount(payment.amount) &&
      typeof doc.iban === "string" && doc.iban.replace(/\s/g, "").toUpperCase() ===
        payment.account.replace(/\s/g, "").toUpperCase());
    const pdfUrl = `https://app.fakturoid.cz/api/v3/accounts/${config.slug}/invoices/${documentId}/download.pdf`;
    const download = () => request(pdfUrl, { headers, redirect: "error" });
    let response = await download();
    if (response.status === 204) {
      await new Promise((resolve) => setTimeout(resolve, 1250));
      response = await download();
    }
    // The email queue handles a longer wait without issuing another document.
    if (response.status !== 200 || !response.headers.get("content-type")?.startsWith("application/pdf")) {
      throw new Error("FAKTUROID_INVOICE_PDF_NOT_READY");
    }
    return {
      filename: `proforma-storno-${documentId}.pdf`,
      content: new Uint8Array(await response.arrayBuffer()),
      contentType: "application/pdf",
      encoding: "binary",
    };
  }

  // Caller durably marks dispatch first and always reconciles by custom_id,
  // even when the response is lost. Never retry a write inside the gateway.
  async function createCancellationReplacement(
    { config, commandId, payment, buyer, label }: CancellationReplacement & { label: string },
  ) {
    const fields = cancellationFields(payment);
    const issued = new Date().toISOString().slice(0, 10);
    const due = (Date.parse(payment.dueOn) - Date.parse(issued)) / 86_400_000;
    requireEvidence(commandId?.trim() && label?.trim() && due >= 0);
    const payload = {
      ...fields,
      ...buyer,
      custom_id: commandId,
      document_type: "proforma",
      proforma_followup_document: "none",
      subject_id: config.subject_id,
      issued_on: issued,
      due,
      payment_method: "bank",
      footer_note: "",
      qr_payment: false,
      paypal: false,
      gopay: false,
      lines: [{ name: label, quantity: 1, unit_price: checkedAmount(payment.amount), vat_rate: 0 }],
    };
    const { headers } = await access(config);
    const response = await request(
      `https://app.fakturoid.cz/api/v3/accounts/${config.slug}/invoices.json`,
      { method: "POST", headers, body: JSON.stringify(payload), redirect: "error" },
    );
    if (!response.ok) throw new FakturoidInvoiceCreateRejected(response.status);
  }

  return {
    preparePayment, getEmailAttachment, deleteInvoice, deleteCancellationInvoices,
    lookUpCancellationOriginal, cancelCancellationOriginal,
    lookUpCancellationReplacement, createCancellationReplacement, getCancellationEmailAttachment,
  };
}

export const fakturoidGateway = createFakturoidGateway();
