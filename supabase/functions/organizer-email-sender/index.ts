import { createUserClient, supabaseAdmin } from "../_shared/supabaseUtil.ts";
import { provisionOrganizerEmailSender } from "./provision.ts";

const headers = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers":
    "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Cache-Control": "no-store",
};
const json = (body: unknown, status = 200) =>
  Response.json(body, { status, headers });

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { headers });
  if (req.method !== "POST") return json({ code: "method_not_allowed" }, 405);
  const authorization = req.headers.get("Authorization");
  if (!authorization?.startsWith("Bearer ")) {
    return json({ code: "authentication_required" }, 401);
  }
  let body: Record<string, unknown>;
  try {
    // The operation accepts only a unit ID and the existing sender UUID.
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
    const result = await provisionOrganizerEmailSender(
      sender.address.split("@")[1],
      sender.dnsValue,
      {
        region: Deno.env.get("EMAIL_SES_REGION") ?? "",
        accessKey: Deno.env.get("EMAIL_SES_PROVISIONER_ACCESS_KEY_ID") ?? "",
        secretKey: Deno.env.get("EMAIL_SES_PROVISIONER_SECRET_ACCESS_KEY") ??
          "",
        sessionToken: Deno.env.get("EMAIL_SES_PROVISIONER_SESSION_TOKEN"),
      },
      Deno.env.get("EMAIL_SES_ACCOUNT_ID") ?? "",
    );
    if ("records" in result) {
      const args = { p_sender: sender.id, p_challenge: sender.dnsValue };
      const staged = await supabaseAdmin.rpc(
        "stage_organizer_email_sender_dkim",
        {
          ...args,
          p_records: result.records,
        },
      );
      if (staged.error || !staged.data) {
        return json({ code: "provisioning_unavailable" }, 503);
      }
      if (result.status === "verified") {
        const verified = await supabaseAdmin.rpc(
          "verify_organizer_email_sender",
          args,
        );
        if (verified.error?.code === "PT409") {
          return json({ status: "domain_in_use" });
        }
        if (verified.error || !verified.data) {
          return json({ code: "provisioning_unavailable" }, 503);
        }
      }
    }
    return json({ status: result.status });
  } catch {
    return json({ code: "provisioning_unavailable" }, 503);
  }
});
