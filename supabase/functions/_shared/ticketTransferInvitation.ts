import { escapeEmailHtml } from "./emailActionLink.ts";
import { sealEmail } from "./emailPayload.ts";
import { sha256Text } from "./waitlistEmail.ts";

type TransferLinkContext = { webLink: string; formLink: string };
export function ticketTransferFormUrl(context: TransferLinkContext): URL {
  const base = new URL(context.webLink);
  const local = base.protocol === "http:" &&
    ["localhost", "127.0.0.1", "[::1]"].includes(base.hostname);
  if ((!local && base.protocol !== "https:") || base.username || base.password ||
      base.hash || base.search || !context.formLink || context.formLink.length > 200) {
    throw new Error("INVALID_TRANSFER_LINK");
  }
  return new URL(
    "form/" + encodeURIComponent(context.formLink),
    base.href.replace(/\/$/, "") + "/",
  );
}

export async function prepareTicketTransferInvitation(
  context: TransferLinkContext & { locale: string; eventTitle: string },
  payload: Record<string, unknown>,
) {
  const recipient = String(payload.buyerEmail ?? "").trim().toLowerCase();
  if (!recipient || recipient.length > 254 || !recipient.includes("@")) {
    throw new Error("INVALID_TRANSFER_RECIPIENT");
  }
  const token = Array.from(
    crypto.getRandomValues(new Uint8Array(32)),
    (byte) => byte.toString(16).padStart(2, "0"),
  ).join("");
  const url = ticketTransferFormUrl(context);
  url.hash = new URLSearchParams({ "ticket-transfer": token }).toString();
  const english = context.locale === "en";
  const opening = english
    ? "You've received a ticket offer for"
    : "Máte nabídku vstupenky na akci";
  const button = english ? "View ticket offer" : "Zobrazit nabídku vstupenky";
  const from = Deno.env.get("DEFAULT_EMAIL") ?? "";
  const mail = {
    from,
    to: recipient,
    replyTo: from,
    subject: english ? "Your ticket offer" : "Nabídka vstupenky",
    html: `<p>${opening} ${escapeEmailHtml(context.eventTitle)}.</p><p><a href="${
      escapeEmailHtml(url.href)
    }" rel="noreferrer noopener" referrerpolicy="no-referrer">${button}</a></p>`,
    attachments: [],
  };
  return {
    recipient,
    tokenHash: await sha256Text(token),
    contentHash: await sha256Text(JSON.stringify(mail)),
    email: await sealEmail(mail),
  };
}
