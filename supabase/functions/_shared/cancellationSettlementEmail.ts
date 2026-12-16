import { emailGreeting, orderTemplateValues } from "./emailCommunication.ts";
import type { Tone } from "./communicationTone.ts";
import { escapeEmailHtml } from "./emailActionLink.ts";
import { formatDisplayNumber } from "./numberFormatting.ts";
import { isValidIban } from "./paymentPresentation.ts";
import { formatIBAN } from "./utilities.ts";
import { orderChangeCard, orderChangeRow, orderChangeSection } from "./changeOverview.ts";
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
  invoiceReplaced?: boolean;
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
    paymentMethod?: string | null;
    destinationLabel?: string | null;
    bankName?: string | null;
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

function refundDetails(data: CancellationEmailSnapshot, cs: boolean, due: string, money: (n: number) => string) {
  const route = data.refundRouting;
  const active = route?.state === "in_progress";
  const proposed = route?.state === "suggested";
  const ending = route?.destinationEnding?.slice(-4);
  const label = active || proposed ? route.destinationLabel?.trim() : "";
  const account = label && isValidIban(label) ? formatIBAN(label)
    : label && /^(?:\d{1,6}-)?\d{1,10}\/\d{4}$/.test(label) ? label
    : (active || proposed) && ending ? `•••• ${ending}` : "";
  const rows: string[] = [];
  function detail(title: string, value: string) {
    rows.push(orderChangeRow(escapeEmailHtml(title), escapeEmailHtml(value), { wrap: true }));
  }
  if (account) {
    detail(proposed ? (cs ? "Navrhovaný způsob vrácení" : "Proposed refund method")
      : (cs ? "Způsob probíhající vratky" : "Pending refund method"),
      cs ? "Bankovní převod" : "Bank transfer");
    detail(proposed ? (cs ? "Navrhovaný účet" : "Proposed account")
      : (cs ? "Účet pro vratku" : "Refund account"), account);
    if (route?.bankName) detail(cs ? "Banka" : "Bank", route.bankName);
  } else {
    detail(cs ? "Způsob vrácení" : "Refund method", cs ? "Pořadatel ještě ověří" : "To be confirmed by the organizer");
  }
  const original = route?.originalEndings ?? [];
  if (original.length === 1 && original[0] !== ending) {
    detail(cs ? "Účet původní platby" : "Original payment account", `•••• ${original[0].slice(-4)}`);
  } else if (!account && route?.paymentMethod) {
    const method = route.paymentMethod;
    detail(cs ? "Původní platba" : "Original payment",
      method === "cash" ? (cs ? "Hotově" : "Cash")
      : method === "bank" ? (cs ? "Bankovním převodem" : "Bank transfer")
      : (cs ? "Online přes platební bránu" : "Online via payment gateway"));
  }
  if (data.pending && data.pending > 0) detail(cs ? "Z toho zpracováváme" : "Already in progress", money(data.pending));
  if (due) detail(cs ? "Plánovaný termín vrácení" : "Planned refund date", due);
  const contact = cs ? "Pokud potřebujete upřesnit údaje k vratce, kontaktujte pořadatele."
    : "Contact the organizer if you need to clarify the refund details.";
  return orderChangeSection(cs ? "Vrácení platby" : "Refund details", rows.join("")) + styledParagraph(contact);
}

export function cancellationSettlementEmail(
  data: CancellationEmailSnapshot, language: string, tone: Tone = "formal",
  preview = false,
): string {
  return renderCancellationSettlement(data, language, tone, preview, data.band != null);
}

/** Preserve the customer's balance and next steps when the template omits the detailed block. */
export function cancellationSettlementFallback(
  data: CancellationEmailSnapshot, language: string, tone: Tone = "formal",
  preview = false,
): string {
  return renderCancellationSettlement(data, language, tone, preview, false);
}

