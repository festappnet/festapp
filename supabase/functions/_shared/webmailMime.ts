import { encodeAttachment } from "./emailAttachmentEncoding.ts";

const address = /^[a-z0-9._%+!-]+@[a-z0-9.-]+\.[a-z0-9-]+$/i;

export type WebmailMimeMessage = {
  from: string;
  to: string;
  replyTo: string;
  subject: string;
  text?: string;
  html: string;
  attachments: Array<{ filename: string; content: string; contentType: string; encoding: "base64"; contentId?: string; disposition?: "INLINE" | "ATTACHMENT" }>;
  webmail?: { to: string[]; cc: string[]; inReplyTo?: string; references?: string[]; automatic?: boolean };
};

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
export function webmailMimeBytes(message: WebmailMimeMessage & { newsletter?: unknown; organizerOrderSender?: unknown }, maxBytes: number, archiveBcc: string[] = []) {
  const meta = message.webmail;
  if (
    !meta || message.newsletter || message.organizerOrderSender ||
    message.replyTo !== message.from ||
    /[\r\n]/.test(message.subject) ||
    [message.from, message.to, ...meta.to, ...meta.cc, ...archiveBcc].some((v) =>
      !address.test(v) || v.length > 254
    )
  ) {
    throw new Error("invalid_webmail_headers");
  }
  const mixed = message.attachments.some((file) => !file.contentId)
    ? "mixed-" + crypto.randomUUID() : null;
  const related = message.attachments.some((file) => file.contentId)
    ? "related-" + crypto.randomUUID() : null;
  const alternative = "alt-" + crypto.randomUUID();
  const lines = [
    "From: " + message.from,
    "To: " + (meta.to.join(",\r\n ") || "undisclosed-recipients:;"),
    ...(meta.cc.length ? ["Cc: " + meta.cc.join(",\r\n ")] : []),
    ...(archiveBcc.length ? ["Bcc: " + archiveBcc.join(",\r\n ")] : []),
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
      "Content-Type: multipart/" + kind +
        (kind === "related" ? '; type="text/html"' : "") + ";",
      ' boundary="' + boundary + '"',
      "",
    );
  const body = (type: string, value: string) =>
    lines.push(
      "Content-Type: text/" + type + "; charset=UTF-8",
      "Content-Transfer-Encoding: base64",
      "",
      folded(encodeAttachment(value.replace(/\r\n?|\n/g, "\r\n"), "binary")),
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
  if (mixed) {
    multipart("mixed", mixed);
    lines.push("--" + mixed);
  }
  multipart("alternative", alternative);
  lines.push("--" + alternative);
  body("plain", message.text ?? "");
  lines.push("--" + alternative);
  // RFC 2387: HTML is the first (root) part, followed by its CID resources.
  if (related) {
    multipart("related", related);
    lines.push("--" + related);
  }
  body("html", message.html);
  if (related) {
    files(related, true);
    lines.push("--" + related + "--");
  }
  lines.push("--" + alternative + "--");
  if (mixed) {
    files(mixed, false);
    lines.push("--" + mixed + "--");
  }
  lines.push("");
  const raw = lines.join("\r\n");
  if (
    lines.some((line) => line.length > 998 && !line.includes("\r\n")) ||
    new TextEncoder().encode(raw).length > Math.min(maxBytes, 40_000_000)
  ) throw new Error("webmail_size_limit");
  return new TextEncoder().encode(raw);
}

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
export const webmailMimeUuid = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/;

export async function prepareWebmailMime(
  context: WebmailContext,
  recipient: string,
  loadAttachment: (mailbox: string, id: string, size: number) => Promise<Uint8Array | null>,
): Promise<WebmailMimeMessage> {
  const { mailboxId, from, to, cc, subject, inReplyTo, automatic } =
    context;
  const text = context.text ?? "";
  const html = context.html ?? "";
  if (
    !webmailMimeUuid.test(mailboxId) || !address.test(from) || !address.test(recipient) ||
    !Array.isArray(to) || !Array.isArray(cc) || !Array.isArray(context.attachments) ||
    typeof subject !== "string" || typeof text !== "string" || typeof html !== "string" ||
    context.attachments.some((file) => !file || !Number.isSafeInteger(file.size) || file.size < 0 ||
      typeof file.name !== "string" || typeof file.type !== "string" || typeof file.id !== "string") ||
    [...to, ...cc].some((value) =>
      !address.test(value) || value.length > 254
    ) ||
    /[\r\n]/.test(subject) ||
    context.attachments.reduce((n, file) => n + file.size, 0) > 7340032
  ) {
    throw new Error("invalid_webmail_context");
  }
  const attachments: WebmailMimeMessage["attachments"] = [];
  for (const file of context.attachments) {
    const data = await loadAttachment(mailboxId, file.id, file.size);
    if (data === null) continue;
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
