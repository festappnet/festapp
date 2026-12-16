import {
  createUserClient,
  getEmailTemplateAndWrapper,
} from "../_shared/supabaseUtil.ts";
import { renderOrderEmail } from "../_shared/orderEmailRendering.ts";
import { getTicketOrderStornoTemplate } from "./getTicketOrderStornoTemplate.ts";

export async function previewCancellation(
  body: {
    orderId: number;
    input: unknown;
    caseId?: string;
    fingerprint: string;
  },
  authorization: string | null,
  headers: HeadersInit,
) {
  const fail = (status: number) =>
    Response.json({ error: "Preview unavailable" }, { status, headers });
  if (!authorization) return fail(401);
  if (!Number.isSafeInteger(body.orderId) || !body.input || !body.fingerprint) {
    return fail(400);
  }

  // Recalculate with the caller's permissions. No client-supplied recipient,
  // settlement, template scope or system credential enters the renderer.
  const { data: draft, error } = await createUserClient(authorization).rpc(
    "preview_cancellation_settlement",
    {
      p_order: body.orderId,
      p_input: body.input,
      p_case: body.caseId ?? null,
    },
  );
  if (error || !draft?.emailSnapshot) return fail(403);
  if (draft.fingerprint !== body.fingerprint) return fail(409);
  const recipient = draft.emailRecipient;
  if (!recipient?.includes("@")) {
    return Response.json({ skipped: true }, { headers });
  }
  const rendered = await getTicketOrderStornoTemplate(
    {
      data: {
        orderId: body.orderId,
        cancellationSettlement: draft.emailSnapshot,
      },
    },
    authorization,
    true,
  );
  // Never create, decrypt or return a customer capability for a preview.
  let wrapper: string | null = null;
  const message = await renderOrderEmail(
    { ...rendered.context, recipient, code: "TICKET_ORDER_STORNO" },
    rendered,
    rendered.formData,
    rendered.hasOverview ? "https://preview.invalid/order" : null,
    [],
    rendered.lang,
    async (code, context) => {
      const resolved = await getEmailTemplateAndWrapper(code, context);
      wrapper = resolved?.wrapper?.html ?? null;
      return resolved;
    },
  );
  return Response.json({
    from: draft.emailSender ?? message.from,
    to: message.to,
    subject: message.subject,
    html: message.html,
    wrapper,
    inlineImages: message.attachments.filter((part) => part.disposition === "INLINE")
      .map(({ contentId, content }) => ({ contentId, content })),
    pendingReference: draft.emailSnapshot.payment != null,
    pendingInvoice: draft.emailSnapshot.payment != null &&
      (draft.prepareInvoice === true || draft.invoiceWaitsForAccounting === true),
  }, { headers });
}
