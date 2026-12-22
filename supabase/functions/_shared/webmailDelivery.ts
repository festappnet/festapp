import type { PreparedEmail } from "./emailDelivery.ts";
import { encodeAttachment } from "./emailAttachmentEncoding.ts";
import { prepareWebmailMime, type WebmailContext, webmailMimeBytes, webmailMimeUuid } from "./webmailMime.ts";

type Digest = {
  origin: string;
  ageHours: number;
  intervalHours: number;
  boxes: Array<{ id: string; address: string; count: number }>;
};

export function renderWebmailDigest(
  data: Digest, organization: number, to: string,
  sender: Omit<NonNullable<PreparedEmail["organizerOrderSender"]>, "platformFrom">,
  escapeEmailHtml: (value: string) => string,
): PreparedEmail {
  if (!/^https:\/\/[a-z0-9.-]+$/.test(data.origin) || !Number.isSafeInteger(organization) ||
      !data.boxes?.length || data.boxes.length > 250 ||
      ![data.ageHours, data.intervalHours].every((n) => Number.isInteger(n) && n >= 24 && n <= 168)) {
    throw new Error("invalid_webmail_digest");
  }
  const link = (mailbox: string) => {
    const url = new URL(data.origin);
    url.searchParams.set("organization", String(organization));
    url.searchParams.set("mailbox", mailbox);
    return escapeEmailHtml(url.href);
  };
  const rows = data.boxes.slice(0, 12).map(({ id, address, count }) => {
    if (!/^[a-f0-9-]{36}$/.test(id) || !Number.isSafeInteger(count) || count < 1 || count > 250) {
      throw new Error("invalid_webmail_digest_row");
    }
    return `<li><a href="${link(id)}">${escapeEmailHtml(address)}</a> (${count})</li>`;
  });
  const more = data.boxes.length > rows.length ? `<p>Další schránky: ${data.boxes.length - rows.length}</p>` : "";
  return {
    from: sender.address, to, replyTo: sender.address, attachments: [],
    organizerOrderSender: { ...sender, platformFrom: sender.address },
    subject: "Nepřečtené zprávy v Poště",
    html: `<p>Tyto schránky obsahují zprávy nepřečtené alespoň ${data.ageHours} hodin.</p>` +
      `<ul>${rows.join("")}</ul>${more}` +
      "<p>Souhrn pro všechny své schránky v této organizaci můžete vypnout v nastavení kterékoli schránky v Poště.</p>",
  };
}

export async function renderWebmail(
  context: WebmailContext,
  recipient: string,
  request: typeof fetch = fetch,
): Promise<PreparedEmail> {
  return await prepareWebmailMime(context, recipient, async (mailboxId, id) => {
    const origin = new URL(Deno.env.get("WEBMAIL_STORAGE_URL") ?? "");
    const token = Deno.env.get("WEBMAIL_STORAGE_TOKEN");
    if (origin.protocol !== "https:" || !token || !webmailMimeUuid.test(id)) {
      throw new Error("invalid_webmail_storage");
    }
    const result = await request(
      new URL("/internal/files/" + mailboxId + "/" + id, origin),
      {
        headers: { Authorization: "Bearer " + token },
        redirect: "error",
        signal: AbortSignal.timeout(15000),
      },
    );
    if (!result.ok) throw new Error("webmail_attachment_unavailable");
    return new Uint8Array(await result.arrayBuffer());
  });
}

export function webmailMime(message: PreparedEmail, maxBytes: number) {
  return encodeAttachment(webmailMimeBytes(message, maxBytes), "binary");
}

export type { WebmailContext };
