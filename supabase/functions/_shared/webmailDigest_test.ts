import { assert, assertEquals, assertThrows } from "jsr:@std/assert@1";
import { renderWebmailDigest } from "./webmailDelivery.ts";
import { escapeEmailHtml } from "./emailActionLink.ts";
import { sesBody } from "./sesProvider.ts";
import { sendEmailAttempt } from "./emailSender.ts";

const sender = {
  id: crypto.randomUUID(), address: "info@example.invalid", challenge: "a".repeat(48),
  verifiedAt: "2026-12-10T01:00:00Z", organizerRevision: 3,
};
const data = {
  ageHours: 48, intervalHours: 24, origin: "https://mail.example.invalid",
  boxes: Array.from({ length: 14 }, (_, i) => ({
    id: crypto.randomUUID(), address: `test${i}@example.invalid`, count: i + 1,
  })),
};
const config = {
  sender: "generic@example.invalid", region: "eu-west-1", accessKey: "", secretKey: "",
  organizerOrderSet: "organizer", transactionalSet: "standard", securitySet: "security", maxBytes: 100000,
};
const message = renderWebmailDigest(data, 123, "reader@example.invalid", sender, escapeEmailHtml);
const tags = { message_kind: "webmail_unread_digest" };

Deno.test("digest is bounded, single recipient, verified sender, no tracking, no auto replies", () => {
  assertEquals(message.html.match(/<li>/g)?.length, 12);
  assert(message.html.includes("organization=123&amp;mailbox="));
  assert(!message.html.includes(data.boxes[12].address));
  const body = sesBody(message, config, tags, true);
  assertEquals(body.Destination, { ToAddresses: [message.to] });
  assertEquals(body.FromEmailAddress, sender.address);
  assertEquals(body.ConfigurationSetName, "organizer");
  assertEquals(body.Content.Simple.Headers?.[0], { Name: "Auto-Submitted", Value: "auto-generated" });
  assertThrows(() => sesBody({ ...message, organizerOrderSender: undefined }, config, tags, true));
  assertThrows(() => sesBody(message, config, tags, false));
  assertThrows(() => renderWebmailDigest({ ...data, origin: "http://bad.invalid" }, 123, message.to, sender, escapeEmailHtml));
});

Deno.test("digest never falls back to platform when the verified sender changes", async () => {
  let sent = false;
  let outcome: unknown;
  await sendEmailAttempt("attempt", "token", {
    config,
    rpc: async (name, args) => {
      if (name === "begin_email_send") return {
        disposition: "send", message: { ...tags, message_id: "id", recipient: message.to, tracking_policy: "disabled", attempt_count: 1 },
      };
      if (name === "get_organizer_order_email_sender") return { sender: null };
      if (name === "finish_email_attempt") outcome = args?.p_outcome;
      return true;
    },
    open: async () => message,
    send: async () => { sent = true; return "unexpected"; },
  });
  assertEquals(sent, false);
  assertEquals(outcome, "dead");
});
