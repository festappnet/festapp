import { webmailMime } from "./webmailDelivery.ts";
import { isOrganizerOrderEmailKind } from "./organizerOrderSender.ts";
// SES credentials are scoped to the authenticated process-email-queue worker.
import type { PreparedEmail } from "./emailDelivery.ts";
export type SesCredentials = {
  region: string;
  accessKey: string;
  secretKey: string;
  sessionToken?: string;
};
export type SesConfig = SesCredentials & {
  sender: string;
  transactionalSet: string;
  securitySet: string;
  engagementSet?: string;
  organizerOrderSet?: string;
  newsletterSet?: string;
  newsletterOpenSet?: string;
  newsletterEngagementSet?: string;
  newsletterSender?: string;
  maxBytes: number;
};
export class SesFailure extends Error {
  constructor(
    public outcome: "retry" | "dead" | "unknown",
    public code: string,
  ) {
    super(code);
  }
}
function hex(bytes: ArrayBuffer) {
  return Array.from(
    new Uint8Array(bytes),
    (b) => b.toString(16).padStart(2, "0"),
  ).join("");
}
async function sha(value: string) {
  return hex(
    await crypto.subtle.digest("SHA-256", new TextEncoder().encode(value)),
  );
}
async function hmac(key: Uint8Array<ArrayBuffer>, value: string) {
  const k = await crypto.subtle.importKey(
    "raw",
    key,
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  return new Uint8Array(
    await crypto.subtle.sign("HMAC", k, new TextEncoder().encode(value)),
  );
}
export function sesBody(
  message: PreparedEmail,
  config: SesConfig,
  tags: Record<string, string>,
  sensitive: boolean,
  engagement = false,
) {
  const newsletter = tags.message_kind === "newsletter";
  if (engagement && !newsletter && !config.engagementSet) {
    throw new SesFailure("dead", "engagement_set_missing");
  }
  const newsletterSet = sensitive ? config.newsletterSet
    : engagement ? config.newsletterEngagementSet : config.newsletterOpenSet;
  if (newsletter !== !!message.newsletter) throw new SesFailure("dead", "invalid_newsletter_payload");
  const address = message.from.match(/<([^<>]+)>$/)?.[1] ?? message.from;
  const organizerOrder = message.organizerOrderSender;
  if (organizerOrder && (!isOrganizerOrderEmailKind(tags.message_kind) ||
      !config.organizerOrderSet || [config.securitySet, config.transactionalSet, config.engagementSet, config.newsletterSet].includes(config.organizerOrderSet) ||
      address !== organizerOrder.address || address !== message.from ||
      !/^[^<>;,\s@]+@[a-z0-9.-]+$/.test(address) || !/^[0-9a-f]{48}$/.test(organizerOrder.challenge))) {
    throw new SesFailure("dead", "invalid_organizer_order_sender");
  }
  if (newsletter) {
    const details = message.newsletter!;
    const unsubscribe = details.unsubscribe ? URL.parse(details.unsubscribe) : null;
    if (!newsletterSet || !config.newsletterSender ||
        [config.transactionalSet, config.securitySet, config.engagementSet, config.organizerOrderSet].includes(newsletterSet) ||
        (!sensitive && newsletterSet === config.newsletterSet) ||
        (engagement && (sensitive || newsletterSet === config.newsletterOpenSet)) ||
        (details.customSender ? !/^[0-9a-f]{48}$/.test(details.senderChallenge ?? "") : address !== config.newsletterSender) ||
        address !== message.from || !/^[^\<\>;,\s@]+@[a-z0-9.-]+$/.test(address) ||
        (details.test && !sensitive) || message.attachments.length || !message.text ||
        (!details.test && (!unsubscribe || unsubscribe.protocol !== "https:" || unsubscribe.username || unsubscribe.password ||
         !/^[0-9a-f]{64}$/.test(unsubscribe.searchParams.get("token") ?? "")))) {
      throw new SesFailure("dead", "invalid_newsletter_transport");
    }
  }
  if (
    (!newsletter && !organizerOrder && address !== config.sender) ||
    /[\r\n]/.test(message.from + message.replyTo + message.subject)
  ) throw new SesFailure("dead", "invalid_sender");
  const size = new TextEncoder().encode(message.html + message.subject + (message.text ?? "")).length +
    message.attachments.reduce((sum, a) => sum + a.content.length + 1024, 0);
  if (size > Math.min(config.maxBytes, 40_000_000) - 4096) {
    throw new SesFailure("dead", "message_too_large");
  }
  return {
    FromEmailAddress: message.from,
    ReplyToAddresses: [message.replyTo],
    Destination: { ToAddresses: [message.to] },
    ConfigurationSetName: organizerOrder ? config.organizerOrderSet : newsletter ? newsletterSet : sensitive
      ? config.securitySet
      : engagement
      ? config.engagementSet
      : config.transactionalSet,
    EmailTags: Object.entries(tags).map(([Name, Value]) => ({ Name, Value })),
    Content: {
      Simple: {
        Subject: { Data: message.subject, Charset: "UTF-8" },
        Body: {
          Html: { Data: message.html, Charset: "UTF-8" },
          ...(newsletter ? { Text: { Data: message.text, Charset: "UTF-8" } } : {}),
        },
        ...(newsletter && message.newsletter?.unsubscribe ? { Headers: [
          { Name: "List-Unsubscribe", Value: `<${message.newsletter.unsubscribe}>` },
          { Name: "List-Unsubscribe-Post", Value: "List-Unsubscribe=One-Click" },
        ] } : {}),
        Attachments: message.attachments.map((a) => ({
          FileName: a.filename,
          ContentType: a.contentType,
          RawContent: a.content,
          ContentDisposition: a.disposition ?? "ATTACHMENT",
          ...(a.contentId ? { ContentId: a.contentId } : {}),
          ContentTransferEncoding: "BASE64",
        })),
      },
    },
  };
}
export async function sesRequest(
  config: SesCredentials,
  method: "GET" | "POST",
  path: string,
  payload: unknown,
  sendFetch: typeof fetch = fetch,
  identity = false,
): Promise<Record<string, any>> {
  if (!config.region || !config.accessKey || !config.secretKey) {
    throw new SesFailure("dead", "ses_not_configured");
  }
  const service = identity ? "sts" : "ses";
  const host = identity
      ? `sts.${config.region}.amazonaws.com`
      : `email.${config.region}.amazonaws.com`,
    body = identity
      ? "Action=GetCallerIdentity&Version=2011-06-15"
      : method === "POST"
      ? JSON.stringify(payload)
      : "";
  const amzDate = new Date().toISOString().replace(/[-:]/g, "").replace(
      /\.\d+Z$/,
      "Z",
    ),
    date = amzDate.slice(0, 8);
  const hdr: Record<string, string> = {
    "content-type": identity
      ? "application/x-www-form-urlencoded"
      : "application/json",
    host,
    "x-amz-date": amzDate,
  };
  if (config.sessionToken) hdr["x-amz-security-token"] = config.sessionToken;
  const names = Object.keys(hdr).sort();
  const canonical = names.map((name) => `${name}:${hdr[name]}\n`).join("");
  const scope = `${date}/${config.region}/${service}/aws4_request`;
  const request = [
    method,
    // SES SigV4 canonical paths escape the already URL-encoded path again.
    // An email identity contains %40 on the wire and %2540 in the signature.
    path.split("/").map((segment) =>
      encodeURIComponent(segment).replace(
        /[!'()*]/g,
        (char) => `%${char.charCodeAt(0).toString(16).toUpperCase()}`,
      )
    ).join("/"),
    "",
    canonical,
    names.join(";"),
    await sha(body),
  ].join("\n");
  let key = await hmac(
    new TextEncoder().encode(`AWS4${config.secretKey}`),
    date,
  );
  key = await hmac(key, config.region);
  key = await hmac(key, service);
  key = await hmac(key, "aws4_request");
  hdr.authorization =
    `AWS4-HMAC-SHA256 Credential=${config.accessKey}/${scope}, SignedHeaders=${
      names.join(";")
    }, Signature=${
      hex(
        (await hmac(
          key,
          ["AWS4-HMAC-SHA256", amzDate, scope, await sha(request)].join("\n"),
        )).buffer,
      )
    }`;
  delete hdr.host;
  let res: Response;
  try {
    res = await sendFetch(`https://${host}${path}`, {
      method,
      headers: hdr,
      ...(method === "POST" ? { body } : {}),
      redirect: "error",
      signal: AbortSignal.timeout(10_000),
    });
  } catch {
    throw new SesFailure("unknown", "transport_ambiguous");
  }
  let result: Record<string, any> = {};
  try {
    if (identity) {
      const xml = await res.text();
      const account = xml.match(/<Account>([0-9]{12})<\/Account>/)?.[1];
      if (!res.ok || !account) throw new Error("identity_unavailable");
      result = { Account: account };
    } else result = await res.json();
  } catch {
    throw new SesFailure("unknown", "response_ambiguous");
  }
  if (!res.ok) {
    const code = String(
      result.__type ?? result.code ?? res.headers.get("x-amzn-errortype") ?? "",
    ).split("#").at(-1)?.split(":")[0];
    if (res.status === 429 && code === "TooManyRequestsException") {
      throw new SesFailure("retry", "throttled");
    }
    // An explicit authorization rejection happened before provider acceptance.
    if (
      res.status === 403 && [
        "AccessDenied",
        "AccessDeniedException",
        "ForbiddenException",
      ].includes(code ?? "")
    ) {
      const emailTags = (payload as { EmailTags?: { Name: string; Value: string }[] } | null)?.EmailTags;
      if (path === "/v2/email/outbound-emails" && emailTags?.some(({ Name, Value }) => Name === "message_kind" && Value === "webmail")) {
        const detail = typeof result.message === "string" ? result.message : "";
        const action = detail.match(/\bses:(SendRawEmail|SendEmail)\b/)?.[1] ?? "unknown";
        const resource = detail.includes(":configuration-set/") ? "configuration_set"
          : detail.includes(":identity/") ? "identity" : "unknown";
        const requestId = res.headers.get("x-amzn-requestid") ?? "";
        console.warn("webmail_ses_denied", {
          action, resource, requestId: /^[a-z0-9-]{10,64}$/i.test(requestId) ? requestId : undefined,
        });
      }
      throw new SesFailure("dead", "provider_access_denied");
    }
    if (
      [
        "AccountSuspendedException",
        "BadRequestException",
        "MailFromDomainNotVerifiedException",
        "MessageRejected",
        "NotFoundException",
        "AlreadyExistsException",
        "SendingPausedException",
      ].includes(code ?? "")
    ) throw new SesFailure("dead", code!);
    throw new SesFailure("unknown", `provider_ambiguous_http_${res.status}`);
  }
  return result;
}
export function sesTransportBody(
  message: PreparedEmail, config: SesConfig, tags: Record<string, string>, sensitive: boolean, engagement = false,
) {
  if (tags.message_kind !== "webmail") {
    if (message.webmail) throw new SesFailure("dead", "invalid_webmail_kind");
    return sesBody(message, config, tags, sensitive, engagement);
  }
  if (!sensitive || engagement || !message.webmail) throw new SesFailure("dead", "invalid_webmail_policy");
  return {
    FromEmailAddress: message.from,
    Destination: { ToAddresses: [message.to] },
    ConfigurationSetName: config.securitySet,
    EmailTags: Object.entries(tags).map(([Name, Value]) => ({ Name, Value })),
    Content: { Raw: { Data: webmailMime(message, config.maxBytes) } },
  };
}
export async function sendSes(
  message: PreparedEmail,
  config: SesConfig,
  tags: Record<string, string>,
  sensitive: boolean,
  sendFetch: typeof fetch = fetch,
  engagement = false,
) {
  const result = await sesRequest(
    config,
    "POST",
    "/v2/email/outbound-emails",
    sesTransportBody(message, config, tags, sensitive, engagement),
    sendFetch,
  );
  if (typeof result.MessageId !== "string" || !result.MessageId) {
    throw new SesFailure("unknown", "message_id_missing");
  }
  return result.MessageId;
}

export async function verifySesAccount(
  config: SesCredentials,
  expected: string,
  sendFetch: typeof fetch = fetch,
) {
  if (!/^[0-9]{12}$/.test(expected)) {
    throw new SesFailure("dead", "account_identity_not_configured");
  }
  const identity = await sesRequest(config, "POST", "/", null, sendFetch, true);
  if (identity.Account !== expected) {
    throw new SesFailure("dead", "account_identity_mismatch");
  }
  return identity.Account as string;
}

/** Validate actual provider destinations before accepting a fresh sending quota. */
export async function verifySesConfiguration(
  config: SesConfig,
  topicArn: string,
  sendFetch: typeof fetch = fetch,
) {
  if (!/^arn:aws:sns:[a-z0-9-]+:\d{12}:[A-Za-z0-9_-]+$/.test(topicArn)) {
    throw new SesFailure("dead", "feedback_topic_not_configured");
  }
  const sets: Array<[string, string]> = [[config.securitySet, "disabled"], [
    config.transactionalSet,
    "open",
  ]];
  if (config.engagementSet) sets.push([config.engagementSet, "engagement"]);
  for (const [name, policy] of sets) {
    await verifySesEventDestination(config, name, policy, topicArn, sendFetch);
  }
  const address = config.sender.match(/<([^<>]+)>$/)?.[1] ?? config.sender;
  const identities = [address, address.split("@")[1]].filter(Boolean);
  for (const identity of identities) {
    try {
      const response = await sesRequest(
        config,
        "GET",
        `/v2/email/identities/${encodeURIComponent(identity)}`,
        null,
        sendFetch,
      );
      if (response.VerifiedForSendingStatus === true) return;
    } catch (e) {
      if (!(e instanceof SesFailure) || e.code !== "NotFoundException") throw e;
    }
  }
  throw new SesFailure("dead", "sender_identity_not_verified");
}


async function verifySesEventDestination(
  config: SesConfig, name: string, policy: string, topicArn: string, sendFetch: typeof fetch,
  restrictTrackingDestinations = false,
) {
  const required = [
    "SEND",
    "DELIVERY",
    "BOUNCE",
    "COMPLAINT",
    "REJECT",
    "RENDERING_FAILURE",
    "DELIVERY_DELAY",
  ];
  if (!/^[A-Za-z0-9_-]{1,64}$/.test(name)) {
    throw new SesFailure("dead", "configuration_set_missing");
  }
  const response = await sesRequest(
    config,
    "GET",
    `/v2/email/configuration-sets/${name}/event-destinations`,
    null,
    sendFetch,
  );
  const enabled = (response.EventDestinations ?? []).filter((d: any) =>
    d.Enabled === true
  );
  const all = enabled.flatMap((d: any) => d.MatchingEventTypes ?? []);
  if (restrictTrackingDestinations && enabled.some((d: any) =>
    d.SnsDestination?.TopicArn !== topicArn &&
    (d.MatchingEventTypes ?? []).some((event: string) => event === "OPEN" || event === "CLICK")
  )) throw new SesFailure("dead", "unsafe_tracking_configuration");
  if (
    (policy === "disabled" &&
      (all.includes("OPEN") || all.includes("CLICK"))) ||
    (policy === "open" && all.includes("CLICK"))
  ) throw new SesFailure("dead", "unsafe_tracking_configuration");
  const routed = enabled.filter((d: any) =>
    d.SnsDestination?.TopicArn === topicArn
  ).flatMap((d: any) => d.MatchingEventTypes ?? []);
  if (
    !required.every((type) => routed.includes(type)) ||
    (policy !== "disabled" && !routed.includes("OPEN")) ||
    (policy === "engagement" && !routed.includes("CLICK"))
  ) throw new SesFailure("dead", "feedback_destination_missing");

}

export async function verifySesNewsletterConfiguration(
  config: SesConfig, message: PreparedEmail, topicArn: string,
  sendFetch: typeof fetch = fetch,
  resolveTxt = (name: string) => Deno.resolveDns(name, "TXT"),
  trackingPolicy: "disabled" | "open" | "engagement" = "disabled",
) {
  const set = trackingPolicy === "engagement" ? config.newsletterEngagementSet
    : trackingPolicy === "open" ? config.newsletterOpenSet : config.newsletterSet;
  if (!set || !message.newsletter ||
      !/^arn:aws:sns:[a-z0-9-]+:\d{12}:[A-Za-z0-9_-]+$/.test(topicArn)) {
    throw new SesFailure("dead", "newsletter_configuration_missing");
  }
  await verifySesEventDestination(config, set, trackingPolicy, topicArn, sendFetch, true);
  await verifySesDomainIdentity(config, message.from,
    message.newsletter.customSender ? message.newsletter.senderChallenge ?? "" : null,
    sendFetch, resolveTxt);
}

export async function verifySesOrganizerOrderConfiguration(
  config: SesConfig, message: PreparedEmail, topicArn: string,
  sendFetch: typeof fetch = fetch,
  resolveTxt = (name: string) => Deno.resolveDns(name, "TXT"),
) {
  if (!config.organizerOrderSet || !message.organizerOrderSender ||
      [config.securitySet, config.transactionalSet, config.engagementSet, config.newsletterSet].includes(config.organizerOrderSet) ||
      !/^arn:aws:sns:[a-z0-9-]+:\d{12}:[A-Za-z0-9_-]+$/.test(topicArn)) {
    throw new SesFailure("dead", "organizer_order_configuration_missing");
  }
  await verifySesEventDestination(config, config.organizerOrderSet, "disabled", topicArn, sendFetch);
  await verifySesDomainIdentity(config, message.from, message.organizerOrderSender.challenge, sendFetch, resolveTxt);
}

async function verifySesDomainIdentity(
  config: SesConfig, from: string, challenge: string | null, sendFetch: typeof fetch,
  resolveTxt: (name: string) => Promise<string[][]>,
) {
  const domain = from.split("@")[1];
  if (challenge !== null && !await organizerSenderDnsMatches(domain, challenge, resolveTxt)) {
    throw new SesFailure("dead", "organizer_sender_dns_unverified");
  }
  const response = await sesRequest(config, "GET", `/v2/email/identities/${encodeURIComponent(domain)}`, null, sendFetch);
  if (!sesDomainCanSend(response) ||
      (challenge !== null && !isFestappOrganizerSesIdentity(response))) {
    throw new SesFailure("dead", "organizer_sender_identity_not_verified");
  }
}

export const organizerSesIdentityTag = {
  Key: "FestappPurpose",
  Value: "organizer-email",
};

export function isFestappOrganizerSesIdentity(response: Record<string, unknown>) {
  return Array.isArray(response.Tags) && response.Tags.some((tag) =>
    tag?.Key === organizerSesIdentityTag.Key && tag?.Value === organizerSesIdentityTag.Value
  );
}

export async function organizerSenderDnsMatches(
  domain: string,
  challenge: string,
  resolveTxt = (name: string) => Deno.resolveDns(name, "TXT"),
) {
  try {
    const records = await resolveTxt(`_festapp-newsletter.${domain}`);
    return records.some((parts) => parts.join("") === challenge);
  } catch (error) {
    if (error instanceof Deno.errors.NotFound) return false;
    throw error;
  }
}

export function sesDomainCanSend(response: Record<string, any>) {
  return response.IdentityType === "DOMAIN" && response.VerifiedForSendingStatus === true &&
    response.DkimAttributes?.Status === "SUCCESS" &&
    response.DkimAttributes.SigningEnabled === true &&
    (!response.MailFromAttributes?.MailFromDomain ||
      response.MailFromAttributes.MailFromDomainStatus === "SUCCESS");
}
