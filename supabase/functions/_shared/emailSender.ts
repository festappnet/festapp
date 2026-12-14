import { isOrganizerOrderEmailKind, sameOrganizerOrderSender } from "./organizerOrderSender.ts";
import {
  sendSes,
  sesTransportBody,
  type SesConfig,
  SesFailure,
  sesRequest,
  verifySesAccount,
  verifySesConfiguration,
  verifySesNewsletterConfiguration,
  verifySesOrganizerOrderConfiguration,
} from "./sesProvider.ts";
import type { PreparedEmail } from "./emailDelivery.ts";
import { emailRpc } from "./emailQueueClient.ts";
import { openEmail } from "./emailPayload.ts";
export type EmailSenderDependencies = {
  rpc: (name: string, args?: Record<string, unknown>) => Promise<any>;
  open: (value: any) => Promise<PreparedEmail>;
  send: (
    message: PreparedEmail,
    tags: Record<string, string>,
    sensitive: boolean,
    engagement: boolean,
  ) => Promise<string>;
  config: SesConfig;
  verifyNewsletter?: (message: PreparedEmail, policy: "disabled" | "open" | "engagement") => Promise<void>;
  verifyOrganizerOrder?: (message: PreparedEmail) => Promise<void>;
};
export async function sendEmailAttempt(
  attemptId: string,
  token: string,
  d: EmailSenderDependencies,
) {
  // Atomic begin, validation and permit. No HTTP replay can cross this boundary twice.
  const begin = await d.rpc("begin_email_send", {
    p_attempt: attemptId,
    p_token: token,
  });
  if (begin.disposition !== "send") return begin;
  const row = begin.message;
  let providerId: string;
  let providerStarted = false;
  try {
    let message = await d.open(row.prepared);
    if (message.to !== row.recipient) {
      throw new Error("prepared_recipient_mismatch");
    }
    if (row.message_kind === "webmail") {
      const current = await d.rpc("get_webmail_render_context", {
        p_message: row.message_id, p_token: token,
      });
      if (!current || current.from !== message.from || !message.webmail ||
        JSON.stringify([current.to, current.cc]) !== JSON.stringify([message.webmail.to, message.webmail.cc])) {
        throw new Error("webmail_sender_scope_mismatch");
      }
    }
    const digest = row.message_kind === "webmail_unread_digest";
    const candidate = message.organizerOrderSender;
    if (digest && !candidate) throw new Error("webmail_digest_sender_required");
    let senderResolution: "organizer" | "platform_fallback" | null = null;
    if (candidate) {
      if (!digest && !isOrganizerOrderEmailKind(row.message_kind)) throw new Error("invalid_organizer_order_sender");
      const active = await d.rpc("get_organizer_order_email_sender", {
        p_message: row.message_id, p_token: token,
      });
      const keepPlatform = active?.priorResolution === "platform_fallback";
      try {
        if (keepPlatform || !sameOrganizerOrderSender(candidate, active?.sender ?? null) || !d.verifyOrganizerOrder) {
          throw new SesFailure("dead", "organizer_order_sender_unavailable");
        }
        await d.verifyOrganizerOrder(message);
        senderResolution = "organizer";
      } catch (error) {
        if (digest || (!keepPlatform && row.attempt_count !== 1)) throw error;
        message = { ...message, organizerOrderSender: undefined, from: candidate.platformFrom };
        senderResolution = "platform_fallback";
      }
    }
    const sensitive = row.tracking_policy === "disabled";
    sesTransportBody(
      message,
      d.config,
      {
        message_id: row.message_id,
        attempt_id: attemptId,
        message_kind: row.message_kind,
      },
      sensitive,
      row.tracking_policy === "engagement",
    );
    if (row.message_kind === "newsletter") {
      if (!d.verifyNewsletter) throw new SesFailure("dead", "newsletter_configuration_missing");
      await d.verifyNewsletter(message, sensitive ? "disabled" : row.tracking_policy === "engagement" ? "engagement" : "open");
    }
    if (senderResolution && !await d.rpc("record_organizer_order_sender_attempt", {
      p_attempt: attemptId, p_token: token,
      p_address: message.from.match(/<([^<>]+)>$/)?.[1] ?? message.from,
      p_resolution: senderResolution,
    })) throw new Error("organizer_sender_audit_unavailable");
    providerStarted = true;
    providerId = await d.send(
      message,
      {
        message_id: row.message_id,
        attempt_id: attemptId,
        message_kind: row.message_kind,
        ...(row.organization == null
          ? {}
          : { organization_id: String(row.organization) }),
      },
      sensitive,
      row.tracking_policy === "engagement",
    );
  } catch (e) {
    const outcome = !providerStarted
      ? "dead"
      : e instanceof SesFailure
      ? e.outcome
      : "unknown";
    await d.rpc("finish_email_attempt", {
      p_attempt: attemptId,
      p_token: token,
      p_outcome: outcome,
      p_error: !providerStarted
        ? row.message_kind === "newsletter" && e instanceof SesFailure ? e.code : "prepared_payload_invalid"
        : e instanceof SesFailure
        ? e.code
        : "sender_ambiguous",
    });
    return { disposition: outcome };
  }
  // Persistence failure after acceptance must never pass through a send-retry catch.
  await d.rpc("finish_email_attempt", {
    p_attempt: attemptId,
    p_token: token,
    p_outcome: "accepted",
    p_provider_id: providerId,
  });
  return { disposition: "accepted" };
}