function renderCancellationSettlement(
  data: CancellationEmailSnapshot, language: string, tone: Tone,
  preview: boolean, detailed: boolean,
): string {
  const { balance, currency, fee, paid, returned, pending } = data;
  if (balance == null || !hasFinancialNotice(data)) return "";
  const cs = language === "cs";
  const money = (value: number, code = currency) =>
    `${formatDisplayNumber(value, language, { maximumFractionDigits: 2 })} ${code.trim()}`;
  const due = /^\d{4}-\d{2}-\d{2}$/.test(data.dueOn)
    ? new Intl.DateTimeFormat(language, { dateStyle: "medium", timeZone: "UTC" })
      .format(new Date(data.dueOn)) : "";
  const sections: string[] = [];
  const rows: string[] = [];
  function row(label: string, value: string, wrap = false) {
    rows.push(orderChangeRow(escapeEmailHtml(label), escapeEmailHtml(value), { wrap }));
  }
  function section(title: string) {
    if (rows.length) sections.push(orderChangeSection(title, rows.splice(0).join("")));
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
  section(cs ? "Cena stornovaných míst" : "Cancelled places");
  if (data.fx?.rate && data.fx.units) {
    const { rate, units, mode } = data.fx;
    const normalizedRate = formatDisplayNumber(rate / units, language, { maximumFractionDigits: 12 });
    const formula = (from: string, value: number, to: string, converted: number) =>
      `${money(value, from)} ${from === "EUR" ? "×" : "÷"} ${normalizedRate} = ${money(converted, to)}`;
    row(mode === "manual" ? (cs ? "Ručně zadaný kurz" : "Manually entered exchange rate") : (cs ? "Použitý kurz" : "Exchange rate"),
      `${units} EUR = ${formatDisplayNumber(rate, language, { maximumFractionDigits: 10 })} CZK`, true);
    for (const conversion of data.fxConversions ?? []) {
      row(cs ? "Přepočet ceny" : "Price conversion", formula(conversion.fromCurrency,
        conversion.fromAmount, conversion.toCurrency, conversion.toAmount), true);
    }
    if (data.collectionAmount != null && data.collectionCurrency && data.collectionCurrency !== currency && balance > 0) {
      row(cs ? "Přepočet doplatku" : "Amount due conversion",
        formula(currency, balance, data.collectionCurrency, data.collectionAmount), true);
    }
  }
  for (const charge of data.onSiteCharges ?? []) {
    const source = money(charge.amount, charge.currency);
    row(cs ? "Doplatek na místě v základu" : "On-site amount in the fee basis",
      charge.currency === currency || charge.convertedAmount == null
        ? source : `${source} → ${money(charge.convertedAmount)}`, true);
  }
  if (data.band?.method === "percent" && data.band.value != null &&
      data.calculatedFee != null && data.calculationBasisAmount != null) {
    const basis = money(data.calculationBasisAmount);
    const rate = formatDisplayNumber(Number(data.band.value), language);
    const surcharge = data.surchargeTotal ? ` + ${money(data.surchargeTotal)}` : "";
    const basisLabel = cs ? "Základ pro výpočet poplatku" : "Cancellation fee basis";
    const discounts = data.basis === "gross" ? (cs ? "před slevami" : "before discounts")
      : data.basis === "net" ? (cs ? "po slevách" : "after discounts") : "";
    row(discounts ? `${basisLabel} (${discounts})` : basisLabel, basis, true);
    row(cs ? "Poplatek podle podmínek" : "Fee under the policy",
      `${basis} × ${rate} %${surcharge} = ${money(data.calculatedFee)}`, true);
  }
  section(cs ? "Výpočet storno poplatku" : "Cancellation fee calculation");
  if (fee != null) {
    const adjusted = data.calculatedFee != null && data.calculatedFee !== fee;
    row(adjusted ? (cs ? "Storno poplatek po úpravě" : "Adjusted cancellation fee")
      : (cs ? "Storno poplatek celkem" : "Total cancellation fee"), money(fee));
  }
  if (paid != null) row(cs ? "Zaplaceno za stornovaná místa" : "Paid for cancelled places", money(paid ? -paid : 0));
  if (returned) row(cs ? "Již vráceno" : "Already refunded", "+" + money(returned));
  if (balance < 0 && !data.directionBlocked && fee != null && paid != null) {
    const previous = returned ? ` − ${money(returned)}` : "";
    row(cs ? "Výpočet vratky" : "Refund calculation",
      `${money(paid)} − ${money(fee)}${previous} = ${money(-balance)}`, true);
  }

  section(cs ? "Poplatek a platby" : "Fee and payments");
  const rule = feeExplanation(data, cs, money);
  const label = data.directionBlocked ? (cs ? "Rozdíl před dokončením vratky" : "Balance before pending refund")
    : balance < 0 ? (cs ? "K vrácení" : "Refund due") : (cs ? "K úhradě" : "Amount due");
  const reviewRefund = (pending ?? 0) > -balance;
  const refund = balance < 0 && !data.directionBlocked && !reviewRefund
    ? verticalSpacer("20px") + refundDetails(data, cs, due, money) : "";
  const total = `${label}: ${bold(escapeEmailHtml(money(Math.abs(balance))))}`;
  const breakdown = detailed
    ? orderChangeCard(cs ? "Vyúčtování storna" : "Cancellation summary",
      (rule ? `<p>${escapeEmailHtml(rule)}</p>` : "") + sections.join("") +
      `<div style="text-align: right; padding-top: 16px; margin-top: 8px; border-top: 1px solid #e2e8f0; font-size: 18px; font-weight: bold;">${total}</div>` + refund)
    : (balance !== 0 || data.directionBlocked ? styledParagraph(total) : "") + refund;
  const summary = styledParagraph(escapeEmailHtml(cancellationScope(data, language))) + breakdown;
  const wait = tone === "formal" ? "Zatím nic neplaťte." : "Zatím nic neplať.";
  if (data.directionBlocked) {
    return summary + styledParagraph(cs ? `Předchozí vratku ještě zpracováváme. ${wait}` : "A previous refund is still pending. Please do not pay yet.");
  }
  if (balance < 0) {
    if (reviewRefund) {
      return summary + styledParagraph(cs ? "Výši probíhající vratky ještě ověřujeme." : "We are reviewing the amount of the pending refund.");
    }
    return summary;
  }
  if (balance === 0) return summary + styledParagraph(cs ? "Vše je vyrovnáno." : "There is no balance due.");
  if (data.invoiceReview) {
    return summary + styledParagraph(cs
      ? "Platební údaje obdržíte společně s dokladem od pořadatele."
      : "The organizer will send the payment details with the billing document.");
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
  const instructions = data.invoiceReplaced
    ? styledParagraph(cs
      ? "Původní platební výzva byla stornována. Použijte nové údaje níže."
      : "The original payment request was cancelled. Use the new details below.")
    : "";
  return summary + instructions + styledParagraph(request) + verticalSpacer("16px") + generatePaymentDetails({
    accountNumber: payment.account, creditor: payment.creditor,
    variableSymbol: preview
      ? (cs ? "Přidělíme při potvrzení storna" : "Assigned when cancellation is confirmed")
      : escapeEmailHtml(payment.creditorReference || String(payment.variableSymbol)),
    amount: escapeEmailHtml(money(payment.amount, payment.currency)), lang: cs ? "cs" : "en",
  });
}
