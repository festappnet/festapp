import { escapeEmailHtml } from "./emailActionLink.ts";
import type { PreparedEmail } from "./emailDelivery.ts";
import type { OrganizerOrderSender } from "./organizerOrderSender.ts";

type Digest = {
  origin: string;
  ageHours: number;
  intervalHours: number;
  boxes: Array<{ id: string; address: string; count: number }>;
};

export function renderWebmailDigest(
  data: Digest, organization: number, to: string, sender: OrganizerOrderSender,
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
