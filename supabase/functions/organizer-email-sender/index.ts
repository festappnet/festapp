import { authorizeRequest, AuthError } from "../_shared/auth.ts";
import { createUserClient, supabaseAdmin } from "../_shared/supabaseUtil.ts";
import { organizerGatewayPolicyName, provisionOrganizerEmailSender } from "./provision.ts";

const headers = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers":
    "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Cache-Control": "no-store",
};
const json = (body: unknown, status = 200) =>
  Response.json(body, { status, headers });

async function checkSender(id: string, domain: string, challenge: string) {
  const result = await provisionOrganizerEmailSender(
    domain,
    challenge,
    {
      region: Deno.env.get("EMAIL_SES_REGION") ?? "",
      accessKey: Deno.env.get("EMAIL_SES_PROVISIONER_ACCESS_KEY_ID") ?? "",
      secretKey: Deno.env.get("EMAIL_SES_PROVISIONER_SECRET_ACCESS_KEY") ?? "",
      sessionToken: Deno.env.get("EMAIL_SES_PROVISIONER_SESSION_TOKEN"),
    },
    Deno.env.get("EMAIL_SES_ACCOUNT_ID") ?? "",
  );
  if (!("records" in result)) return result.status;

  const args = { p_sender: id, p_challenge: challenge };
  const staged = await supabaseAdmin.rpc("stage_organizer_email_sender_dkim", {
    ...args,
    p_records: result.records,
  });
  if (staged.error) throw staged.error;
  if (!staged.data) return "inactive";
  if (result.status !== "verified") return result.status;

  const verified = await supabaseAdmin.rpc("verify_organizer_email_sender", {
    ...args,
    p_policy_name: organizerGatewayPolicyName,
  });
  if (verified.error?.code === "PT409") return "domain_in_use";
  if (verified.error) throw verified.error;
  return verified.data ? "verified" : "inactive";
}

async function recoverPendingSenders(requestSecret: string) {
  try {
    await authorizeRequest({ requestSecret });
    const { data, error } = await supabaseAdmin.rpc("claim_organizer_sender_dns_checks");
    if (error || !Array.isArray(data)) throw new Error("dns_claim_failed");

    const checks = await Promise.allSettled(data.map((sender) =>
      checkSender(sender.id, sender.domain, sender.challenge)
    ));
    const verified = checks.filter((check) =>
      check.status === "fulfilled" && check.value === "verified"
    ).length;
    const failed = checks.filter((check) => check.status === "rejected").length;
    return json({ checked: checks.length, verified, failed }, failed ? 503 : 200);
  } catch (error) {
    return json({ code: "provisioning_unavailable" }, error instanceof AuthError ? error.status : 503);
  }
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { headers });
  if (req.method !== "POST") return json({ code: "method_not_allowed" }, 405);
  const authorization = req.headers.get("Authorization");
  let body: Record<string, unknown>;
  try {
    // A user check accepts a unit ID and sender UUID. Cron supplies only its proof.
    const reader = req.body?.pipeThrough(new TextDecoderStream()).getReader();
    let raw = "";
    if (!reader) throw new Error();
    for (;;) {
      const row = await reader.read();
      if (row.done) break;
      raw += row.value;
      if (raw.length > 256) {
        await reader.cancel();
        throw new Error();
      }
    }
    body = JSON.parse(raw);
  } catch {
    return json({ code: "invalid_input" }, 400);
  }
  if (body && typeof body.requestSecret === "string" && Object.keys(body).length === 1) {
    return recoverPendingSenders(body.requestSecret);
  }
  if (!authorization?.startsWith("Bearer ")) {
    return json({ code: "authentication_required" }, 401);
  }
  if (
    !body || typeof body !== "object" || typeof body.unitId !== "number" ||
    !Number.isSafeInteger(body.unitId) || body.unitId <= 0 ||
    typeof body.senderId !== "string" ||
    !/^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/.test(body.senderId)
  ) {
    return json({ code: "invalid_input" }, 400);
  }

  try {
    const { data: settings, error } = await createUserClient(authorization).rpc(
      "manage_organizer_email_senders",
      { p_unit: body.unitId, p_action: "list" },
    );
    if (error || settings?.verified !== true) {
      if (error && !["PT403", "PGRST301", "42501"].includes(error.code)) {
        return json({ code: "provisioning_unavailable" }, 503);
      }
      return json({ code: "organizer_email_verification_required" }, 403);
    }
    const sender = settings.senders.find((entry: { id: string }) =>
      entry.id === body.senderId
    );
    if (!sender) return json({ code: "organizer_email_sender_missing" }, 404);
    const status = await checkSender(sender.id, sender.address.split("@")[1], sender.dnsValue);
    if (status === "inactive") return json({ code: "provisioning_unavailable" }, 503);
    return json({ status });
  } catch {
    return json({ code: "provisioning_unavailable" }, 503);
  }
});
