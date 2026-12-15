import { type EmailAttachment, renderEmail } from "./emailDelivery.ts";
import {
  type OverviewAction,
  overviewEmailSubstitutions,
  overviewRequiredLinks,
} from "./emailActionLink.ts";
import { showPaymentQrInEmail } from "./qrCodePayment.ts";
import type { Tone } from "./communicationTone.ts";

// The worker and read-only previews resolve the same active template and wrapper.
// Capability issuance, sender leases and queue actions remain with the worker.
export function renderOrderEmail(
  row: {
    recipient: string;
    code: string;
    organization: number;
    occasion: number;
    unit: number;
  },
  rendered: {
    sender?: string;
    reply_to?: string;
    subs: Record<string, unknown>;
    attachments?: EmailAttachment[];
    cancellationNotice?: string;
    paymentQrPng?: Uint8Array;
    tone?: Tone;
  },
  formData: Parameters<typeof showPaymentQrInEmail>[0],
  overviewUrl: string | null,
  overviewActions: OverviewAction[],
  lang?: string,
  resolver?: Parameters<typeof renderEmail>[1],
) {
  return renderEmail({
    to: row.recipient,
    templateCode: row.code,
    requiredLinks: overviewRequiredLinks(overviewUrl, lang, overviewActions),
    context: {
      organization: row.organization,
      occasion: row.occasion,
      unit: row.unit,
    },
    substitutions: {
      ...rendered.subs,
      ...overviewEmailSubstitutions(overviewUrl, lang, overviewActions),
    },
    attachments: rendered.attachments ?? [],
    cancellationNotice: rendered.cancellationNotice,
    paymentQr: rendered.paymentQrPng
      ? {
        png: rendered.paymentQrPng,
        lang: lang,
        tone: rendered.tone,
        inline: showPaymentQrInEmail(formData),
      }
      : undefined,
    replyTo: rendered.reply_to,
    from: `${rendered.sender || "Festapp"} | Festapp <${
      Deno.env.get("DEFAULT_EMAIL")
    }>`,
  }, resolver);
}
