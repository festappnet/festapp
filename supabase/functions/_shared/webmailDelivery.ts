import { encodeAttachment, type PreparedEmail } from "./emailDelivery.ts";

type FileRef = {
  id: string;
  size: number;
  name: string;
  type: string;
  cid?: string;
};
export type WebmailContext = {
  mailboxId: string;
  from: string;
  subject: string;
  text: string;
  html: string;
  to: string[];
  cc: string[];
  attachments: FileRef[];
  inReplyTo?: string;
  references?: string[];
  automatic?: boolean;
};
const uuid = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/;
const address = /^[a-z0-9._%+!-]+@[a-z0-9.-]+\.[a-z0-9-]+$/i;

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
  const { mailboxId, from, to, cc, text, html, subject, inReplyTo, automatic } =
    context;
  if (
    !uuid.test(mailboxId) || !address.test(from) || !address.test(recipient) ||
    [...to, ...cc].some((value) =>
      !address.test(value) || value.length > 254
    ) ||
    /[\r\n]/.test(subject) ||
    context.attachments.reduce((n, file) => n + file.size, 0) > 7340032
  ) {
    throw new Error("invalid_webmail_context");
  }
  const attachments: PreparedEmail["attachments"] = [];
  for (const file of context.attachments) {
    const origin = new URL(Deno.env.get("WEBMAIL_STORAGE_URL") ?? "");
    const token = Deno.env.get("WEBMAIL_STORAGE_TOKEN");
    if (origin.protocol !== "https:" || !token || !uuid.test(file.id)) {
      throw new Error("invalid_webmail_storage");
    }
    const result = await request(
      new URL("/internal/files/" + mailboxId + "/" + file.id, origin),
      {
        headers: { Authorization: "Bearer " + token },
        redirect: "error",
        signal: AbortSignal.timeout(15000),
      },
    );
    if (!result.ok) throw new Error("webmail_attachment_unavailable");
    const data = new Uint8Array(await result.arrayBuffer());
    if (data.length !== file.size) {
      throw new Error("webmail_attachment_size_mismatch");
    }
    attachments.push({
      content: encodeAttachment(data, "binary"),
      filename: file.name,
      contentType: file.type,
      encoding: "base64",
      ...(file.cid
        ? { contentId: file.cid, disposition: "INLINE" as const }
        : {}),
    });
  }
  return {
    from,
    to: recipient,
    replyTo: from,
    subject,
    text,
    attachments,
    html: html ||
      "<pre>" +
        text.replaceAll("&", "&amp;").replaceAll("<", "&lt;").replaceAll(
          ">",
          "&gt;",
        ) + "</pre>",
    webmail: { to, cc, inReplyTo, references: context.references, automatic },
  };
}

function folded(data: string) {
  return data.match(/.{1,76}/g)?.join("\r\n") ?? "";
}
function subjectWords(value: string) {
  const parts: string[] = [];
  let buffer = "";
  for (const char of value) {
    if (new TextEncoder().encode(buffer + char).length > 42) {
      parts.push(buffer);
      buffer = "";
    }
    buffer += char;
  }
  parts.push(buffer);
  return parts.map((part) =>
    "=?UTF-8?B?" + encodeAttachment(part, "binary") + "?="
  ).join("\r\n ");
}

