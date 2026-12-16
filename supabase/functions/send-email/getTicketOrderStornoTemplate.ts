import { generateQrCode, previewPaymentQr } from "../_shared/qrCodePayment.ts";
import {
  cancellationOrderTemplateValues,
  cancellationPayment,
  cancellationSettlementEmail,
  cancellationSettlementFallback,
  type CancellationEmailSnapshot,
} from "../_shared/cancellationSettlementEmail.ts";
import { resolveCommunicationTone } from "../_shared/communicationTone.ts";
import { resolveEmailLanguage } from "../_shared/emailCommunication.ts";
import { supabaseAdmin } from "../_shared/supabaseUtil.ts";
import { formatCurrency } from "../_shared/utilities.ts";
import { getBaseOrderData } from "./shared.ts";
import { fakturoidGateway, type FakturoidAttachment } from "../send-ticket-order/fakturoid.ts";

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
  const attachments: FakturoidAttachment[] = [];
  const invoice = reqData.data.cancellationInvoice;
  if (!preview && invoice) {
    if (!payment || !settlement || typeof invoice.commandId !== "string") {
      throw new Error("CANCELLATION_INVOICE_PAYMENT_MISSING");
    }
    const { data: services, error } = await supabaseAdmin.rpc("get_external_services", { p_order_id: orderId });
    const service = services?.find((item: { id: number; type: string }) =>
      item.id === invoice.serviceId && item.type === "FAKTUROID");
    if (error || !service) throw new Error("CANCELLATION_INVOICE_CONFIG_UNAVAILABLE");
    attachments.push(await fakturoidGateway.getCancellationEmailAttachment({
      config: { ...service.data, subject_id: Number(service.data.subject_id) },
      documentId: invoice.id,
      commandId: invoice.commandId,
      payment: { ...payment, dueOn: settlement.dueOn },
    }));
  }
  if (payment) {
    try {
      const paymentInfo = {
        amount: payment.amount,
        currency_code: payment.currency,
        account_number: payment.account,
        creditor_name: payment.creditor,
        variable_symbol: payment.variableSymbol,
        creditor_reference: payment.creditorReference,
        payment_method: "bank",
        collectionAction: { purpose: "collect_payment", method: "bank", allowed: true },
      };
      paymentQrPng = preview
        ? (await previewPaymentQr(paymentInfo, lang, occasion.title, tone))?.png
        : await generateQrCode(paymentInfo, order.data, occasion.title, lang);
    } catch (error) {
      // Preserve the text details for delivery. Preview should report a
      // rendering error rather than silently hide a QR that the email uses.
      if (preview) throw error;
    }
  }
  return {
    hasOverview: order.form != null, subs, sender: occasion.title, receiver: order.data.email, reply_to, paymentQrPng, attachments, tone, formData: form_data, lang,
    cancellationNotice: settlement
      ? cancellationSettlementFallback(settlement, lang, tone, preview) || subs.orderCommunication
      : undefined,
    context: { occasion: occasion.id, unit: occasion.unit, organization: occasion.organization },
  };
}
