import { Buffer } from "node:buffer";
import { presentPayment } from "../_shared/paymentPresentation.ts";
import { generateQrCode } from "../_shared/qrCodePayment.ts";

type ReadOrder = (
  name: string,
  params: Record<string, unknown>,
) => PromiseLike<{
  data: any;
  error: unknown;
}>;

export async function orderPaymentArtwork(
  input: Record<string, any>,
  readOrder: ReadOrder,
): Promise<string | null> {
  const { token, orderId, paymentOrderId, expectedPayload } = input;
  if (
    typeof token !== "string" || !/^[a-f0-9]{64}$/.test(token) ||
    !Number.isSafeInteger(orderId) || orderId <= 0 ||
    !Number.isSafeInteger(paymentOrderId) || paymentOrderId <= 0 ||
    typeof expectedPayload !== "string" || expectedPayload.length > 2048
  ) return null;

  // The SQL overview validates the capability and binds any accepted offer
  // orders to the root. The private read below only uses a projected member.
  const { data: overview, error } = await readOrder(
    "get_customer_order_overview",
    {
      p_token: token,
      p_order_id: orderId,
    },
  );
  if (error || overview?.code !== 200) return null;
  const order = overview.orders.find((candidate: any) =>
    candidate.id === paymentOrderId
  );
  const bank = order?.payment;
  if (
    !bank?.instructionsAvailable || bank.method !== "bank" ||
    !(bank.dueNow > 0) || !bank.qrPayment ||
    presentPayment(bank.qrPayment).qrPayload !== expectedPayload
  ) return null;

  const { data: details, error: detailError } = await readOrder(
    "get_order_details_for_email",
    {
      p_order_id: order.id,
    },
  );
  if (detailError || details?.code !== 200) return null;
  const {
    order: storedOrder,
    occasion,
    form_data: formData,
    payment_info: paymentInfo,
    bank_account: account,
  } = details.data;
  const png = await generateQrCode(
    {
      ...bank.qrPayment,
      creditor_name: account?.creditor_name,
      payment_method: bank.method,
      collectionAction: paymentInfo?.collectionAction,
    },
    { data: storedOrder.data, form: { data: formData } },
    overview.root.title,
    storedOrder.data?.lang || occasion?.locale,
  );
  return Buffer.from(png).toString("base64");
}
