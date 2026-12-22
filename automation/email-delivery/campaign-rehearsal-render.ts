// The Deno subprocess has no network permission. Its only provider is the
// in-memory sink below, through the same SES serialization as the worker.
import { type PreparedEmail } from "../../supabase/functions/_shared/emailDelivery.ts";
import { renderQueuedEmail } from "../../supabase/functions/_shared/emailRenderer.ts";
import {
  openEmail,
  sealEmail,
} from "../../supabase/functions/_shared/emailPayload.ts";
import { sendSes } from "../../supabase/functions/_shared/sesProvider.ts";

const input = JSON.parse(await new Response(Deno.stdin.readable).text());
const sender = "sender@example.invalid";
Deno.env.set("DEFAULT_EMAIL", sender);
Deno.env.set(
  "NEWSLETTER_UNSUBSCRIBE_URL",
  "https://example.invalid/newsletter-unsubscribe",
);
Deno.env.delete("EMAIL_SES_NEWSLETTER_OPEN_SET");
Deno.env.delete("EMAIL_SES_NEWSLETTER_ENGAGEMENT_SET");
Deno.env.set("EMAIL_PAYLOAD_KEY", btoa("b".repeat(32)));

if (input.action === "seal") {
  console.log(JSON.stringify(await sealEmail(input.draft)));
} else if (input.action === "prepare") {
  const contextRpc = input.row.message_kind === "newsletter"
    ? "get_newsletter_render_context"
    : "get_buyer_email_render_context";
  const snapshot = await renderQueuedEmail(input.row, async (name, args) => {
    if (
      name !== contextRpc ||
      args?.p_message !== input.row.message_id ||
      args?.p_token !== input.row.lease_token
    ) {
      throw new Error("rehearsal_render_scope");
    }
    return input.context;
  });
  console.log(
    JSON.stringify({
      prepared: await sealEmail(snapshot.prepared),
      postAction: snapshot.postAction,
    }),
  );
} else if (input.action === "send") {
  const prepared = await openEmail<PreparedEmail>(input.prepared);
  const newsletter = prepared.newsletter != null;
  let captured;
  const providerId = await sendSes(
    prepared,
    {
      sender,
      region: "eu-central-1",
      accessKey: "fixture",
      secretKey: "fixture",
      transactionalSet: "fixture-transactional",
      securitySet: "fixture-no-tracking",
      newsletterSender: sender,
      newsletterSet: "fixture-newsletter",
      maxBytes: 30_000_000,
    },
    newsletter ? { message_kind: "newsletter" } : {},
    true,
    async (_url, init) => {
      if (captured) throw new Error("duplicate_sink_send");
      captured = JSON.parse(String(init?.body));
      return Response.json({
        MessageId: `campaign-fixture-${crypto.randomUUID()}`,
      });
    },
  );
  console.log(JSON.stringify({ providerId, captured }));
} else {
  throw new Error("unsupported rehearsal action");
}
