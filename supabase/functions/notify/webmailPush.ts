import { Parser } from "npm:htmlparser2@12.0.0";

const minimumVersion = [0, 20, 729];
// OneSignal reports Android's versionCode. Keep the canonical build for each
// supported webmail policy threshold, including the first native push release.
const androidBuildByVersion = new Map([
  ["0.20.729", 1333],
  ["0.20.730", 1334],
  ["0.20.731", 1335],
]);
const uuid = /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i;

function parseVersion(version: unknown): number[] | undefined {
  if (typeof version !== "string" || !/^\d+\.\d+\.\d+$/.test(version)) return;
  const numbers = version.split(".").map(Number);
  if (numbers.every(Number.isSafeInteger)) return numbers;
}

function isAndroidPush(type: unknown): boolean {
  return type === "AndroidPush" || type === "Android";
}

function supportsVersion(device: { type?: unknown; app_version?: unknown }, minimum: number[]): boolean {
  const version = device.app_version;
  if (isAndroidPush(device.type) && typeof version === "string" && /^\d+$/.test(version)) {
    const build = Number(version);
    const minimumBuild = androidBuildByVersion.get(minimum.join("."));
    return minimumBuild !== undefined && Number.isSafeInteger(build) && build >= minimumBuild;
  }
  const numbers = parseVersion(version);
  if (!numbers) return false;
  const mismatch = numbers.findIndex((part, i) => part !== minimum[i]);
  return mismatch < 0 || numbers[mismatch] > minimum[mismatch];
}

function preview(value: unknown, limit: number) {
  if (typeof value !== "string") return "";
  const chars = Array.from(value.replace(/[\p{Cs}\p{Cc}\u202A-\u202E\u2066-\u2069\s]+/gu, " ").trim());
  return chars.length <= limit ? chars.join("") : chars.slice(0, limit - 1).join("").trimEnd() + "…";
}

const forwardMarker = /^[\p{Pd}_ ]*(?:(?:begin )?forwarded (?:message|mail|email)(?: from .*)?|original message|(?:začátek )?přeposlaná zpráva(?: od .*)?|přeposlaný e-mail|původní zpráva|preposlaná správa|pôvodná správa):?[\p{Pd}_ ]*$/iu;
const senderHeader = /^(?:from|od|odesílatel|odosielateľ)\s*:/iu;
const mailHeader = /^(?:from|od|odesílatel|odosielateľ|sent|odesláno|odoslané|date|datum|dátum|to|komu|cc|kopie|kópia|bcc|reply-to|subject|předmět|predmet)\s*:/iu;
const replyMarker = /^(?:on .+ wrote|[^@]+@.+ (?:wrote|napsal(?:a|\/a)?)|dne .+ napsal(?:a|\/a)?(?: .+)?):$/iu;
const arrows = /^[>›»→↪↩➜➡\uFE0F\s]+/u;

function cleanSubject(value: unknown) {
  const topic = preview(value, 240).replace(arrows, "")
    .replace(/^(?:(?:re|fwd?|odp|přeposláno|přep)\s*:\s*)+/iu, "").replace(arrows, "");
  return forwardMarker.test(topic) ? "" : preview(topic, 80);
}

// Keep line boundaries until we've distinguished an actual reply from a
// forward that has no text of its own. In the latter case preview its body.
function messageExcerpt(value: string) {
  const lines = value.split(/\r\n?|\n/).map((raw) => ({
    quoted: raw.trimStart().startsWith(">"),
    text: raw.replace(arrows, "").trimEnd(),
  })).filter((line) => line.text && !/^[-_]{4,}$/.test(line.text));
  const result: string[] = [];
  let readingHeaders = false;
  let quotedBody = false;
  let forwardedSubject = "";
  for (const [index, { text, quoted }] of lines.entries()) {
    if (replyMarker.test(text) || text === "--") break;
    if (forwardMarker.test(text) || (senderHeader.test(text) && mailHeader.test(lines[index + 1]?.text ?? ""))) {
      if (result.length) break;
      readingHeaders = true;
      continue;
    }
    if (readingHeaders && mailHeader.test(text)) {
      const subject = text.match(/^(?:subject|předmět|predmet)\s*:(.*)$/iu);
      if (subject && !forwardedSubject) forwardedSubject = cleanSubject(subject[1]);
      continue;
    }
    if (!result.length) quotedBody = quoted;
    if (quoted && !quotedBody) break;
    readingHeaders = false;
    result.push(text);
  }
  return { body: result.join(" "), forwardedSubject };
}

