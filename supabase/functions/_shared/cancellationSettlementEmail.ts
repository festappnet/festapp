import { emailGreeting, orderTemplateValues } from "./emailCommunication.ts";
import type { Tone } from "./communicationTone.ts";
import { escapeEmailHtml } from "./emailActionLink.ts";
import { formatDisplayNumber } from "./numberFormatting.ts";

export type CancellationEmailSnapshot = {
  revision: number;
  full: boolean;
  ticketCount: number;
  balance: number | null;
  pending: number | null;
  directionBlocked: boolean;
  currency: string;
  collectionAmount?: number;
  collectionCurrency?: string;
  dueOn: string;
  originalPrice: number;
  originalCurrency: string;
  priceSummary?: { currency: string; gross: number; net: number; discount: number }[];
  basis?: "gross" | "net";
  showBreakdown?: boolean;
  payment: null | {
    amount: number;
    currency: string;
    account: string;
    creditor: string | null;
    variableSymbol: number;
    creditorReference: string | null;
  };
};

export function cancellationOrderTemplateValues(
  title: string, symbol: string, tone: Tone, lang: string, settlement?: CancellationEmailSnapshot,
) {
  const values = orderTemplateValues("TICKET_ORDER_STORNO", title, symbol, tone, lang);
  if (!settlement) return values;
  return { ...values, orderCommunication: `<p>${emailGreeting(tone, lang)},</p>` };
}

export function cancellationSettlementEmail(
  data: CancellationEmailSnapshot,
  language: string,
): string {
  const cs = language === "cs";
  const { balance, payment } = data;
  const amount = (value: number, currency: string) =>
    `${formatDisplayNumber(value, language, { maximumFractionDigits: 2 })} ${currency.trim()}`;
  const due = /^\d{4}-\d{2}-\d{2}$/.test(data.dueOn)
    ? new Intl.DateTimeFormat(language, { dateStyle: "medium", timeZone: "UTC" })
      .format(new Date(data.dueOn))
    : "";
  const lines = [
    cs
      ? data.full ? "Celá rezervace byla stornována." : `Počet stornovaných míst: ${data.ticketCount}. Zbývající rezervace platí.`
      : data.full ? "The entire booking was cancelled." : `Places cancelled: ${data.ticketCount}. The rest of your booking is still valid.`,
  ];
  if (balance == null) {
    lines.push(cs ? "Vypořádání posuzujeme. Částku sdělíme samostatně." : "We are reviewing the settlement. We will confirm the amount separately.");
  } else if (data.directionBlocked) {
    lines.push(cs ? "Čekáme na dokončení předchozí vratky. Platební pokyny pošleme po ověření výsledku." : "A previous refund is still pending. We will send instructions after its outcome is verified.");
  } else if (balance < 0) {
    lines.push(cs ? `Plánovaná vratka: ${amount(-balance, data.currency)}` : `Planned refund: ${amount(-balance, data.currency)}`);
    if (due) lines.push(cs ? `Termín vratky: ${due}` : `Refund due by ${due}`);
    if ((data.pending ?? 0) > 0) {
      lines.push(cs ? `Vratka v běhu: ${amount(data.pending!, data.currency)}` : `Refund in progress: ${amount(data.pending!, data.currency)}`);
    }
  } else if (balance === 0) {
    lines.push(cs ? "Vypořádání je vyrovnané." : "There is no balance due.");
  } else if (payment) {
    lines.push(cs ? `Doplatek: ${amount(payment.amount, payment.currency)}` : `Amount due: ${amount(payment.amount, payment.currency)}`);
    if (due) lines.push(cs ? `Splatnost: ${due}` : `Due by ${due}`);
    if (payment.creditor) lines.push(cs ? `Příjemce: ${payment.creditor}` : `Recipient: ${payment.creditor}`);
    lines.push(cs ? `Účet: ${payment.account}` : `Account: ${payment.account}`);
    lines.push(payment.creditorReference
      ? (cs ? `Reference platby: ${payment.creditorReference}` : `Payment reference: ${payment.creditorReference}`)
      : (cs ? `Variabilní symbol: ${payment.variableSymbol}` : `Payment reference: ${payment.variableSymbol}`));
  } else {
    lines.push(cs ? `Doplatek: ${amount(data.collectionAmount ?? balance, data.collectionCurrency ?? data.currency)}. Platební pokyny pošleme samostatně.`
      : `Amount due: ${amount(data.collectionAmount ?? balance, data.collectionCurrency ?? data.currency)}. Payment instructions will follow separately.`);
  }
  if (balance != null && data.showBreakdown && data.priceSummary?.length) {
    for (const row of data.priceSummary) {
      lines.push(cs
        ? `Cena před slevami: ${amount(row.gross, row.currency)} · Slevy: ${amount(row.discount, row.currency)} · Cena po slevách: ${amount(row.net, row.currency)}`
        : `Before discounts: ${amount(row.gross, row.currency)} · Discounts: ${amount(row.discount, row.currency)} · After discounts: ${amount(row.net, row.currency)}`);
    }
    const gross = data.basis === "gross";
    lines.push(cs
      ? (gross ? "Základ poplatku: cena před slevami" : "Základ poplatku: cena po slevách")
      : (gross ? "Fee basis: price before discounts" : "Fee basis: price after discounts"));
  }
  return `<h2>${cs ? "Vypořádání storna" : "Cancellation settlement"}</h2><p>${lines.map(escapeEmailHtml).join("<br>")}</p>`;
}