// RFC 5322 dot-atoms and no-fold literals. Reject obsolete syntax and
// control characters even when a queued payload predates ingestion checks.
const dotAtom = /^[a-zA-Z0-9!#$%&'*+/=?^_`{|}~-]+(?:\.[a-zA-Z0-9!#$%&'*+/=?^_`{|}~-]+)*$/;
function validMessageId(value: unknown): value is string {
  if (typeof value !== "string" || value.length > 962) return false;
  const at = value.indexOf("@");
  const domain = value.slice(at + 1);
  return at > 0 && dotAtom.test(value.slice(0, at)) &&
    (dotAtom.test(domain) || /^\[[\x21-\x5a\x5e-\x7e]*\]$/.test(domain));
}

function idHeader(name: string, ids: string[]) {
  let line = name + ":";
  const lines: string[] = [];
  for (const id of ids) {
    if (line.length + id.length + 3 > 78) {
      lines.push(line);
      line = "";
    }
    line += " <" + id + ">";
  }
  return [...lines, line].join("\r\n");
}

// SES receives a single envelope destination per canonical queue row. MIME
// retains visible To/Cc headers. The renderer never receives the Bcc list.
export function webmailMime(message: PreparedEmail, maxBytes: number) {
  const meta = message.webmail;
  if (
    !meta || message.newsletter || message.organizerOrderSender ||
    message.replyTo !== message.from ||
    /[\r\n]/.test(message.subject) ||
    [message.from, message.to, ...meta.to, ...meta.cc].some((v) =>
      !address.test(v) || v.length > 254
    )
  ) {
    throw new Error("invalid_webmail_headers");
  }
  const mixed = "mixed-" + crypto.randomUUID();
  const related = "related-" + crypto.randomUUID();
  const alternative = "alt-" + crypto.randomUUID();
  const lines = [
    "From: " + message.from,
    "To: " + (meta.to.join(",\r\n ") || "undisclosed-recipients:;"),
    ...(meta.cc.length ? ["Cc: " + meta.cc.join(",\r\n ")] : []),
    "Subject: " + subjectWords(message.subject),
    "MIME-Version: 1.0",
    ...(meta.automatic
      ? ["Auto-Submitted: auto-replied", "X-Auto-Response-Suppress: All"]
      : []),
  ];
  const parent = validMessageId(meta.inReplyTo) ? meta.inReplyTo : undefined;
  const references = Array.isArray(meta.references)
    ? meta.references.slice(-100).filter(validMessageId)
    : [];
  const chain = new Set(references);
  if (parent) {
    lines.push(idHeader("In-Reply-To", [parent]));
    chain.delete(parent);
    chain.add(parent);
  }
  if (chain.size) lines.push(idHeader("References", [...chain]));
  const multipart = (kind: string, boundary: string) =>
    lines.push(
      "Content-Type: multipart/" + kind + '; boundary="' + boundary + '"',
      "",
    );
  const body = (type: string, value: string) =>
    lines.push(
      "Content-Type: text/" + type + "; charset=UTF-8",
      "Content-Transfer-Encoding: base64",
      "",
      folded(encodeAttachment(value, "binary")),
    );
  const files = (boundary: string, inline: boolean) => {
    for (const a of message.attachments) {
      if (!!a.contentId !== inline) continue;
      if (
        !/^[\w.+-]+\/[\w.+-]+$/.test(a.contentType) ||
        (a.contentId && !/^[\w.@+-]{1,160}$/.test(a.contentId)) ||
        !/^[A-Za-z0-9+/]*={0,2}$/.test(a.content)
      ) throw new Error("invalid_webmail_attachment");
      const filename = encodeURIComponent(a.filename).replace(
        /['()*]/g,
        (c) => "%" + c.charCodeAt(0).toString(16),
      );
      lines.push(
        "--" + boundary,
        "Content-Type: " + a.contentType,
        "Content-Disposition: " + (inline ? "inline" : "attachment") +
          "; filename*=UTF-8''" + filename,
        ...(inline ? ["Content-ID: <" + a.contentId + ">"] : []),
        "Content-Transfer-Encoding: base64",
        "",
        folded(a.content),
      );
    }
  };
  multipart("mixed", mixed);
  lines.push("--" + mixed);
  multipart("alternative", alternative);
  lines.push("--" + alternative);
  body("plain", message.text ?? "");
  lines.push("--" + alternative);
  multipart("related", related);
  lines.push("--" + related);
  body("html", message.html);
  files(related, true);
  lines.push("--" + related + "--", "--" + alternative + "--");
  files(mixed, false);
  lines.push("--" + mixed + "--", "");
  const raw = lines.join("\r\n");
  if (
    lines.some((line) => line.length > 998 && !line.includes("\r\n")) ||
    new TextEncoder().encode(raw).length > Math.min(maxBytes, 40_000_000)
  ) throw new Error("webmail_size_limit");
  return encodeAttachment(raw, "binary");
}
