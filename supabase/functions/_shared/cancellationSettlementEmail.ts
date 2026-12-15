import { emailGreeting, orderTemplateValues } from "./emailCommunication.ts";
import type { Tone } from "./communicationTone.ts";
import { escapeEmailHtml } from "./emailActionLink.ts";
import { formatDisplayNumber } from "./numberFormatting.ts";
import { orderChangeCard } from "./changeOverview.ts";
import { bold, generatePaymentDetails, styledParagraph, verticalSpacer } from "./translations/payment-details.helpers.ts";

export type CancellationEmailSnapshot = {
  revision: number;
  full: boolean;
  ticketCount: number;
  balance: number | null;
  fee?: number | null;
  paid?: number | null;
  returned?: number | null;
  pending: number | null;
  directionBlocked: boolean;
  invoiceReview?: boolean;
  currency: string;
  collectionAmount?: number;
  collectionCurrency?: string;
  dueOn: string;
  originalPrice: number;
  originalCurrency: string;
  priceSummary?: { currency: string; gross: number; net: number; discount: number }[];
  basis?: "gross" | "net";
  showBreakdown?: boolean;
  days?: number | null;
  band?: { method: "zero" | "fixed" | "percent" | "review"; value?: number | string;
    currency?: string; per?: "ticket" | "order"; from?: number; to?: number | null } | null;
  calculatedFee?: number | null;
  calculationBasisAmount?: number | null;
  surchargeTotal?: number | null;
  fx?: { rate: number; units: number; mode?: string } | null;
  fxConversions?: { fromCurrency: string; fromAmount: number; toCurrency: string; toAmount: number }[];
  onSiteCharges?: { currency: string; amount: number; convertedAmount?: number }[];
  refundRouting?: {
    state: "in_progress" | "suggested" | "review" | null;
    destinationEnding: string | null;
    originalEndings: string[];
  } | null;
  payment: null | {
    amount: number;
    currency: string;
    account: string;
    creditor: string | null;
    variableSymbol: number;
    creditorReference: string | null;
  };
};

function hasFinancialNotice(data: CancellationEmailSnapshot): boolean {
  return data.balance !== null &&
    !(data.balance === 0 && data.fee === 0 && data.paid === 0 &&
      data.returned === 0 && data.pending === 0);
}

function cancellationScope(data: CancellationEmailSnapshot, language: string): string {
  if (language === "cs") {
    return data.full ? "Celá rezervace byla stornována."
      : `Počet stornovaných míst: ${data.ticketCount}. Zbývající rezervace platí.`;
  }
  return data.full ? "The entire booking was cancelled."
    : `Places cancelled: ${data.ticketCount}. The rest of your booking is still valid.`;
}

export function cancellationOrderTemplateValues(
  title: string, symbol: string, tone: Tone, lang: string, settlement?: CancellationEmailSnapshot,
) {
  const values = orderTemplateValues("TICKET_ORDER_STORNO", title, symbol, tone, lang);
  if (!settlement || (!hasFinancialNotice(settlement) && settlement.full)) return values;
  const scope = hasFinancialNotice(settlement)
    ? ""
    : `<p>${escapeEmailHtml(cancellationScope(settlement, lang))}</p>`;
  return { ...values, orderCommunication: `<p>${emailGreeting(tone, lang)},</p>${scope}` };
}

export function cancellationPayment(data?: CancellationEmailSnapshot) {
  return data && (data.balance ?? 0) > 0 && !data.directionBlocked && !data.invoiceReview && data.payment?.account &&
      data.payment.amount > 0 ? data.payment : null;
}

function feeExplanation(data: CancellationEmailSnapshot, cs: boolean, money: (n: number, currency: string) => string) {
  const { band, days, fee, calculatedFee, basis } = data;
  if (fee == null || calculatedFee === undefined) return "";
  if (calculatedFee !== fee || band?.method === "review") {
    return cs ? "Výši storno poplatku stanovil pořadatel individuálně."
      : "The organizer set the cancellation fee individually for this booking.";
  }
  if (!band) return "";
  const timing = days == null || days < 0 || band.from == null ? "" : cs
    ? days === 0 ? "Ke stornu došlo v den akce. "
      : `Ke stornu došlo ${days} ${days === 1 ? "den" : days < 5 ? "dny" : "dní"} před akcí. `
    : days === 0 ? "The booking was cancelled on the day of the event. "
      : `The cancellation was made ${days} ${days === 1 ? "day" : "days"} before the event. `;
  let rule = "";
  if (band.method === "zero") {
    rule = cs ? "Podle storno podmínek se základní poplatek neúčtuje." : "The cancellation policy waives the base fee.";
  } else if (band.method === "percent" && basis && band.value != null) {
    const percent = formatDisplayNumber(Number(band.value), cs ? "cs" : "en");
    rule = cs
      ? `Podle storno podmínek činí poplatek ${percent} % z ceny stornovaných míst ${basis === "gross" ? "před slevami" : "po slevách"}.`
      : `The cancellation policy charges ${percent}% of the price of the cancelled places ${basis === "gross" ? "before discounts" : "after discounts"}.`;
  } else if (band.method === "fixed" && band.value != null && band.currency) {
    const value = money(Number(band.value), band.currency);
    rule = cs
      ? `Podle storno podmínek činí poplatek ${value} ${band.per === "ticket" ? "za každé stornované místo" : "za celou objednávku"}.`
      : `The cancellation policy sets a fee of ${value} ${band.per === "ticket" ? "per cancelled place" : "per order"}.`;
  }
  const extra = data.surchargeTotal ? money(data.surchargeTotal, data.currency) : "";
  return timing + rule + (extra ? cs ? ` V celkové částce jsou zahrnuty také příplatky ve výši ${extra}.` : ` Surcharges of ${extra} are added to the fee.` : "");
}