function htmlText(value: string) {
  const hidden = new Set(["head", "script", "style", "template"]);
  const breaks = new Set(["br", "p", "div", "li", "tr", "td", "th", "blockquote"]);
  const text: string[] = [];
  let hiddenDepth = 0;
  new Parser({
    onopentag(name) {
      if (hidden.has(name)) hiddenDepth++;
      if (hiddenDepth === 0 && breaks.has(name)) text.push("\n");
      if (hiddenDepth === 0 && name === "blockquote") text.push("----- Original message -----\n");
    },
    onclosetag(name) {
      if (hidden.has(name)) hiddenDepth--;
      if (hiddenDepth === 0 && breaks.has(name)) text.push("\n");
    },
    ontext(value) {
      if (hiddenDepth === 0) text.push(value);
    },
  }).end(value);
  return text.join("");
}

// Some senders put HTML character references in the text/plain alternative.
// Decode them once before truncation, without interpreting literal tags or
// consuming unterminated ampersands in prose and query strings.
function plainText(value: string) {
  if (!value.includes("&")) return value;
  return htmlText(value.replace(/<|&(?!(?:#[0-9]{1,7}|#x[0-9a-f]{1,6}|[a-z][a-z0-9]{1,31});)/gi,
    (char) => char === "<" ? "&lt;" : "&amp;"));
}

export type WebmailDelivery = {
  id: string;
  organization: number;
  to: string;
  mobile_ios: boolean;
  mobile_android: boolean;
  extended_preview?: boolean;
  can_reply?: boolean;
  notification_sender?: string | null;
  notification_subject?: string | null;
  notification_text?: string | null;
  notification_html?: string | null;
  data: { kind: "webmail_incoming"; mailbox: string; message: string };
};

export async function buildWebmailPush(
  record: WebmailDelivery,
  appId: string,
  apiKey: string,
  fetchUser: typeof fetch = fetch,
  replyPolicy?: { minimumVersion: unknown; label: unknown },
) {
  if (!uuid.test(record.to) ||
    !uuid.test(record.data.mailbox) ||
    !uuid.test(record.data.message) ||
    !Number.isSafeInteger(record.organization) ||
    record.organization <= 0) {
    throw new Error("invalid_webmail_push");
  }
  const url = new URL(
    `/apps/${encodeURIComponent(appId)}/users/by/external_id/${record.to}`,
    "https://api.onesignal.com",
  );
  const response = await fetchUser(url, {
    headers: { Authorization: `Key ${apiKey}` },
    redirect: "error",
    signal: AbortSignal.timeout(6000),
  });
  if (response.status === 404) return null;
  if (!response.ok) throw new Error("webmail_subscriptions_unavailable");
  const user = await response.json();
  if (user.identity?.external_id !== record.to ||
    !Array.isArray(user.subscriptions)) {
    return null;
  }
  const devices = user.subscriptions
    .filter((device: Record<string, unknown> | null) =>
      device && device.app_id === appId && device.enabled === true &&
      typeof device.id === "string" && uuid.test(device.id) &&
      supportsVersion(device, minimumVersion) &&
      (((device.type === "iOSPush" || device.type === "iOS") && record.mobile_ios === true) ||
        (isAndroidPush(device.type) && record.mobile_android === true))
    );
  const ids = [...new Set(devices.map((device: { id: string }) => device.id))];
  if (!ids.length) return null;
  const sender = preview(record.notification_sender, 80);
  const { body, forwardedSubject } = messageExcerpt(
    plainText(record.notification_text?.trim() ?? "") || htmlText(record.notification_html ?? ""),
  );
  const subject = cleanSubject(record.notification_subject) || forwardedSubject;
  const heading = sender || subject;
  const limit = record.extended_preview === true ? 360 : 120;
  const repeatsSubject = body === subject || body.startsWith(subject + " ") || body.startsWith(subject + ":");
  const includeSubject = sender && subject && subject !== sender && !repeatsSubject;
  const excerpt = preview(includeSubject ? [subject, body].filter(Boolean).join(" - ") : body, limit);
  const mailboxGroup = `webmail:${record.data.mailbox}`;
  const replyMinimum = parseVersion(replyPolicy?.minimumVersion);
  const replyLabel = preview(replyPolicy?.label, 32);
  // One provider delivery keeps the same idempotency key across retries.
  const offerReply = record.can_reply === true && replyMinimum && replyLabel &&
    devices.every((device: { type?: unknown; app_version?: unknown }) => supportsVersion(device, replyMinimum));
  return {
    app_id: appId,
    include_subscription_ids: ids,
    idempotency_key: record.id,
    ttl: 3600,
    thread_id: mailboxGroup,
    android_group: mailboxGroup,
    ...(offerReply ? { buttons: [{ id: "webmail_reply", text: replyLabel }] } : {}),
    headings: { en: heading || "Mail", cs: heading || "Pošta" },
    contents: { en: excerpt || "You have new mail.", cs: excerpt || "Přišla vám nová zpráva." },
    data: {
      kind: "webmail_incoming",
      organization: record.organization,
      mailbox: record.data.mailbox,
      message: record.data.message,
      recipient: record.to,
    },
  };
}
