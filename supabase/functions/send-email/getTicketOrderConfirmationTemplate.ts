import { bankCollectionAllowed, unavailableCollectionText } from "../_shared/orderEmailPresentation.ts";
import { requireHostedPayment } from "../_shared/payments/contracts.ts";
import { resolveCommunicationTone } from "../_shared/communicationTone.ts";
import { resolveEmailLanguage } from "../_shared/emailCommunication.ts";
import { withOrderIdentity } from "../_shared/orderOverview.ts";
import { generateFullOrder } from "../_shared/orderOverview.ts";
import {
  confirmationQrPayment,
  generatePlainPaymentQr,
  generateQrCode,
} from "../_shared/qrCodePayment.ts";
import { confirmationSubstitutions } from "../_shared/confirmationContent.ts";
import { supabaseAdmin } from "../_shared/supabaseUtil.ts";
import { formatCurrency, formatDatetime } from "../_shared/utilities.ts";
import { fakturoidGateway } from "../send-ticket-order/fakturoid.ts";
import { paymentRegistry } from "../_shared/payments/runtime.ts";
import { paymentConfirmationBalance } from "../_shared/payments/email.ts";
import { appendFakturoidPaymentPage } from "./fakturoidPaymentPage.ts";

import type { EmailAttachment } from "../_shared/emailDelivery.ts";
import type { FakturoidAttachment } from "../send-ticket-order/fakturoid.ts";

async function addExternalAttachment(
  service: any,
  ticketOrder: any,
  attachments: EmailAttachment[],
  currentFeatures: unknown,
) {
  const url = service?.data?.url;
  if (!url) return;
  const path = new URL(url).pathname.replace(/\/+$/, "");
  if (
    path.endsWith("/generate-order-agreement") &&
    !(Array.isArray(currentFeatures) && currentFeatures.some((feature) =>
      feature?.code === "contract" && feature.is_enabled === true
    ))
  ) return;
  const { data: requestSecret, error } = await supabaseAdmin.rpc(
    "generate_request_secret",
    { p_ttl_seconds: 300 },
  );
  if (error || !requestSecret) {
    throw error ?? new Error("Request secret unavailable");
  }
  const response = await fetch(url, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ orderId: ticketOrder.order.id, requestSecret }),
  });
  if (!response.ok) {
    throw new Error(`Attachment service failed: ${response.status}`);
  }
  const result = await response.json();
  if (!result.file) throw new Error("Attachment service returned no file");
  const bytes = Uint8Array.from(
    atob(result.file),
    (character) => character.charCodeAt(0),
  );
  attachments.push({
    filename: result.filename ??
      `contract-${ticketOrder.order.order_symbol}.pdf`,
    content: bytes,
    contentType: "application/pdf",
    encoding: "binary",
  });
}

