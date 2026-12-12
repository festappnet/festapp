import { isValidCreditorReference } from "../_shared/paymentPresentation.ts";

export function fakturoidSepaReferenceLine(payment: {
  creditor_reference?: string | null;
  variable_symbol: string | number;
}): string {
  const reference = payment.creditor_reference?.trim().toUpperCase() ?? "";
  if (
    !isValidCreditorReference(reference) ||
    reference.slice(4) !== String(payment.variable_symbol)
  ) {
    throw new Error("FAKTUROID_EUR_REFERENCE_INVALID");
  }
  return `SEPA reference: ${reference}`;
}

export function buildFakturoidInvoicePayload(
  order: any,
  unitName: string,
  idempotencyKey: string,
  subjectId: number,
  note?: string,
  issuedOn = new Date().toISOString().slice(0, 10),
): Record<string, unknown> {
  const total = Number(order.payment_info.amount).toFixed(2);
  const body: Record<string, unknown> = {
    custom_id: idempotencyKey,
    document_type: "proforma",
    subject_id: subjectId,
    issued_on: issuedOn,
    taxable_fulfillment_due: issuedOn,
    currency: order.payment_info.currency_code,
    qr_payment: false,
    iban: order.payment_info.account_number,
    bank_account: order.payment_info.account_number_human_readable,
    lines: [{
      name: unitName,
      quantity: 1,
      unit_name: unitName.slice(0, 10),
      unit_price: total,
      vat_rate: 0,
    }],
  };
  const contribution = order.data?.contribution;
  if (order.data?.discount || contribution) {
    const minor = (value: unknown): bigint => {
      const match = /^(\d+)(?:\.(\d{1,2}))?$/.exec(String(value));
      if (!match) throw new Error("FAKTUROID_ORDER_SNAPSHOT_INVALID");
      return BigInt(match[1]) * 100n + BigInt((match[2] ?? "").padEnd(2, "0"));
    };
    const amount = minor(order.payment_info.amount);
    const contributionMinor = contribution ? minor(contribution.amount) : 0n;
    if (contributionMinor > amount || (contribution &&
      (contributionMinor <= 0n || contribution.currency !== order.payment_info.currency_code))) {
      throw new Error("FAKTUROID_ORDER_SNAPSHOT_INVALID");
    }
    const formatMinor = (value: bigint) =>
      (value / 100n).toString() + "." + (value % 100n).toString().padStart(2, "0");
    const line = (name: string, value: bigint) => ({
      name, quantity: 1, unit_price: formatMinor(value), vat_rate: 0,
    });
    let lines = amount > contributionMinor ? [line(unitName, amount - contributionMinor)] : [];
    if (order.data?.discount) {
      const products = order.data.tickets.flatMap((ticket: any) => ticket.products);
      if (!products.length || products.reduce((sum: bigint, p: any) => sum + minor(p.price), 0n) !== amount - contributionMinor) {
        throw new Error("FAKTUROID_ORDER_SNAPSHOT_INVALID");
      }
      lines = products.map((p: any) => line(p.title, minor(p.price)));
    }
    if (contribution) lines.push(line(contribution.title || "Příspěvek", contributionMinor));
    body.lines = lines;
  }
  if (note) body.note = note;
  if (String(order.payment_info.currency_code).toUpperCase() === "EUR") {
    const referenceLine = fakturoidSepaReferenceLine(order.payment_info);
    body.variable_symbol = String(order.payment_info.variable_symbol);
    body.note = note ? `${referenceLine}\n\n${note}` : referenceLine;
  }
  return body;
}

export function assertFakturoidVariableSymbol(
  invoice: { variable_symbol?: unknown },
  expected: unknown,
): void {
  if (String(invoice.variable_symbol ?? "") !== String(expected)) {
    throw new Error("FAKTUROID_VARIABLE_SYMBOL_MISMATCH");
  }
}
