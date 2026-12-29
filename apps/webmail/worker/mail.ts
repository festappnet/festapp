import PostalMime, { type Address } from 'postal-mime';
import { imageContentType } from '../src/raster';

export { imageContentType };

export const MAX_MAIL_BYTES = 25 * 1024 * 1024;
export const MAX_UPLOAD_BYTES = 7 * 1024 * 1024;
export const UUID = /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/i;
const SAFE_INLINE_TYPES = new Set(['image/png', 'image/jpeg', 'image/gif', 'image/webp']);

export function inlineType(type: string) {
  return SAFE_INLINE_TYPES.has(type) ? type : 'application/octet-stream';
}

function addresses(list: Address[] = []): string[] {
  return list.flatMap((entry) => entry.group ? addresses(entry.group) : entry.address ? [entry.address] : []);
}

export async function digest(bytes: ArrayBuffer | string) {
  return Array.from(new Uint8Array(await crypto.subtle.digest('SHA-256',
    typeof bytes === 'string' ? new TextEncoder().encode(bytes) : bytes)),
  (byte) => byte.toString(16).padStart(2, '0')).join('');
}

export function tidyFilename(value: string) {
  return value.replace(/[\u0000-\u001f\u007f/\\]/g, '_').trim().slice(0, 180) || 'příloha';
}

function ids(value?: string) {
  return (value?.match(/<[^<>\r\n]{1,250}>/g) ?? []).slice(-100);
}

// Display metadata only. Never substitute this value for the actual address.
export function senderDisplayName(name?: string) {
  const clean = name?.replace(/[\s\p{Cc}\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069]+/gu, ' ').trim();
  return clean ? Array.from(clean).slice(0, 160).join('').trimEnd() : undefined;
}

export async function parseInbound(raw: ArrayBuffer, envelopeFrom: string, recipient: string, deliveryId?: string) {
  const mime = await PostalMime.parse(raw, { maxNestingDepth: 20, maxHeadersSize: 128 * 1024 });
  const attachments = await Promise.all(mime.attachments.map(async (attachment) => {
    const content = attachment.content instanceof Uint8Array
      ? Uint8Array.from(attachment.content).buffer
      : attachment.content;
    if (!(content instanceof ArrayBuffer)) throw new Error('Invalid attachment payload');
    const cid = attachment.contentId?.replace(/^<|>$/g, '');
    return {
      name: tidyFilename(attachment.filename || 'příloha'),
      type: imageContentType(new Uint8Array(content, 0, Math.min(12, content.byteLength))) || 'application/octet-stream',
      size: content.byteLength,
      cid,
      content,
      digest: await digest(content),
    };
  }));
  const headers = {
    from: mime.from?.address || envelopeFrom,
    replyTo: addresses(mime.replyTo),
    to: addresses(mime.to),
    cc: addresses(mime.cc),
    bcc: [],
    subject: (mime.subject || '').slice(0, 998),
    text: (mime.text || '').slice(0, 600_000),
    html: (mime.html || '').slice(0, 600_000),
    messageId: ids(mime.messageId)[0],
    inReplyTo: ids(mime.inReplyTo).at(-1),
    references: ids(mime.references),
  };
  const timestamp = mime.date ? Date.parse(mime.date) : NaN;
  // The bounded projection is for reading. Keep the existing identity for
  // messages that fit it and version the identity when the full body differs.
  const completeBody = (mime.text?.length ?? 0) <= 600_000 && (mime.html?.length ?? 0) <= 600_000;
  const complete = completeBody && (mime.subject?.length ?? 0) <= 998;
  const stable = { envelopeFrom, ...headers, date: mime.date,
    nonce: !headers.messageId && !mime.date ? deliveryId ?? crypto.randomUUID() : null,
    attachments: attachments.map(({ name, cid, digest }) => ({ name, cid, digest })) };
  const legacyDigest = await digest(JSON.stringify(stable));
  let identity = legacyDigest;
  if (!complete) {
    const [subject, text, html] = await Promise.all([
      digest(mime.subject ?? ''), digest(mime.text ?? ''), digest(mime.html ?? ''),
    ]);
    identity = await digest(JSON.stringify({ version: 2, ...stable, subject, text, html }));
  }
  // Multiple parents cannot establish one direct edge. Keep legacy ancestry
  // fields in the identity so that reprocessing existing mail is stable.
  const parents = mime.headers.filter(({ key }) => key === 'in-reply-to');
  const singleParent = parents.length === 1 && parents[0].value.trim() === headers.inReplyTo;
  const fromName = mime.from?.address ? senderDisplayName(mime.from.name) : undefined;
  return { ...headers, inReplyTo: parents.length === 1 && ids(parents[0].value).length === 1 ? headers.inReplyTo : undefined,
    fromName, recipient, digest: identity, ...(!complete && { legacyDigest }), attachments, completeBody,
    singleParent: singleParent && !mime.headers.some(({ key }) => key === 'references'),
    digestEligible: envelopeFrom.includes('@') && !automatedMail(mime.headers, headers.from) &&
      !mime.headers.some(({ key, value }) => key === 'x-spam-flag' && /^yes/i.test(value.trim())),
    autoReplyAllowed: mayAutoReply(mime.headers, envelopeFrom, headers.from),
    date: Number.isFinite(timestamp) ? new Date(timestamp).toISOString() : new Date().toISOString() };
}


export function mayAutoReply(headers: Array<{ key: string; value: string }>, envelopeFrom: string, from: string) {
  if (!envelopeFrom.includes('@') || envelopeFrom.toLowerCase() !== from.toLowerCase()) return false;
  if (automatedMail(headers, from)) return false;
  return authenticatedSender(headers);
}

function automatedMail(headers: Array<{ key: string; value: string }>, from: string) {
  return /^(mailer-daemon|postmaster|no[-_.]?reply)@/i.test(from) || headers.some(({ key, value }) => key.startsWith('list-') || key === 'x-auto-response-suppress' ||
    (key === 'auto-submitted' && value.trim().toLowerCase() !== 'no') ||
    (key === 'precedence' && /^(bulk|list|junk)$/i.test(value.trim())));
}

function authenticatedSender(headers: Array<{ key: string; value: string }>) {
  const first = headers.find(({ key }) => key === 'authentication-results')?.value;
  if (!first) return false;
  // Match a conservative subset of RFC 8601. Treat unsupported syntax as unavailable.
  const withoutComments = first.replace(/\([^()"\\]*\)/g, ' ');
  if (/[()"\\]/.test(withoutComments)) return false;
  const [authority, ...results] = withoutComments.split(';');
  return /^mx\.cloudflare\.net(?:\s+1)?$/i.test(authority.trim()) &&
    results.some((result) => /^\s*dmarc\s*=\s*pass(?:\s|$)/i.test(result));
}