/** Builds the confirmation effect from the immutable payload queued by the DB command. */
export async function getTicketOrderConfirmationTemplate(task: any) {
  const ticketOrder = task.data.ticket_order;
  if (!ticketOrder?.order) {
    throw new Error("Queued ticket order payload is missing");
  }
  const requestedLanguage = String(task.data.lang ?? "cs");
  const lang = resolveEmailLanguage(requestedLanguage);
  const order = await withOrderIdentity(ticketOrder.order, async (params) => {
    const { data, error } = await supabaseAdmin.rpc(
      "read_order_identity",
      params,
    );
    if (error) throw error;
    return data;
  }, { id: task.occasion, organization: task.organization });
  const occasion = order.occasion;
  const paymentInfo = order.payment_info;
  const {data: currentDetails, error: detailsError} = await supabaseAdmin.rpc('get_order_details_for_email', {p_order_id: order.id});
  if (detailsError || currentDetails?.code !== 200) throw new Error('payment_email_policy_unavailable');
  paymentInfo.collectionAction = currentDetails.data.payment_info.collectionAction;
  const attachments: EmailAttachment[] = [];
  let paymentQrPng: Uint8Array | undefined;
  if (paymentRegistry.hasHosted(paymentInfo.payment_method)) {
    const binding=requireHostedPayment(paymentRegistry.resolve(paymentInfo.payment_method));
    if (!binding.order) throw new Error("payment_email_not_configured");
    const source = await binding.order.readSource(
      order.id,
      currentDetails.data.checkout_command_id ?? task.data.command_id,
    );
    const sourcePayment=(source as {payment?:{status?:string}})?.payment;
    const payable=paymentInfo.collectionAction?.allowed === true && ["open","preparing"].includes(sourcePayment?.status ?? "");
    const secrets=payable ? await binding.openSource(source) : undefined;
    const balanceReasoning = !payable && ["open","preparing"].includes(sourcePayment?.status ?? "") ? unavailableCollectionText(lang) : paymentConfirmationBalance(source, secrets, lang,
      formatCurrency(paymentInfo.amount, paymentInfo.currency_code, 2), formatDatetime(paymentInfo.deadline, lang) ?? "",
      {providerId: binding.connector.id, providerName: binding.connector.displayName, payPath: binding.routes.payPath, allowedOrigins: binding.allowedOrigins});
    const paymentAction = balanceReasoning.match(/<p><a href="[^"]+">[^<]+<\/a><\/p>/)?.[0] ?? "";
    return {
      subs: {
        paymentAction, paymentMethodName: binding.connector.displayName,
        occasionTitle: occasion.title,
        orderSymbol: order.order_symbol,
        balanceReasoning,
        price: paymentInfo.amount,
        currencyCode: paymentInfo.currency_code,
        amount: formatCurrency(
          paymentInfo.amount,
          paymentInfo.currency_code,
          2,
        ),
        accountNumber: "",
        iban: "",
        variableSymbol: "",
        deadline: formatDatetime(paymentInfo.deadline, lang),
        fullOrder: generateFullOrder(
          order.data,
          order.data.tickets,
          occasion.features,
          lang,
          order.order_symbol,
          2,
        ),
      },
      sender: occasion.title,
      receiver: order.data.email,
      context: {
        organization: occasion.organization,
        unit: occasion.unit,
        occasion: occasion.id,
      },
      attachments,
      reply_to: order.reply_to,
    };
  }

  // Unverified external attachment/invoice hooks cannot issue a parallel payment demand.
  if (!bankCollectionAllowed(paymentInfo)) return {
    subs: confirmationSubstitutions(order, lang), sender: occasion.title, receiver: order.data.email,
    context: {organization: occasion.organization, unit: occasion.unit, occasion: occasion.id}, attachments, reply_to: order.reply_to,
  };

  const { data: externalServices, error } = await supabaseAdmin.rpc(
    "get_external_services",
    { p_order_id: order.id },
  );
  if (error) throw error;
  const invoiceRequired = currentDetails.data.requires_fakturoid_invoice;
  const fakturoid = externalServices?.find((service: any) =>
    service.type === "FAKTUROID"
  );
  const invoiceCommand = currentDetails.data.checkout_command_id;
  if (typeof invoiceRequired !== "boolean" ||
      (invoiceRequired && (!fakturoid || !invoiceCommand))) {
    throw new Error("FAKTUROID_CHECKOUT_SOURCE_UNAVAILABLE");
  }
  let includePaymentQr = true;
  let invoiceAttachment: FakturoidAttachment | undefined;
  if (invoiceRequired && fakturoid) {
    const invoice = await fakturoidGateway.getEmailAttachment({
      config: {
        client_id: fakturoid.data.client_id,
        client_secret: fakturoid.data.client_secret,
        slug: fakturoid.data.slug,
        subject_id: fakturoid.data.subject_id,
        note: fakturoid.data.note,
      },
      order,
      commandId: invoiceCommand,
    });
    invoiceAttachment = invoice.attachment;
    // Already issued PDFs with a Fakturoid QR keep their original instructions on resend.
    includePaymentQr = invoice.invoiceQrDisabled;
    if (includePaymentQr && !invoiceAttachment) {
      throw new Error("FAKTUROID_INVOICE_PDF_NOT_READY");
    }
  }
  if (includePaymentQr && ['CZK','EUR'].includes(paymentInfo.currency_code) && paymentInfo.amount > 0) {
    const qrPaymentInfo = confirmationQrPayment(paymentInfo);
    paymentQrPng = await generateQrCode(qrPaymentInfo, order, occasion.title, lang);
    if (invoiceAttachment) {
      invoiceAttachment = {
        ...invoiceAttachment,
        content: await appendFakturoidPaymentPage(
          invoiceAttachment.content,
          qrPaymentInfo,
          await generatePlainPaymentQr(qrPaymentInfo, order, occasion.title),
          lang,
        ),
      };
    }
  }
  if (invoiceAttachment) attachments.push(invoiceAttachment);
  await addExternalAttachment(
    externalServices?.find((service: any) =>
      service.type === "SUPABASE_FUNCTION"
    ),
    { ...ticketOrder, order },
    attachments,
    currentDetails.data.occasion?.features,
  );

  const tone = resolveCommunicationTone(order.form?.data?.communication_tone);
  return {
    subs: confirmationSubstitutions(order, lang, tone),
    sender: occasion.title,
    receiver: order.data.email,
    context: {
      organization: occasion.organization,
      unit: occasion.unit,
      occasion: occasion.id,
    },
    attachments,
    paymentQrPng,
    tone,
    formData: currentDetails.data.form_data,
    reply_to: order.reply_to,
  };
}