export function cancellationSettlementEmail(
  data: CancellationEmailSnapshot, language: string, tone: Tone = "formal",
  preview = false,
): string {
  const { balance, currency, fee, paid, returned, pending } = data;
  if (balance == null || !hasFinancialNotice(data)) return "";
  const cs = language === "cs";
  const money = (value: number, code = currency) =>
    `${formatDisplayNumber(value, language, { maximumFractionDigits: 2 })} ${code.trim()}`;
  const due = /^\d{4}-\d{2}-\d{2}$/.test(data.dueOn)
    ? new Intl.DateTimeFormat(language, { dateStyle: "medium", timeZone: "UTC" })
      .format(new Date(data.dueOn)) : "";
  const rows: string[] = [];
  function row(label: string, value: string) {
    rows.push(`<tr><td style="padding: 4px 8px 4px 0;">${escapeEmailHtml(label)}</td>` +
      `<td style="padding: 4px 0 4px 8px; text-align: right; white-space: nowrap;">${escapeEmailHtml(value)}</td></tr>`);
  }
  if (data.showBreakdown) {
    for (const item of data.priceSummary ?? []) {
      if (item.discount) {
        row(cs ? "Cena před slevami" : "Price before discounts", money(item.gross, item.currency));
        row(cs ? "Slevy" : "Discounts", money(-item.discount, item.currency));
      }
      row(cs ? "Cena stornovaných míst po slevách" : "Cancelled places after discounts", money(item.net, item.currency));
    }
  }
  if (data.fx?.rate && data.fx.units) {
    const { rate, units, mode } = data.fx;
    const normalizedRate = formatDisplayNumber(rate / units, language, { maximumFractionDigits: 12 });
    const formula = (from: string, value: number, to: string, converted: number) =>
      `${money(value, from)} ${from === "EUR" ? "×" : "÷"} ${normalizedRate} = ${money(converted, to)}`;
    row(mode === "manual" ? (cs ? "Ručně zadaný kurz" : "Manually entered exchange rate") : (cs ? "Použitý kurz" : "Exchange rate"),
      `${units} EUR = ${formatDisplayNumber(rate, language, { maximumFractionDigits: 10 })} CZK`);
    for (const conversion of data.fxConversions ?? []) {
      row(cs ? "Přepočet ceny" : "Price conversion", formula(conversion.fromCurrency,
        conversion.fromAmount, conversion.toCurrency, conversion.toAmount));
    }
    if (data.collectionAmount != null && data.collectionCurrency && data.collectionCurrency !== currency && balance > 0) {
      row(cs ? "Přepočet doplatku" : "Amount due conversion",
        formula(currency, balance, data.collectionCurrency, data.collectionAmount));
    }
  }
  for (const charge of data.onSiteCharges ?? []) {
    const source = money(charge.amount, charge.currency);
    row(cs ? "Doplatek na místě v základu" : "On-site amount in the fee basis",
      charge.currency === currency || charge.convertedAmount == null
        ? source : `${source} → ${money(charge.convertedAmount)}`);
  }
  if (data.band?.method === "percent" && data.calculatedFee === fee && data.calculationBasisAmount != null) {
    row(cs ? "Výpočet poplatku" : "Fee calculation",
      `${money(data.calculationBasisAmount)} × ${formatDisplayNumber(Number(data.band.value), language)} %`);
  }
  if (fee != null) row(cs ? "Storno poplatek celkem" : "Total cancellation fee", money(fee));
  if (paid != null) row(cs ? "Zaplaceno za stornovaná místa" : "Paid for cancelled places", money(paid ? -paid : 0));
  if (returned) row(cs ? "Již vráceno" : "Already refunded", "+" + money(returned));

  const rule = feeExplanation(data, cs, money);
  const label = data.directionBlocked ? (cs ? "Rozdíl před dokončením vratky" : "Balance before pending refund")
    : balance < 0 ? (cs ? "K vrácení" : "Refund due") : (cs ? "K úhradě" : "Amount due");
  const card = orderChangeCard(cs ? "Vyúčtování storna" : "Cancellation summary",
    (rule ? `<p>${escapeEmailHtml(rule)}</p>` : "") +
    `<table style="width: 100%; border-collapse: collapse;"><tbody>${rows.join("")}</tbody></table>` +
    `<div style="text-align: right; padding-top: 16px; margin-top: 8px; border-top: 1px solid #e2e8f0; font-size: 18px; font-weight: bold;">${label}: ${bold(escapeEmailHtml(money(Math.abs(balance))))}</div>`);
  const summary = styledParagraph(escapeEmailHtml(cancellationScope(data, language))) + card;
  const wait = tone === "formal" ? "Zatím nic neplaťte." : "Zatím nic neplať.";
  if (data.directionBlocked) {
    return summary + styledParagraph(cs ? `Předchozí vratku ještě zpracováváme. ${wait}` : "A previous refund is still pending. Please do not pay yet.");
  }
  if (balance < 0) {
    const refund = due ? (cs ? `Plánovaný termín vrácení je ${due}.` : `The refund is scheduled by ${due}.`) : "";
    if (pending && pending > -balance) {
      return summary + styledParagraph(cs ? "Výši probíhající vratky ještě ověřujeme." : "We are reviewing the amount of the pending refund.");
    }
    const progress = pending && pending > 0
      ? (cs ? `Z toho už zpracováváme vratku ve výši ${money(pending)}.` : `${money(pending)} of this refund is already in progress.`) : "";
    const routing = data.refundRouting;
    const ending = routing?.destinationEnding;
    const original = routing?.originalEndings ?? [];
    const source = original.length === 1 && original[0] !== ending
      ? (cs ? `Původní platba přišla z účtu končícího na ${original[0]}.`
        : `The original payment came from the account ending in ${original[0]}.`)
      : "";
    const account = ending
      ? routing?.state === "in_progress"
        ? (cs ? `Probíhající vratka směřuje na účet končící na ${ending}.`
          : `The pending refund is going to the account ending in ${ending}.`)
        : (cs ? `Vratku plánujeme na účet původní platby končící na ${ending}.`
          : `We plan to refund the original payment account ending in ${ending}.`)
      : routing ? (cs ? "Účet pro vratku ještě ověříme." : "We will check the refund account.") : "";
    const contact = routing
      ? (cs ? "Pokud potřebujete účet upřesnit, kontaktujte pořadatele."
        : "Contact the organizer if you need to clarify the refund account.")
      : "";
    return summary + styledParagraph(escapeEmailHtml(
      [refund, progress, source, account, contact].filter(Boolean).join(" "),
    ));
  }
  if (balance === 0) return summary + styledParagraph(cs ? "Vše je vyrovnáno." : "There is no balance due.");
  if (data.invoiceReview) {
    return summary + styledParagraph(cs
      ? `Pořadatel musí nejprve zkontrolovat zálohovou fakturu. ${wait}`
      : "The organizer needs to review the advance invoice first. Please do not pay yet.");
  }
  const payment = cancellationPayment(data);
  if (!payment) {
    const conversion = data.collectionAmount && data.collectionCurrency && data.collectionCurrency !== currency
      ? styledParagraph(escapeEmailHtml((cs ? "Po přepočtu na měnu platby: " : "In the payment currency: ") +
        money(data.collectionAmount, data.collectionCurrency))) : "";
    return summary + conversion + styledParagraph(cs ? `Platební údaje nejsou k dispozici. ${wait}` : "Payment details are unavailable. Please do not pay yet.");
  }
  const request = cs
    ? `Prosím, ${tone === "formal" ? "uhraďte" : "uhraď"} částku uvedenou níže${due ? " do " + bold(due) : ""}.`
    : `Please pay the amount shown below${due ? " by " + bold(due) : ""}.`;
  return summary + styledParagraph(request) + verticalSpacer("16px") + generatePaymentDetails({
    accountNumber: payment.account, creditor: payment.creditor,
    variableSymbol: preview
      ? (cs ? "Přidělíme při potvrzení storna" : "Assigned when cancellation is confirmed")
      : escapeEmailHtml(payment.creditorReference || String(payment.variableSymbol)),
    amount: escapeEmailHtml(money(payment.amount, payment.currency)), lang: cs ? "cs" : "en",
  });
}
