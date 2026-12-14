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

function htmlPreview(value: string, limit: number) {
  const hidden = new Set(["head", "script", "style", "template"]);
  const breaks = new Set(["br", "p", "div", "li", "tr", "td", "th", "blockquote"]);
  const text: string[] = [];
  let hiddenDepth = 0;
  new Parser({
    onopentag(name) {
      if (hidden.has(name)) hiddenDepth++;
      if (hiddenDepth === 0 && breaks.has(name)) text.push(" ");
    },
    onclosetag(name) {
      if (hidden.has(name)) hiddenDepth--;
      if (hiddenDepth === 0 && breaks.has(name)) text.push(" ");
    },
    ontext(value) {
      if (hiddenDepth === 0) text.push(value);
    },
  }).end(value);
  return preview(text.join(""), limit);
}

export type WebmailDelivery = {
  id: string;
  organization: number;
  to: string;
  mobile_ios: boolean;
  mobile_android: boolean;
  extended_preview?: boolean;
  can_reply?: boolean;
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
  const subject = preview(record.notification_subject, 80);
  const limit = record.extended_preview === true ? 360 : 120;
  const excerpt = preview(record.notification_text, limit) ||
    htmlPreview(record.notification_html ?? "", limit);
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
    headings: { en: subject || "Mail", cs: subject || "Pošta" },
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
