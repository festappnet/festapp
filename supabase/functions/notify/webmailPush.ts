const minimumVersion = [0, 20, 729];
const uuid = /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i;

function supportsMail(version: unknown): boolean {
  if (typeof version !== "string" || !/^\d+\.\d+\.\d+$/.test(version)) {
    return false;
  }
  const numbers = version.split(".").map(Number);
  const mismatch = numbers.findIndex((part, i) => part !== minimumVersion[i]);
  return mismatch < 0 || numbers[mismatch] > minimumVersion[mismatch];
}

export type WebmailDelivery = {
  id: string;
  organization: number;
  to: string;
  mobile_ios: boolean;
  mobile_android: boolean;
  data: { kind: "webmail_incoming"; mailbox: string; message: string };
};

export async function buildWebmailPush(
  record: WebmailDelivery,
  appId: string,
  apiKey: string,
  fetchUser: typeof fetch = fetch,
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
  const ids = [...new Set(user.subscriptions
    .filter((device: Record<string, unknown> | null) =>
      device && device.app_id === appId && device.enabled === true &&
      typeof device.id === "string" && uuid.test(device.id) &&
      supportsMail(device.app_version) &&
      ((device.type === "iOS" && record.mobile_ios === true) ||
        (device.type === "Android" && record.mobile_android === true))
    )
    .map((device: { id: string }) => device.id))];
  if (!ids.length) return null;
  return {
    app_id: appId,
    include_subscription_ids: ids,
    idempotency_key: record.id,
    ttl: 3600,
    headings: { en: "Mail", cs: "Pošta" },
    contents: { en: "You have new mail.", cs: "Přišla vám nová zpráva." },
    data: {
      kind: "webmail_incoming",
      organization: record.organization,
      mailbox: record.data.mailbox,
      message: record.data.message,
      recipient: record.to,
    },
  };
}
