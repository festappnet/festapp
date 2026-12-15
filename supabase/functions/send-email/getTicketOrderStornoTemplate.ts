import { generateQrCode } from "../_shared/qrCodePayment.ts";
import {
  cancellationOrderTemplateValues,
  cancellationPayment,
  cancellationSettlementEmail,
  type CancellationEmailSnapshot,
} from "../_shared/cancellationSettlementEmail.ts";
import { resolveCommunicationTone } from "../_shared/communicationTone.ts";
import { resolveEmailLanguage } from "../_shared/emailCommunication.ts";
import { supabaseAdmin } from "../_shared/supabaseUtil.ts";
import { formatCurrency } from "../_shared/utilities.ts";
import { getBaseOrderData } from "./shared.ts";

export async function getTicketOrderStornoTemplate(
  reqData: any,
  authorizationHeader: string,
  preview = false,
) {
  const { orderId, requestSecret, lang: requestedLanguage } = reqData.data;
  const lang = resolveEmailLanguage(requestedLanguage);
  const settlement = reqData.data.cancellationSettlement as
    | CancellationEmailSnapshot
    | undefined;
  const { order, occasion, form_data, reply_to } = await getBaseOrderData(
    orderId,
    requestSecret,
    authorizationHeader,
  );
  const tone = resolveCommunicationTone(form_data?.communication_tone);
  const orderHistory = settlement
    ? { price: settlement.originalPrice, currency_code: settlement.originalCurrency }
    : (await supabaseAdmin.rpc("get_latest_order_history", { order_id: orderId })).data;
  if (!orderHistory) throw new Error("Valid order history not found");

  const subs = {
    ...cancellationOrderTemplateValues(occasion.title, order.order_symbol, tone, lang, settlement),
    amount: formatCurrency(orderHistory.price, orderHistory.currency_code),
    cancellationSettlement: settlement ? cancellationSettlementEmail(settlement, lang, tone, preview) : "",
  };

  let paymentQrPng: Uint8Array | undefined;
  const payment = cancellationPayment(settlement);
  if (payment && !preview) {
    try {
      paymentQrPng = await generateQrCode({
        amount: payment.amount,
        currency_code: payment.currency,
        account_number: payment.account,
        creditor_name: payment.creditor,
        variable_symbol: payment.variableSymbol,
        creditor_reference: payment.creditorReference,
        payment_method: "bank",
        collectionAction: { purpose: "collect_payment", method: "bank", allowed: true },
      }, order.data, occasion.title, lang);
    } catch {
      // The confirmed bank details are available as text even if QR generation fails.
    }
  }
  return {
    hasOverview: order.form != null, subs, sender: occasion.title, receiver: order.data.email, reply_to, paymentQrPng, tone,
    cancellationNotice: settlement
      ? subs.cancellationSettlement || subs.orderCommunication
      : undefined,
    context: { occasion: occasion.id, unit: occasion.unit, organization: occasion.organization },
  };
}
