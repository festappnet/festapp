import type { RegisteredEmailValues } from "../_shared/emailVariables.ts";
import { emailRpc, prepareAccountEmail } from "../_shared/emailQueueClient.ts";
import { EmailTemplateNotFoundError } from "../_shared/emailDelivery.ts";
import { translatePlatformLinks } from "../_shared/translatePlatformLinks.ts";
import { supabaseAdmin } from "../_shared/supabaseUtil.ts";
const _DEFAULT_EMAIL = Deno.env.get("DEFAULT_EMAIL")!;
const _ALLOWED_ORIGINS = new Set(
  (Deno.env.get("FESTAPP_ALLOWED_WEB_ORIGINS") ?? "")
    .split(",").map((value) => value.trim()).filter(Boolean),
);

const corsHeaders = (origin: string | null) => ({
  ...(origin && _ALLOWED_ORIGINS.has(origin)
    ? { "Access-Control-Allow-Origin": origin }
    : {}),
  "Vary": "Origin",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Access-Control-Allow-Headers":
    "authorization, x-client-info, apikey, content-type",
});

const json = (origin: string | null, status = 200) =>
  new Response(
    JSON.stringify({ accepted: true }),
    {
      status,
      headers: { ...corsHeaders(origin), "Content-Type": "application/json" },
    },
  );

async function sha256(value: string): Promise<string> {
  const digest = await crypto.subtle.digest(
    "SHA-256",
    new TextEncoder().encode(value),
  );
  return [...new Uint8Array(digest)].map((byte) =>
    byte.toString(16).padStart(2, "0")
  ).join("");
}

async function consumeLimit(
  key: string,
  family: "reset.source" | "reset.account",
): Promise<boolean> {
  const { data, error } = await supabaseAdmin.rpc(
    "consume_auth_abuse_v1",
    {
      p_key_hash: await sha256(key),
      p_family: family,
    },
  );
  if (error || typeof data !== "boolean") {
    throw error ?? new Error("rate_limit_unavailable");
  }
  return data;
}

Deno.serve(async (req) => {
  const origin = req.headers.get("origin");
  if (origin && !_ALLOWED_ORIGINS.has(origin)) return json(null, 403);
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders(origin) });
  }
  if (req.method !== "POST") return json(origin, 405);

  let reqData: Record<string, unknown>;
  try {
    reqData = await req.json();
  } catch {
    return json(origin, 400);
  }
  const userEmail = typeof reqData.email === "string"
    ? reqData.email.trim().toLowerCase()
    : "";
  const organizationId = Number(reqData.organization);
  if (
    !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(userEmail) ||
    !Number.isSafeInteger(organizationId) || organizationId <= 0
  ) return json(origin);

  // Only opt into an ingress-owned, stripped header after runtime verification.
  // Without it the shared source bucket fails closed instead of trusting XFF.
  const trustedHeader = Deno.env.get("FESTAPP_TRUSTED_IP_HEADER");
  const sourceAddress = trustedHeader
    ? req.headers.get(trustedHeader) ?? "unknown"
    : "unknown";
  const recoverLostPasskey = reqData.recovery === "lost_passkey";
  let userId: string;
  let storedEmail: string;
  try {
    const sourceAllowed = await consumeLimit(
      `source:${sourceAddress}`,
      "reset.source",
    );
    if (!sourceAllowed) return json(origin);
    const { data: target, error } = await supabaseAdmin.rpc(
      "resolve_password_reset_account_v1",
      { p_organization: organizationId, p_email: userEmail },
    );
    if (error || typeof target?.quotaEmail !== "string") {
      throw new Error("account_lookup_unavailable");
    }
    const accountAllowed = await consumeLimit(
      `account:${organizationId}:${target.quotaEmail}`,
      "reset.account",
    );
    if (!accountAllowed || typeof target.email !== "string") {
      return json(origin);
    }
    if (recoverLostPasskey) {
      const { data: passkeyPath, error: passkeyError } = await supabaseAdmin.rpc(
        "request_access_passkey_recovery_v1",
        { p_organization: organizationId, p_email: target.email },
      );
      if (passkeyError || typeof passkeyPath !== "boolean") {
        console.error("Access recovery routing unavailable");
        return json(origin);
      }
      if (passkeyPath) return json(origin);
    }
    if (typeof target.userId !== "string") return json(origin);
    userId = target.userId;
    storedEmail = target.email;
  } catch {
    console.error("Password reset account policy unavailable");
    return json(origin, 503);
  }

  const orgData = await supabaseAdmin
    .from("organizations")
    .select("data")
    .eq("id", organizationId)
    .single();

  if (orgData.error || !orgData.data) {
    console.error("Organization data not found.");
    return json(origin);
  }

  const orgConfig = orgData.data.data;
  const appName = orgConfig.APP_NAME || "DefaultAppName";
  const defaultUrl = orgConfig.DEFAULT_URL;
  const platforms = orgConfig.PLATFORMS || [];
  const defaultLang = orgConfig.DEFAULT_LANGUAGE || "en";
  try {
    const parsedDefaultUrl = new URL(defaultUrl);
    if (
      parsedDefaultUrl.protocol !== "https:" || parsedDefaultUrl.username ||
      parsedDefaultUrl.password
    ) {
      throw new Error("invalid reset origin");
    }
  } catch (error) {
    console.error("Organization password reset origin is invalid", error);
    return json(origin);
  }

  // Generate platform links HTML
  const platformLinksHtml = translatePlatformLinks(platforms, defaultLang);

  const { data: deliveryEmail, error: deliveryEmailError } = await supabaseAdmin
    .rpc("get_user_delivery_email", { p_user: userId });
  if (deliveryEmailError || !deliveryEmail) {
    console.error(
      "Password reset delivery address unavailable",
      deliveryEmailError,
    );
    return json(origin);
  }
  const token = crypto.randomUUID();

  const context = { organization: organizationId };

  const resetLink = `${defaultUrl}/resetPassword?token=${token}`;

  // Prepare substitutions
  const subs = {
    email: storedEmail,
    resetLink,
    platformLinks: platformLinksHtml,
    appName: appName,
  } satisfies RegisteredEmailValues;

  try {
    const emailInput = {
      to: deliveryEmail,
      recipientUser: userId,
      templateCode: "RESET_PASSWORD",
      context,
      substitutions: subs,
      from: `${appName} | Festapp <${_DEFAULT_EMAIL}>`,
    };
    const snapshot = await prepareAccountEmail(emailInput);
    await emailRpc("enqueue_account_email", {
      p_operation: "reset_token",
      p_domain: { user_id: userId, token },
      p_context: context,
      p_recipient: deliveryEmail,
      ...snapshot,
      p_dedupe: `reset:${userId}:${
        reqData.requestId ?? Math.floor(Date.now() / 300000)
      }`,
      p_code: "RESET_PASSWORD",
      p_expires: new Date(Date.now() + 3600000).toISOString(),
    });
  } catch (error) {
    if (error instanceof EmailTemplateNotFoundError) {
      console.error("Password reset template not found");
      return json(origin);
    }
    console.error("Password reset delivery failed", error);
    return json(origin);
  }

  return json(origin);
});