/** Used only inside process-email-queue after its machine proof is verified. */
export function createEmailSender() {
  const config: SesConfig = {
    region: Deno.env.get("EMAIL_SES_REGION") ?? "",
    accessKey: Deno.env.get("EMAIL_SES_ACCESS_KEY_ID") ?? "",
    secretKey: Deno.env.get("EMAIL_SES_SECRET_ACCESS_KEY") ?? "",
    sessionToken: Deno.env.get("EMAIL_SES_SESSION_TOKEN"),
    sender: Deno.env.get("DEFAULT_EMAIL") ?? "",
    transactionalSet: Deno.env.get("EMAIL_SES_TRANSACTIONAL_SET") ?? "",
    securitySet: Deno.env.get("EMAIL_SES_SECURITY_SET") ?? "",
    engagementSet: Deno.env.get("EMAIL_SES_ENGAGEMENT_SET"),
    organizerOrderSet: Deno.env.get("EMAIL_SES_ORGANIZER_ORDER_SET"),
    newsletterSet: Deno.env.get("EMAIL_SES_NEWSLETTER_SET"),
    newsletterOpenSet: Deno.env.get("EMAIL_SES_NEWSLETTER_OPEN_SET"),
    newsletterEngagementSet: Deno.env.get("EMAIL_SES_NEWSLETTER_ENGAGEMENT_SET"),
    newsletterSender: Deno.env.get("EMAIL_SES_NEWSLETTER_FROM"),
    maxBytes: Number(Deno.env.get("EMAIL_MAX_BYTES") ?? "30000000"),
  };
  return {
    async refreshQuota() {
      try {
        if (!await emailRpc("reserve_email_quota_refresh")) return;
        const accountId = await verifySesAccount(
          config,
          Deno.env.get("EMAIL_SES_ACCOUNT_ID") ?? "",
        );
        await verifySesConfiguration(
          config,
          Deno.env.get("EMAIL_SNS_TOPIC_ARN") ?? "",
        );
        const account = await sesRequest(
          config,
          "GET",
          "/v2/email/account",
          null,
        );
        if (
          account.SendingEnabled !== true ||
          account.ProductionAccessEnabled !== true
        ) {
          throw new Error("ses_account_not_ready");
        }
        await emailRpc("refresh_email_quota", {
          p_account: accountId,
          p_region: config.region,
          p_rate: account.SendQuota?.MaxSendRate,
          p_daily: account.SendQuota?.Max24HourSend,
          p_used: account.SendQuota?.SentLast24Hours,
        });
      } catch (error) {
        await emailRpc("invalidate_email_quota", {
          p_reason: "ses_preflight_failed",
        });
        throw error;
      }
    },
    async send(row: { attempt_id: string; lease_token: string }) {
      await sendEmailAttempt(row.attempt_id, row.lease_token, {
        rpc: emailRpc,
        open: openEmail,
        config,
        verifyOrganizerOrder: (message) => verifySesOrganizerOrderConfiguration(
          config, message, Deno.env.get("EMAIL_SNS_TOPIC_ARN") ?? "",
        ),
        verifyNewsletter: (message, policy) => verifySesNewsletterConfiguration(
          config, message, Deno.env.get("EMAIL_SNS_TOPIC_ARN") ?? "", undefined, undefined, policy,
        ),
        send: (message, tags, sensitive, engagement) =>
          sendSes(message, config, tags, sensitive, fetch, engagement),
      });
    },
  };
}
