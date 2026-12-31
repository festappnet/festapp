import compositionContract from "../../../packages/festapp_contracts/email-composition-blocks.json" with { type: "json" };
import { newsletterPresets, normalizeComposition } from "./emailCompositionBlocks.ts";
import { normalizeBuyerDraft, renderBuyerEmail } from "./buyerEmail.ts";

import { renderWebmail } from "./webmailDelivery.ts";
import { assert, assertEquals, assertMatch, assertRejects, assertThrows } from "jsr:@std/assert@1";
import {
  sendSes,
  sesBody,
  sesTransportBody,
  type SesConfig,
  SesFailure,
  sesRequest,
  verifySesAccount,
  verifySesNewsletterConfiguration,
} from "./sesProvider.ts";
import { sendEmailAttempt } from "./emailSender.ts";
import { normalizeSesEvents } from "../email-provider-events/events.ts";
import { openEmail, sealEmail } from "./emailPayload.ts";
import { drainEmails } from "./emailDispatcher.ts";
import { renderEmail } from "./emailDelivery.ts";
import { normalizeNewsletterDraft, renderNewsletter, renderNewsletterTemplatePreviews } from "./newsletterEmail.ts";
import { paymentQrEmailHtml } from "./emailContentCompletion.ts";
import type { Tone } from "./communicationTone.ts";
const config: SesConfig = {
  region: "eu-central-1",
  accessKey: "fixture",
  secretKey: "fixture-only",
  sender: "sender@example.invalid",
  securitySet: "security-fixture",
  transactionalSet: "transaction-fixture",
  maxBytes: 30000000,
};
const prepared = {
  from: config.sender,
  to: "recipient@example.invalid",
  subject: "Fixture",
  html: "<p>Fixture</p>",
  replyTo: "reply@example.invalid",
  attachments: Array.from(
    { length: 4 },
    (_, i) => ({
      filename: `ticket-${i}.pdf`,
      content: "AQID",
      contentType: "application/pdf",
      encoding: "base64" as const,
    }),
  ),
};
Deno.test("SES preserves all attachments, Reply-To, config and correlation", () => {
  const body = sesBody(prepared, config, { attempt_id: "fixture" }, false);
  assertEquals(body.Content.Simple.Attachments.length, 4);
  assertEquals(body.ReplyToAddresses, [prepared.replyTo]);
  assertEquals(body.ConfigurationSetName, config.transactionalSet);
  assertEquals(
    sesBody(prepared, config, {}, true).ConfigurationSetName,
    config.securitySet,
  );
});
Deno.test("SES accepted needs MessageId; ambiguous network and response never retry", async () => {
  assertEquals(
    await sendSes(
      prepared,
      config,
      {},
      true,
      (() =>
        Promise.resolve(
          Response.json({ MessageId: "provider-fixture" }),
        )) as typeof fetch,
    ),
    "provider-fixture",
  );
  for (
    const stub of [
      () => Promise.reject(new Error("disconnect")),
      () => Promise.resolve(Response.json({})),
      () => Promise.resolve(new Response("", { status: 500 })),
    ]
  ) {
    const error = await assertRejects(
      () => sendSes(prepared, config, {}, true, stub as typeof fetch),
      SesFailure,
    );
    assertEquals(error.outcome, "unknown");
  }
  const throttle = await assertRejects(
    () =>
      sendSes(
        prepared,
        config,
        {},
        true,
        (() =>
          Promise.resolve(
            Response.json({ __type: "TooManyRequestsException" }, {
              status: 429,
            }),
          )) as typeof fetch,
      ),
    SesFailure,
  );
  assertEquals(throttle.outcome, "retry");
  const denied = await assertRejects(
    () =>
      sendSes(
        prepared,
        config,
        {},
        true,
        () =>
          Promise.resolve(Response.json({ __type: "AccessDeniedException" }, {
            status: 403,
          })),
      ),
    SesFailure,
  );
  assertEquals(denied.outcome, "dead");
  assertEquals(denied.code, "provider_access_denied");
  const serverError = await assertRejects(
    () =>
      sendSes(prepared, config, {}, true, () =>
        Promise.resolve(Response.json({ __type: "InternalFailure" }, {
          status: 500,
        }))),
    SesFailure,
  );
  assertEquals(serverError.outcome, "unknown");
  assertEquals(serverError.code, "provider_ambiguous_http_500");
});
Deno.test("sender replay cannot call provider twice; failed acceptance write never retries SES", async () => {
  let state = "preparing", sent = 0;
  const d = {
    config,
    open: () => Promise.resolve(prepared),
    send: () => {
      sent++;
      return Promise.resolve("provider-id");
    },
    rpc: (name: string) => {
      if (name === "begin_email_send") {
        if (state !== "preparing") {
          return Promise.resolve({
            disposition: "replay",
          });
        }
        state = "sending";
        return Promise.resolve({
          disposition: "send",
          message: {
            prepared: {},
            recipient: prepared.to,
            message_id: "m",
            message_kind: "order_tickets",
            organization: 1,
            tracking_policy: "disabled",
          },
        });
      }
      return Promise.reject(new Error("DB down after acceptance"));
    },
  };
  await assertRejects(() => sendEmailAttempt("a", "t", d));
  await sendEmailAttempt("a", "t", d);
  assertEquals(sent, 1);
});
Deno.test("SNS normalization strips click URL, tokens, IP and UA", () => {
  const events = normalizeSesEvents(
    {
      eventType: "Click",
      mail: {
        messageId: "ses-id",
        timestamp: "2026-10-03T10:00:00Z",
        destination: ["recipient@example.invalid"],
        tags: { attempt_id: ["00000000-0000-4000-8000-000000000001"] },
      },
      click: {
        timestamp: "2026-10-03T10:01:00Z",
        link: "https://example.invalid?token=secret",
        ipAddress: "1.1.1.1",
        userAgent: "fixture",
      },
    },
    "topic",
    "event",
  );
  assertEquals(events[0].type, "click");
  assert(!JSON.stringify(events).includes("secret"));
  assert(!JSON.stringify(events).includes("1.1.1.1"));
});
Deno.test("prepared payload is encrypted and authenticated", async () => {
  const before = Deno.env.get("EMAIL_PAYLOAD_KEY");
  Deno.env.set("EMAIL_PAYLOAD_KEY", btoa("a".repeat(32)));
  try {
    const encrypted = await sealEmail({ code: "private-code" });
    assert(!JSON.stringify(encrypted).includes("private-code"));
    assertEquals(await openEmail(encrypted), { code: "private-code" });
    encrypted.ciphertext = encrypted.ciphertext.slice(0, -4) + "AAAA";
    await assertRejects(() => openEmail(encrypted));
  } finally {
    if (before === undefined) Deno.env.delete("EMAIL_PAYLOAD_KEY");
    else Deno.env.set("EMAIL_PAYLOAD_KEY", before);
  }
});
Deno.test("worker reuses immutable preparation; sender uncertainty does not release for retry", async () => {
  let clock = 0, preparedCount = 0;
  const calls: string[] = [];
  const row = {
    message_id: "m",
    attempt_id: "a",
    lease_token: "t",
    prepared: { sealed: "existing" },
  };
  const result = await drainEmails({
    now: () => clock,
    rpc: (name) => {
      calls.push(name);
      return Promise.resolve(name === "claim_email" ? row : null);
    },
    prepare: () => {
      preparedCount++;
      throw new Error("must reuse");
    },
    seal: () => Promise.resolve({}),
    send: () => {
      clock = 40000;
      return Promise.reject(new Error("timeout"));
    },
  });
  assertEquals(result.claimed, 1);
  assertEquals(preparedCount, 0);
  assert(!calls.includes("finish_email_attempt"));
});

Deno.test("sender verifies actual credential account and signs STS independently", async () => {
  const stub: typeof fetch = async (url, init) => {
    assert(String(url).includes("sts.eu-central-1.amazonaws.com"));
    assert(
      String((init!.headers as Record<string, string>).authorization).includes(
        "/sts/aws4_request",
      ),
    );
    assertEquals(init!.body, "Action=GetCallerIdentity&Version=2011-06-15");
    return new Response(
      "<GetCallerIdentityResponse><Account>123456789012</Account></GetCallerIdentityResponse>",
    );
  };
  assertEquals(
    await verifySesAccount(config, "123456789012", stub),
    "123456789012",
  );
  const mismatch = await assertRejects(
    () => verifySesAccount(config, "999999999999", stub),
    SesFailure,
  );
  assertEquals(mismatch.code, "account_identity_mismatch");
});
Deno.test("click tracking requires explicit public-only allowlist; bearer URLs and auth are excluded", async () => {
  const { safeClickTracking } = await import("./emailTracking.ts");
  assert(
    safeClickTracking(
      '<a href="https://app.example.invalid/privacy">Privacy</a>',
      ["https://app.example.invalid"],
    ),
  );
  for (
    const href of [
      "https://app.example.invalid/?token=secret",
      "https://app.example.invalid/ticket/secret",
      "https://untrusted.example.invalid/",
      "mailto:user@example.invalid",
    ]
  ) {
    assert(
      !safeClickTracking(`<a href="${href}">link</a>`, [
        "https://app.example.invalid",
      ]),
    );
  }
  assert(
    !safeClickTracking("<a href=https://app.example.invalid/>link</a>", [
      "https://app.example.invalid",
    ]),
  );
  const withSet = { ...config, engagementSet: "engagement-fixture" };
  assertEquals(
    sesBody(prepared, withSet, {}, false, true).ConfigurationSetName,
    "engagement-fixture",
  );
  assertEquals(
    sesBody(prepared, withSet, {}, true, true).ConfigurationSetName,
    config.securitySet,
  );
});
Deno.test("SES preflight rejects missing feedback and any sensitive engagement destination", async () => {
  const { verifySesConfiguration } = await import("./sesProvider.ts");
  const topic = "arn:aws:sns:eu-central-1:123456789012:fixture";
  let unsafe = false, missing = false;
  const stub: typeof fetch = async (url) => {
    const target = String(url);
    if (target.includes("/identities/")) {
      return Response.json({ VerifiedForSendingStatus: true });
    }
    const sensitive = target.includes("/security-fixture/");
    return Response.json({
      EventDestinations: [{
        Enabled: true,
        SnsDestination: { TopicArn: missing ? "other-topic" : topic },
        MatchingEventTypes: [
          "SEND",
          "DELIVERY",
          "BOUNCE",
          "COMPLAINT",
          "REJECT",
          "RENDERING_FAILURE",
          "DELIVERY_DELAY",
          ...(!sensitive || unsafe ? ["OPEN"] : []),
        ],
      }],
    });
  };
  await verifySesConfiguration(config, topic, stub);
  unsafe = true;
  assertEquals(
    (await assertRejects(
      () => verifySesConfiguration(config, topic, stub),
      SesFailure,
    )).code,
    "unsafe_tracking_configuration",
  );
  unsafe = false;
  missing = true;
  assertEquals(
    (await assertRejects(
      () => verifySesConfiguration(config, topic, stub),
      SesFailure,
    )).code,
    "feedback_destination_missing",
  );
});
Deno.test("blocked preparation or stale quota does not create an empty continuation wake loop", async () => {
  const calls: string[] = [];
  await drainEmails({
    now: () => 1000,
    rpc: async (name) => {
      calls.push(name);
      return null;
    },
    prepare: async () => {
      throw new Error("unreachable");
    },
    seal: async () => ({}),
    send: async () => {},
  });
  assert(!calls.includes("wake_email_worker"));
});

Deno.test("sender rejects corrupt or mismatched frozen payload before provider call", async () => {
  for (const corrupt of [false, true]) {
    let sent = 0;
    const finishes: any[] = [];
    const result = await sendEmailAttempt("a", "t", {
      config,
      open: () =>
        corrupt
          ? Promise.reject(new Error("bad cipher"))
          : Promise.resolve(prepared),
      send: () => {
        sent++;
        return Promise.resolve("unexpected");
      },
      rpc: (name, args) => {
        if (name === "begin_email_send") {
          return Promise.resolve({
            disposition: "send",
            message: {
              prepared: {},
              recipient: "other@example.invalid",
              tracking_policy: "disabled",
            },
          });
        }
        finishes.push(args);
        return Promise.resolve({});
      },
    });
    assertEquals(sent, 0);
    assertEquals(result.disposition, "dead");
    assertEquals(finishes[0].p_error, "prepared_payload_invalid");
  }
});

Deno.test("SES signs an encoded email identity using the AWS double-escaped canonical path", async () => {
  const hex = (bytes: ArrayBuffer) =>
    Array.from(new Uint8Array(bytes), (b) => b.toString(16).padStart(2, "0"))
      .join("");
  const hash = async (text: string) =>
    hex(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(text)));
  const hmac = async (raw: Uint8Array<ArrayBuffer>, text: string) => {
    const key = await crypto.subtle.importKey(
      "raw",
      raw,
      { name: "HMAC", hash: "SHA-256" },
      false,
      ["sign"],
    );
    return new Uint8Array(
      await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(text)),
    );
  };
  const stub: typeof fetch = async (url, init) => {
    assertEquals(
      String(url),
      "https://email.eu-central-1.amazonaws.com/v2/email/identities/sender%40example.invalid",
    );
    const headers = init!.headers as Record<string, string>;
    const time = headers["x-amz-date"], date = time.slice(0, 8);
    const scope = `${date}/eu-central-1/ses/aws4_request`;
    const canonical = [
      "GET",
      "/v2/email/identities/sender%2540example.invalid",
      "",
      `content-type:application/json\nhost:email.eu-central-1.amazonaws.com\nx-amz-date:${time}\n`,
      "content-type;host;x-amz-date",
      await hash(""),
    ].join("\n");
    let key = await hmac(new TextEncoder().encode("AWS4fixture-only"), date);
    for (const part of ["eu-central-1", "ses", "aws4_request"]) {
      key = await hmac(key, part);
    }
    const signature = hex(
      (await hmac(
        key,
        ["AWS4-HMAC-SHA256", time, scope, await hash(canonical)].join("\n"),
      )).buffer,
    );
    assertEquals(
      headers.authorization,
      `AWS4-HMAC-SHA256 Credential=fixture/${scope}, SignedHeaders=content-type;host;x-amz-date, Signature=${signature}`,
    );
    return Response.json({ VerifiedForSendingStatus: true });
  };
  await sesRequest(
    config,
    "GET",
    "/v2/email/identities/sender%40example.invalid",
    null,
    stub,
  );
});

Deno.test("a preparation timeout keeps its permit until the renderer stops", async () => {
  let now = 0;
  let release!: (
    value: { prepared: unknown; postAction: Record<string, unknown> },
  ) => void;
  let claimed = false, finished = false;
  const work = new Promise<
    { prepared: unknown; postAction: Record<string, unknown> }
  >((resolve) => release = resolve);
  const drain = drainEmails({
    rpc: async (name) => {
      if (name === "claim_email") {
        if (claimed) return null;
        claimed = true;
        return {
          message_id: "fixture",
          attempt_id: "attempt",
          lease_token: "token",
          prepared: null,
        };
      }
      if (name === "finish_email_attempt") finished = true;
      return null;
    },
    prepare: () => { now = 6; return work; },
    seal: async (value) => value,
    send: async () => {
      throw Error("timed-out work must not send");
    },
    now: () => now,
  }, 5);
  await new Promise((resolve) => setTimeout(resolve, 15));
  assertEquals(
    finished,
    false,
    "live renderer still owns global preparation capacity",
  );
  release({ prepared: {}, postAction: {} });
  await drain;
  assertEquals(finished, true);
});
Deno.test("only explicit permanent address DSN statuses report an invalid recipient", () => {
  const event = {
    eventType: "Bounce",
    mail: {
      messageId: "fixture",
      destination: ["fixture@example.invalid"],
      timestamp: "2026-10-04T00:00:00Z",
    },
    bounce: {
      bounceType: "Permanent",
      timestamp: "2026-10-04T00:00:01Z",
      bouncedRecipients: [{
        emailAddress: "fixture@example.invalid",
        status: "5.1.1",
      }],
    },
  };
  assertEquals(
    normalizeSesEvents(event, "topic", "event")[0].invalid_recipient,
    true,
  );
  event.bounce.bouncedRecipients[0].status = "5.2.2";
  assertEquals(
    normalizeSesEvents(event, "topic", "event")[0].invalid_recipient,
    false,
    "mailbox full is not an invalid address",
  );
  event.bounce.bounceType = "Transient";
  event.bounce.bouncedRecipients[0].status = "5.1.1";
  assertEquals(
    normalizeSesEvents(event, "topic", "event")[0].invalid_recipient,
    false,
  );
});

Deno.test("legacy PDF and CID PNG snapshots roundtrip with backward compatible SES dispositions", async () => {
  Deno.env.set("EMAIL_PAYLOAD_KEY", btoa("k".repeat(32)));
  const legacy = await openEmail<typeof prepared>(await sealEmail(prepared));
  assertEquals(legacy, prepared);
  assert(sesBody(legacy, config, {}, false).Content.Simple.Attachments.every(a => a.ContentDisposition === "ATTACHMENT"));
  const inline = { ...prepared, html: '<img src="cid:qr-1@inline">', attachments: [
    { filename: "qr-1.png", content: "AQID", contentType: "image/png", encoding: "base64" as const,
      disposition: "INLINE" as const, contentId: "qr-1@inline" },
  ] };
  const restored = await openEmail<typeof inline>(await sealEmail(inline));
  assertEquals(restored, inline);
  const attachment = sesBody(restored, config, {}, false).Content.Simple.Attachments[0];
  assertEquals(attachment.ContentDisposition, "INLINE");
  assertEquals(attachment.ContentId, "qr-1@inline");
});

Deno.test("payment QR remains downloadable and only appears inline when enabled", async () => {
  const template = { id: 1, subject: "Order", html: "<p>Order instructions</p>" };
  const wrapper = { html: "<main>{{content}}</main>" };
  const render = (
    inline?: boolean,
    lang = "en",
    orderSymbol = "5W8H2U8I9W",
    tone?: Tone,
  ) => renderEmail({
    to: prepared.to,
    from: prepared.from,
    context: { organization: 1 },
    template,
    substitutions: { orderSymbol },
    paymentQr: inline === undefined
      ? undefined
      : { png: new Uint8Array(2048), lang, inline, tone },
  }, async () => ({ template, wrapper }));

  const full = await render(true);
  const parts = sesBody(full, config, {}, false).Content.Simple.Attachments;
  assertEquals(parts.map(part => part.ContentDisposition), ["ATTACHMENT", "INLINE"]);
  assertEquals(parts.map(part => part.FileName), [
    "qr-payment-5W8H2U8I9W.png",
    "qr-payment-5W8H2U8I9W.png",
  ]);
  assertEquals(parts[0].RawContent, parts[1].RawContent);
  assert(parts[1].ContentId && full.html.includes(`src="cid:${parts[1].ContentId}"`));
  assert(full.html.includes('alt="Bank transfer QR code"'));
  assertMatch(full.html, /Pay with the QR code.*Scan it in your mobile banking app\..*<img/);
  const inlineWithoutTone = paymentQrEmailHtml(true, "cid:payment-fixture");
  assertMatch(inlineWithoutTone, /Zaplaťte pomocí QR kódu.*src="cid:payment-fixture"/);
  assert(inlineWithoutTone.includes("border-radius:8px"));
  assertMatch(inlineWithoutTone, /<p align="center" style="margin:0;text-align:center"><img[^>]+display:inline-block/);

  const czech = await render(true, "cs");
  assertEquals(czech.attachments.map(part => part.filename), [
    "qr-platba-5W8H2U8I9W.png",
    "qr-platba-5W8H2U8I9W.png",
  ]);
  assertMatch(czech.html, /Zaplaťte pomocí QR kódu.*Naskenujte ho v aplikaci mobilního bankovnictví\..*<img/);

  const informal = await render(true, "cs", undefined, "informal");
  assertMatch(informal.html, /Zaplať pomocí QR kódu.*Naskenuj ho v aplikaci mobilního bankovnictví\..*<img/);
  assert(informal.html.includes("QR kód si můžeš stáhnout z přílohy."));
  const informalDownload = await render(false, "cs", undefined, "informal");
  assert(informalDownload.html.includes("Platební QR kód najdeš v příloze."));

  const downloadOnly = await render(false);
  assertEquals(downloadOnly.attachments, [full.attachments[0]]);
  assertMatch(downloadOnly.html, /The payment QR code is in the attachment\.<\/p><\/main>$/);
  assert(!downloadOnly.html.includes("<img"));
  assert(!full.html.includes("The payment QR code is in the attachment."));
  const invalidSymbol = await render(false, "cs", "../unsafe");
  assertEquals(invalidSymbol.attachments[0].filename, "qr-platba.png");
  assert(invalidSymbol.html.includes("Platební QR kód najdete v příloze."));

  const withoutQr = await render();
  assertEquals(withoutQr.attachments, []);
  assertEquals(withoutQr.html, "<main><p>Order instructions</p></main>");
});

Deno.test("newsletter preview, test and delivery use the inherited template renderer", async () => {
  const draft = normalizeNewsletterDraft({
    subject: "{{occasionTitle}}",
    body: "{{greeting}},\n<program> & {{occasionTitle}}\n\nDalší odstavec",
  })!;
  const context = {
    title: "Jazz & {{greeting}}", locale: "cs", tone: "formal",
    organizer: "Orchestr {{occasionTitle}}", from: config.sender, replyTo: config.sender,
    privacyUrls: ["https://example.invalid/privacy", "javascript:alert(1)"],
    wrapperHtml: '<main><img src="https://img.festapp.net/images/banner">' +
      '<div style="padding: 0 24px;">{{content}}</div></main>',
  };
  const preview = renderNewsletter(draft, context, "", null);
  const test = renderNewsletter(draft, context, prepared.to, null, true);
  const unsubscribe = "https://example.invalid/unsubscribe?token=abc";
  const sent = renderNewsletter(draft, context, prepared.to, unsubscribe);
  const ordinary = await renderEmail({
    context: { organization: 1 }, to: prepared.to,
    substitutions: { occasionTitle: context.title, greeting: "Dobrý den" },
  }, async () => ({
    wrapper: { html: context.wrapperHtml },
    template: {
      id: null, subject: draft.subject,
      html: '<p style="margin:0 0 12px;line-height:1.55">{{greeting}},<br>&lt;program&gt; &amp; {{occasionTitle}}</p>',
    },
  }));
  const wrappedContent = ordinary.html.match(/<p style="margin:0 0 12px;line-height:1.55">.*?<\/p>/)?.[0];
  assert(wrappedContent);
  assert(preview.html.includes(wrappedContent));
  assert(preview.html.includes('<main><img src="https://img.festapp.net/images/banner">'));
  assert(preview.html.includes("Orchestr {{occasionTitle}}"));
  assert(preview.html.includes('<meta name="color-scheme" content="light dark">'));
  assert(preview.html.includes("@media (prefers-color-scheme: dark)"));
  assert(preview.html.includes(".festapp-newsletter-link{color:#a1c8ee!important;}"));
  assertEquals(preview.subject, ordinary.subject);
  assertEquals(preview.subject, context.title);
  assertEquals(test.html, preview.html);
  assertEquals(test.subject, "[TEST] " + preview.subject);
  const unsubscribeStyle = 'class="festapp-newsletter-link" style="font-weight:600;text-decoration:underline;color:#1a4c86" data-festapp-dark-style="color:#a1c8ee"';
  assertEquals(sent.html, preview.html.replace(
    `<span ${unsubscribeStyle}>Odhlásit odběr</span>`,
    `<a ses:no-track href="${unsubscribe}" ${unsubscribeStyle}>Odhlásit odběr</a>`,
  ));
  assert(!preview.html.includes(">Newsletter<"));
  assert(preview.html.indexOf("Další odstavec") < preview.html.indexOf("Orchestr"));
  assertEquals(preview.text?.split("\n\n")[0], `Dobrý den,\n<program> & ${context.title}`);
  assertEquals(sent.text, preview.text + ": " + unsubscribe);
  assert(!sent.text?.includes("javascript:"));
  const legacyWrapper = [
    '<div style="font-family: Arial, sans-serif; font-size: 16px; max-width: 680px; margin: 0 auto;">',
    '&nbsp; &nbsp; <div style="text-align: center;">',
    '&nbsp; </div>',
    '&nbsp; &nbsp; <div style="margin-top: 10px; margin-bottom: 10px;">',
    '&nbsp; &nbsp; {{content}}',
    '&nbsp; </div>',
    '<div style="height:16px"></div>',
    '<span>Orchestr&nbsp;online</span>',
    '</div>',
  ].join("\n");
  const legacy = renderNewsletter(draft, {
    ...context,
    wrapperHtml: legacyWrapper,
  }, "", null);
  const legacyOrder = await renderEmail({
    context: { organization: 1 }, to: prepared.to, substitutions: {},
  }, async () => ({
    wrapper: { html: legacyWrapper },
    template: { id: null, subject: "Order", html: "<p>Confirmation</p>" },
  }));
  assert(legacyOrder.html.includes("padding: 0 24px;"));
  assert(!legacyOrder.html.includes("&nbsp; &nbsp;"));
  assert(legacy.html.includes("max-width: 680px; margin: 0 auto"));
  assert(legacy.html.includes("margin-top: 10px; margin-bottom: 10px; padding: 0 24px;"));
  assertEquals(preview.html.match(/padding: 0 24px;/g)?.length, 1);
  assert(legacy.html.includes('style="height:16px"'));
  assert(legacy.html.includes("Orchestr&nbsp;online"));
  assert(!legacy.html.includes("&nbsp; &nbsp;"));
  assert(!legacy.html.includes("text-align: center"));
  const broken = renderNewsletter(draft, { ...context, wrapperHtml: "<main></main>" }, prepared.to, unsubscribe);
  assert(broken.html.includes("Další odstavec") && broken.html.includes(unsubscribe));
  assert(broken.html.includes('style="padding: 0 24px;">'));
  const inherited = renderNewsletter(draft, { ...context, wrapperHtml: null }, prepared.to, unsubscribe);
  assertEquals(inherited.html, broken.html);
});

Deno.test("newsletter layout uses trusted uploaded images and an inert-preview action", () => {
  const opening = {
    subject: "Novinky pro {{occasionTitle}}",
    body: "Program v zahradě",
  };
  const assets = [
    { url: "https://img.festapp.net/images/concert-01.jpg", alt: "Scéna & publikum" },
    { url: "https://a.img.festapp.net/images/concert-02.jpg", alt: "" },
  ];
  const action = { label: 'Prohlédnout <program>', url: "https://example.invalid/koncert" };
  const context = {
    title: "Koncert v zahradě", locale: "cs", tone: "formal",
    organizer: "Komorní orchestr", from: prepared.from, replyTo: prepared.replyTo,
    privacyUrls: [], wrapperHtml: "<main>{{content}}</main>",
  };
  assertEquals(normalizeNewsletterDraft(opening), opening);
  assertEquals(normalizeNewsletterDraft({ ...opening, layout: "two-columns" }), null);
  assertEquals(normalizeNewsletterDraft({ ...opening, images: assets }), null);
  assertEquals(normalizeNewsletterDraft({ ...opening, layout: "featured", images: assets }), null);
  for (const url of [
    "https://tracker.example.invalid/spy.gif",
    "https://img.festapp.net/images/cover.jpg?tracking=1",
    "https://img.festapp.net/images/../assets/cover.jpg",
  ]) {
    assertEquals(normalizeNewsletterDraft({
      ...opening, layout: "featured", images: [{ url, alt: "" }],
    }), null);
  }
  assertEquals(normalizeNewsletterDraft({
    ...opening, action: { ...action, url: "javascript:alert(1)" },
  }), null);
  assertEquals(normalizeNewsletterDraft({
    ...opening, layout: "featured", images: [{ ...assets[0], alt: "{{greeting}}" }],
  }), null);

  const featured = normalizeNewsletterDraft({
    ...opening, layout: "featured", images: [assets[0]], action,
  })!;
  const gallery = normalizeNewsletterDraft({
    ...opening, layout: "gallery", images: assets, action,
  })!;
  for (const [layout, color] of [
    ["classic", "#24486b"],
    ["featured", "#40336d"],
    ["gallery", "#24614b"],
  ] as const) {
    const draftWithoutImages = normalizeNewsletterDraft({ ...opening, layout, action })!;
    const message = renderNewsletter(draftWithoutImages, context, "", null);
    assert(message.html.includes(`background-color:${color}`));
    assert(!message.html.includes("<img "));
    assert(!message.html.includes(">Newsletter<"));
    assert(message.text?.startsWith(opening.body));
  }
  const openingPhoto = renderNewsletter(featured, context, "", null);
  const photoStrip = renderNewsletter(gallery, context, "", null);
  assert(openingPhoto.html.indexOf(assets[0].url) < openingPhoto.html.indexOf(opening.body));
  assert(photoStrip.html.indexOf(assets[0].url) > photoStrip.html.indexOf(opening.body));
  assert(photoStrip.html.includes(assets[1].url));
  assert(photoStrip.html.includes("Scéna &amp; publikum"));
  assertEquals(photoStrip.html.match(/<img /g)?.length, 2);
  assert(photoStrip.html.includes("Prohlédnout &lt;program&gt;"));
  assert(photoStrip.text?.includes(action.url));
  assert(photoStrip.html.indexOf(action.url) < photoStrip.html.indexOf(context.organizer));
  const unsubscribe = "https://example.invalid/unsubscribe";
  const delivered = renderNewsletter(gallery, context, prepared.to, unsubscribe);
  assertEquals(delivered.html, photoStrip.html.replace(
    /<span (class="festapp-newsletter-link"[^>]+)>Odhlásit odběr<\/span>/,
    `<a ses:no-track href="${unsubscribe}" $1>Odhlásit odběr</a>`,
  ));
  const tracked = renderNewsletter(gallery, { ...context, trackAction: true }, prepared.to, unsubscribe);
  assert(tracked.html.includes(`<a href="${action.url}"`));
  assert(tracked.html.includes(`<a ses:no-track href="${unsubscribe}"`));
  assertEquals(tracked.html.split(unsubscribe).length, 2);
  assertEquals(tracked.text?.split(unsubscribe).length, 2);
  assert(!tracked.html.includes('scope=activity'));
  assert(!tracked.text?.includes('scope=activity'));
  assert(tracked.html.includes('ses:no-track href="mailto:'));
  assert(photoStrip.html.includes(`<a ses:no-track href="${action.url}"`));
  const authored = renderNewsletter(gallery, {
    ...context,
    wrapperHtml: '<!doctype html><html><head><title>Organizer</title></head><body style="margin:8px">{{content}}</body></html>',
  }, "", null);
  assertEquals(authored.html.match(/<html>/g)?.length, 1);
  assert(authored.html.includes('<title>Organizer</title><meta name="color-scheme"'));
  assert(authored.html.includes('<body style="margin:8px">'));
});

Deno.test("editorial newsletter presets preserve sections and unsubscribe in HTML and text", () => {
  const input = {
    subject: "Novinky souboru",
    body: "Zveme vás do koncertního sálu.",
    layout: "gallery",
    images: ["Scéna", "Orchestr", "Zahrada"].map((alt, index) => ({
      url: `https://img.festapp.net/images/concert-0${index + 1}.jpg`, alt,
    })),
    action: { label: "Vybrat místa", url: "https://example.invalid/tickets" },
    edition: {
      style: "digest",
      heading: "Co nás čeká",
      sections: [{ heading: "Koncert & setkání", body: "Přehled programu\nDalší termíny" }],
    },
  };
  const draft = normalizeNewsletterDraft(input);
  assert(draft);
  assertEquals(draft.edition, input.edition);
  assertEquals(normalizeNewsletterDraft({ ...input, edition: { ...input.edition, heading: "{{greeting}}" } }), null);
  const context = {
    title: "Koncert v zahradě", locale: "cs", tone: "formal",
    organizer: "Komorní orchestr", from: prepared.from, replyTo: prepared.replyTo,
    privacyUrls: [], wrapperHtml: "<main>{{content}}</main>",
  };
  const unsubscribe = "https://api.example.invalid/newsletter-unsubscribe";
  const variants = ["digest", "feature", "bulletin"].map((style) => {
    const variant = normalizeNewsletterDraft({ ...input, edition: { ...input.edition, style } });
    assert(variant);
    const preview = renderNewsletter(variant, context, "", null);
    const delivery = renderNewsletter(variant, context, "reader@example.invalid", unsubscribe);
    const test = renderNewsletter(variant, context, "editor@example.invalid", null, true);
    assertEquals(preview.html, test.html);
    assert(preview.html.includes("Koncert &amp; setkání") && preview.html.includes("Přehled programu<br>Další termíny"));
    for (const { url } of [...input.images, input.action]) {
      assertEquals(delivery.html.split(url).length, 2);
    }
    const lead = preview.html.indexOf(input.images[0].url);
    const action = preview.html.indexOf(input.action.url);
    assertEquals(lead < preview.html.indexOf(input.edition.heading), style === "feature");
    assertEquals(action < preview.html.indexOf("Koncert &amp; setkání"), style === "feature");
    assert(preview.html.includes(`class="festapp-newsletter-${style}Action"`));
    assert(delivery.html.includes(unsubscribe));
    assert(delivery.text?.includes("Koncert & setkání\nPřehled programu\nDalší termíny"));
    assert(delivery.text?.includes(unsubscribe));
    return preview.html;
  });
  assertEquals(new Set(variants).size, 3);
});

Deno.test("newsletter uses the verified custom From, its SES set and one-click headers", async () => {
  const challenge = "d".repeat(48);
  const newsletterConfig = {
    ...config, newsletterSet: "newsletter-fixture", newsletterSender: "newsletter@news.example.invalid",
    newsletterOpenSet: "newsletter-open-fixture", newsletterEngagementSet: "newsletter-click-fixture",
  };
  const draft = normalizeNewsletterDraft({
    subject: "Novinky pro {{occasionTitle}}",
    body: "Děkujeme za návštěvu. <script>alert(1)</script>",
  })!;
  assertEquals(normalizeNewsletterDraft({ subject: "{{paymentLink}}", body: "body" }), null);
  const unsubscribe = `https://api.example.invalid/functions/v1/newsletter-unsubscribe?token=${"c".repeat(64)}`;
  const message = renderNewsletter(draft, {
    title: "Koncert v zahradě", locale: "cs", tone: "formal", organizer: "Komorní orchestr",
    from: "info@orchestr.example.invalid", replyTo: "info@orchestr.example.invalid",
    privacyUrls: ["https://orchestr.example.invalid/soukromi"],
    wrapperHtml: "<main>{{content}}</main>", customSender: true, senderChallenge: challenge,
  }, "buyer@example.invalid", unsubscribe);
  const tags = { message_kind: "newsletter" };
  const payload = sesBody(message, newsletterConfig, tags, true);
  assertEquals(payload.FromEmailAddress, "info@orchestr.example.invalid");
  assertEquals(payload.ConfigurationSetName, "newsletter-fixture");
  assertEquals(payload.Destination.ToAddresses, ["buyer@example.invalid"]);
  assertEquals(payload.Content.Simple.Headers, [
    { Name: "List-Unsubscribe", Value: `<${unsubscribe}>` },
    { Name: "List-Unsubscribe-Post", Value: "List-Unsubscribe=One-Click" },
  ]);
  assertMatch(payload.Content.Simple.Body.Text?.Data ?? "", /Odhlásit odběr/);
  assert(!message.html.includes("<script>"));
  assertEquals(message.subject, "Novinky pro Koncert v zahradě");
  assertThrows(() => sesBody(message, newsletterConfig, {}, false), SesFailure);
  assertEquals(sesBody(message, newsletterConfig, tags, false).ConfigurationSetName, "newsletter-open-fixture");
  assertEquals(sesBody(message, newsletterConfig, tags, false, true).ConfigurationSetName, "newsletter-click-fixture");
  assertThrows(() => sesBody(message, { ...newsletterConfig, newsletterOpenSet: config.securitySet }, tags, false), SesFailure);
  assertThrows(() => sesBody(message, { ...newsletterConfig, newsletterSet: config.securitySet }, tags, true), SesFailure);
  const topic = "arn:aws:sns:eu-central-1:123456789012:fixture";
  const request = async (input: string | URL | Request) => {
    const path = new URL(input instanceof Request ? input.url : input).pathname;
    if (path.endsWith("event-destinations")) return Response.json({ EventDestinations: [{
      Enabled: true,
      MatchingEventTypes: ["SEND", "DELIVERY", "BOUNCE", "COMPLAINT", "REJECT", "RENDERING_FAILURE", "DELIVERY_DELAY"],
      SnsDestination: { TopicArn: topic },
    }] });
    assertMatch(path, /orchestr[.]example[.]invalid$/);
    return Response.json({ IdentityType: "DOMAIN", VerifiedForSendingStatus: true,
      Tags: [{ Key: "FestappPurpose", Value: "organizer-email" }],
      DkimAttributes: { Status: "SUCCESS", SigningEnabled: true } });
  };
  await verifySesNewsletterConfiguration(newsletterConfig, message, topic, request, (name) => {
    assertEquals(name, "_festapp-newsletter.orchestr.example.invalid");
    return Promise.resolve([[challenge]]);
  });
  await assertRejects(() => verifySesNewsletterConfiguration(newsletterConfig, message, topic, request,
    () => Promise.resolve([["replacement"]])), SesFailure);
});

Deno.test("verified order senders share the queue, with audited fallback only before SES submission", async () => {
  const organizer = {
    id: "approved-sender",
    address: "info@orchestr.example.invalid",
    challenge: "e".repeat(48),
    verifiedAt: "2026-12-12T10:00:00Z",
    organizerRevision: 7,
  };
  const orderConfig = { ...config, organizerOrderSet: "organizer-order-fixture" };
  const custom = {
    ...prepared, from: organizer.address,
    organizerOrderSender: { ...organizer, platformFrom: prepared.from },
  };
  async function scenario({
    sender = organizer as typeof organizer | null,
    priorResolution = null as string | null,
    attemptCount = 1,
    providerUnknown = false,
    kind = "order_confirmation",
  } = {}) {
    const attempts: Array<{ address: unknown; resolution: unknown }> = [];
    const submissions: Array<{ sender: string; set: unknown }> = [];
    const result = await sendEmailAttempt("attempt", "lease", {
      config: orderConfig,
      rpc: async (name, args) => {
        if (name === "begin_email_send") return {
          disposition: "send", message: { message_id: "message", message_kind: kind,
            recipient: custom.to, tracking_policy: "disabled", attempt_count: attemptCount },
        };
        if (name === "get_organizer_order_email_sender") return { sender, priorResolution };
        if (name === "record_organizer_order_sender_attempt") {
          attempts.push({ address: args?.p_address, resolution: args?.p_resolution });
          return true;
        }
        assertEquals(name, "finish_email_attempt");
      },
      open: async () => custom,
      verifyOrganizerOrder: async (message) => assertEquals(message.from, organizer.address),
      send: async (message, tags, sensitive, engagement) => {
        const payload = sesBody(message, orderConfig, tags, sensitive, engagement);
        submissions.push({ sender: message.from, set: payload.ConfigurationSetName });
        if (providerUnknown) throw new SesFailure("unknown", "timeout");
        return "SES-receipt";
      },
    });
    return { result, attempts, submissions };
  }

  const direct = await scenario();
  assertEquals(direct.submissions, [{ sender: organizer.address, set: orderConfig.organizerOrderSet }]);
  assertEquals(direct.attempts, [{ address: organizer.address, resolution: "organizer" }]);
  const fallback = await scenario({ sender: null });
  assertEquals(fallback.submissions, [{ sender: prepared.from, set: config.securitySet }]);
  assertEquals(fallback.attempts, [{ address: prepared.from, resolution: "platform_fallback" }]);
  const retry = await scenario({ priorResolution: "platform_fallback", attemptCount: 2 });
  assertEquals(retry.submissions, fallback.submissions);
  assertEquals((await scenario({ sender: null, priorResolution: "organizer", attemptCount: 2 })).submissions, []);
  const unknown = await scenario({ providerUnknown: true });
  assertEquals(unknown.result.disposition, "unknown");
  assertEquals(unknown.submissions, direct.submissions);
  assertEquals((await scenario({ kind: "reset_password" })).submissions, []);
});

Deno.test("webmail keeps the alias From and separates the SES envelope from visible To/Cc", async () => {
  const alias = "finance@example.invalid";
  const mail = await renderWebmail({
    mailboxId: crypto.randomUUID(), from: alias,
    to: ["visible@example.invalid"], cc: ["copy@example.invalid"],
    subject: "Příloha", text: "Hello", html: '<img src="cid:test@inline">',
    attachments: [], inReplyTo: "incoming@example.invalid", automatic: true,
  }, "private@example.invalid");
  mail.attachments.push({
    filename: "žluť.png", contentType: "image/png", content: "aGk=", encoding: "base64",
    disposition: "INLINE", contentId: "test@inline",
  });
  const tags = { message_kind: "webmail" };
  const payload = sesTransportBody(mail, config, tags, true);
  assert("Raw" in payload.Content);
  assertEquals(payload.Destination.ToAddresses, ["private@example.invalid"]);
  assertEquals(payload.FromEmailAddress, alias);
  const mime = atob(payload.Content.Raw.Data);
  assert(mime.includes("From: " + alias + "\r\n"));
  assertEquals(mail.replyTo, alias);
  assert(!/^Reply-To:/m.test(mime));
  assert(!mime.includes("private@example.invalid") && !mime.includes("Bcc:"));
  assert(mime.includes("To: visible@example.invalid\r\nCc: copy@example.invalid"));
  assert(!mime.includes("multipart/mixed"));
  assert(mime.includes('Content-Type: multipart/related; type="text/html";'));
  assert(mime.includes("Content-ID: <test@inline>"));
  assert(mime.includes("In-Reply-To: <incoming@example.invalid>"));
  assert(mime.includes("Auto-Submitted: auto-replied"));
  assertThrows(() => sesTransportBody({ ...mail, subject: "X\r\nBcc: x@test.invalid" }, config, tags, true));
  assertThrows(() => sesTransportBody(mail, config, { message_kind: "custom" }, true));
  assertThrows(() => sesTransportBody(mail, config, tags, false));
  assertThrows(() => sesBody({ ...mail, webmail: undefined }, config, { message_kind: "custom" }, true));
});

Deno.test("webmail sender fails closed when send-as was revoked between preparation and delivery", async () => {
  const message = await renderWebmail({
    mailboxId: crypto.randomUUID(), from: "team@example.invalid", to: ["one@test.invalid"],
    cc: [], subject: "Message", text: "Hello", html: "", attachments: [],
  }, "one@test.invalid");
  let sent = false;
  const calls: string[] = [];
  const result = await sendEmailAttempt("attempt", "token", {
    config,
    open: async () => message,
    send: async () => { sent = true; return "unexpected"; },
    rpc: async (name) => {
      calls.push(name);
      if (name === "begin_email_send") return {
        disposition: "send", message: { recipient: message.to, message_kind: "webmail", tracking_policy: "disabled" },
      };
      return null;
    },
  });
  assertEquals(result.disposition, "dead");
  assertEquals(sent, false);
  assertEquals(calls, ["begin_email_send", "get_webmail_render_context", "finish_email_attempt"]);
});

Deno.test("structured drafts share the field contract and reject cross-family content", () => {
  assertEquals(newsletterPresets, compositionContract.presets);
  const draft = { subject: "Program", body: "První část & druhá část" };
  for (const { family, composition, valid } of compositionContract.cases) {
    const value = normalizeComposition(composition, family === "newsletter" ? family : "buyer_notice", draft);
    assertEquals(value !== null, valid);
    if (valid) assertEquals<unknown>(value, composition);
  }
  const [invitation, information, arrival] = compositionContract.cases.map((row) => row.composition);
  for (const [field, limit] of Object.entries(compositionContract.limits)) {
    assertEquals(normalizeNewsletterDraft({ ...draft, composition: { ...information, [field]: "x".repeat(limit + 1) } }), null);
  }
  for (const composition of [arrival, invitation, { ...information, html: "<b>" }, { ...information, note: "{{greeting}}" }]) {
    assertEquals(normalizeNewsletterDraft({ ...draft, composition }), null);
  }
  assertEquals(normalizeNewsletterDraft({ ...draft, layout: "gallery", composition: information }), null);
  assertEquals(normalizeNewsletterDraft({ ...draft, layout: "featured", images: [{ url: "https://img.festapp.net/images/a" }], composition: information }), null);
  assertEquals(normalizeBuyerDraft({ ...draft, bodyFormat: "template", composition: information }), null);
  assertEquals(normalizeBuyerDraft({ ...draft, bodyFormat: "template", composition: { ...arrival, where: "example.com" } }), null);
});

Deno.test("structured email keeps a single inherited wrapper, family-owned links and an SES text alternative", () => {
  const [invitation, information, arrival, brandedArrival] = compositionContract.cases.map((row) => row.composition);
  const base = { subject: "Program", body: "První část & druhá část" };
  const action = { label: "Přihlásit se", url: "https://example.invalid/form/sample" };
  const context = {
    title: "Unit", locale: "cs", tone: "formal", organizer: "Organizer",
    from: config.sender, replyTo: config.sender, privacyUrls: ["https://example.invalid/privacy"],
    wrapperHtml: "<main>{{content}}</main>",
  };
  const draft = normalizeNewsletterDraft({ ...base, composition: invitation, action })!;
  const preview = renderNewsletter(draft, context, "", null);
  const delivered = renderNewsletter(draft, context, prepared.to, "https://example.invalid/unsubscribe");
  assertEquals(delivered.html.match(/<main>/g)?.length, 1);
  assertEquals(delivered.html.match(/<h1 /g)?.length, 1);
  assert(delivered.html.includes("background-color:#fffaf3;color:#1b2845"));
  assert(delivered.html.includes("background-color:#25334f;color:#fff8f1"));
  assert(delivered.html.includes('class="festapp-composition-card"'));
  assert(delivered.html.includes("overflow:hidden;padding:1px;border-radius:18px;background-color:#cbced5"));
  assert(delivered.html.includes('class="festapp-composition-card-surface" style="overflow:hidden;border-radius:17px;'));
  assert(delivered.html.includes('class="festapp-composition-mark"'));
  assert(delivered.html.includes("font-family:Georgia,'Times New Roman',serif"));
  assert(delivered.html.includes("Sál A &amp; B"));
  assert(delivered.html.includes('class="festapp-composition-footer"'));
  assert(delivered.html.includes('ses:no-track href="https://example.invalid/unsubscribe"'));
  assert(delivered.html.includes('ses:no-track href="https://example.invalid/form/sample"'));
  assert(renderNewsletter(draft, { ...context, trackAction: true }, prepared.to, null).html
    .includes('<a href="https://example.invalid/form/sample"'));
  assert(preview.html.includes(action.url) && preview.text?.includes(action.url));
  assert(delivered.text?.includes("Sál A & B") && delivered.text.includes("/unsubscribe"));
  assert(!preview.text?.includes("/unsubscribe"));

  const edited = normalizeNewsletterDraft({
    ...base,
    composition: invitation,
    action,
    document: {
      type: "doc",
      content: [{ type: "paragraph", content: [{ type: "text", text: "Nový text pozvánky" }] }],
    },
  });
  assert(edited?.document && edited.composition);
  assertEquals(edited.composition.occasionId, invitation.occasionId);
  const editedMessage = renderNewsletter(edited, context, prepared.to, "https://example.invalid/unsubscribe");
  assert(editedMessage.html.includes("Nový text pozvánky") && editedMessage.html.includes(action.url));
  assert(!editedMessage.html.includes("Sál A &amp; B"));
  assertEquals(normalizeNewsletterDraft({ ...edited, action: undefined }), null);

  const news = renderNewsletter(normalizeNewsletterDraft({ ...base, composition: information })!, context, "", null);
  assert(!news.html.includes(action.url) && !news.html.includes('class="festapp-composition-button"'));
  assert(news.html.includes("background-color:#e7eef0;color:#263953"));
  assert(news.html.includes('class="festapp-composition-footer"'));
  const notice = renderBuyerEmail(normalizeBuyerDraft({ ...base, bodyFormat: "template", composition: arrival })!, context);
  assert(!notice.html.includes("unsubscribe") && notice.text?.includes(context.replyTo));
  assert(notice.html.includes("background-color:#eef0e9;color:#253554"));
  assert(notice.html.includes('class="festapp-composition-footer"'));
  assert(notice.html.includes('class="festapp-composition-button"'));
  const branded = renderBuyerEmail(
    normalizeBuyerDraft({ ...base, bodyFormat: "template", composition: brandedArrival })!,
    context,
  );
  assert(branded.html.includes("background-color:#FF8F00;color:#000000"));
  assert(branded.html.includes("background-color:#ffebd1;color:#524134"));
  assertEquals(branded.text, notice.text);
  assert(notice.html.includes("Napsat pořadateli"));
  const mail = { ...prepared, attachments: [], html: notice.html, text: notice.text };
  const ses = sesBody(mail, config, { message_kind: "buyer_notice" }, true);
  assertEquals(ses.Content.Simple.Body.Text?.Data, notice.text);
  assertEquals(ses.Content.Simple.Headers, undefined);
  assertEquals(sesBody(mail, config, { message_kind: "order_update" }, true).Content.Simple.Body.Text, undefined);
  const invalidPalette = normalizeBuyerDraft({
    ...base,
    bodyFormat: "template",
    composition: { ...arrival, palette: { primary: "#000000;display:none", secondary: "#ffffff" } },
  });
  assertEquals(invalidPalette, null);
  const unfinished = {
    subject: "",
    body: "Právě upravuji text.",
    layout: "featured",
    composition: { kind: "invitation", palette: brandedArrival.palette },
  };
  assertEquals(normalizeNewsletterDraft(unfinished), null);
  const live = normalizeNewsletterDraft(unfinished, true)!;
  assert(live.composition && live.layout === "featured");
  assert(renderNewsletter(live, context, "", null).html.includes("Právě upravuji text."));
  const tiles = renderNewsletterTemplatePreviews(live, {
    ...context,
    title: "Absolventský Velehrad",
    organizer: "Absolventský Velehrad",
    replyTo: "info@absolventskyvelehrad.cz",
    privacyUrls: [],
  }, { primary: "#2E7D32", secondary: "#E8F5E9" });
  assert(tiles.invitation.includes("background-color:#2E7D32"));
  const withGreenCanvas = renderNewsletter(
    { ...live, composition: { ...live.composition!, palette: { primary: "#2E7D32", secondary: "#E8F5E9" } } },
    { ...context, wrapperHtml: null },
    "",
    null,
  );
  const withPurpleCanvas = renderNewsletter(
    { ...live, composition: { ...live.composition!, palette: { primary: "#6A1B9A", secondary: "#F3E5F5" } } },
    { ...context, wrapperHtml: null },
    "",
    null,
  );
  assert(withGreenCanvas.html.includes('class="festapp-composition-canvas" style="width:100%;background-color:#e6efe6'));
  assert(withPurpleCanvas.html.includes('class="festapp-composition-canvas" style="width:100%;background-color:#ede4f3'));
  assert(tiles.invitation.includes("Přihlásit se"));
  assert(!tiles.invitation.includes("example.invalid"));
  assert(tiles.information.includes("Informace o akci"));
  assertEquals(Object.keys(tiles).length, 7);
  assert(tiles.registrationReminder.includes("Připomenutí přihlášky"));
  assert(tiles.program.includes("Program akce") && tiles.thanks.includes("Poděkování"));
  assert(tiles.invitation.includes("data-festapp-action-gradient") && tiles.invitation.includes("linear-gradient("));
  assertEquals(normalizeNewsletterDraft({ ...base, composition: { ...information, preset: "registrationReminder" } }), null);
  const program = normalizeNewsletterDraft({ ...base, composition: { ...information, preset: "program" } })!;
  assertEquals(program.composition?.preset, "program");
  assert(renderNewsletter(program, context, "", null).html.includes("background-color:#e7ece1"));
  assert(!tiles.information.includes("Přihlásit se"));
  assert(Object.values(tiles).every((html) => html.includes("info@absolventskyvelehrad.cz")));
});

Deno.test("webmail folds validated References in order and appends the parent once", async () => {
  const parent = "parent@example.invalid";
  const recent = "a".repeat(55) + "@example.invalid";
  const mail = await renderWebmail({
    mailboxId: crypto.randomUUID(), from: "team@example.invalid",
    to: [], cc: [], subject: "Reply", text: "Hello", html: "", attachments: [],
    references: ["root@example.invalid", parent, "root@example.invalid", "x@@example.invalid",
      "bad..id@example.invalid", "evil@example.invalid\r\nBcc: other@example.invalid", recent],
    inReplyTo: parent,
  }, "private@example.invalid");
  const headers = () => {
    const payload = sesTransportBody(mail, config, { message_kind: "webmail" }, true);
    assert("Raw" in payload.Content);
    return atob(payload.Content.Raw.Data).split("\r\n\r\n")[0];
  };
  const raw = headers();
  assert(raw.includes("In-Reply-To: <" + parent + ">\r\n"));
  assert(raw.includes("References: <root@example.invalid>\r\n <" + recent + ">\r\n <" + parent + ">\r\n"));
  assert(!raw.includes("Bcc:") && !raw.includes("private@example.invalid"));
  mail.webmail!.references = undefined;
  assert(headers().includes("References: <" + parent + ">\r\n"));
  mail.webmail!.inReplyTo = "x@y\r\nBcc: malicious@example.invalid";
  assert(!/References:|In-Reply-To:|Bcc:/.test(headers()));
  mail.webmail!.inReplyTo = undefined;
  mail.webmail!.references = Array.from({ length: 110 }, (_, i) => i + "@example.invalid");
  const noParent = headers();
  assert(!noParent.includes("In-Reply-To:"));
  assertEquals(noParent.match(/<\d+@example.invalid>/g)?.length, 100);
});

Deno.test("newsletter documents derive both alternatives and image authority from editor order", () => {
  const src = "https://img.festapp.net/images/concert.jpg";
  const second = "https://a.img.festapp.net/images/second.jpg";
  const paragraph = { type: "paragraph", content: [
    { type: "text", text: "Hello {{occasionTitle}}" },
    { type: "hardBreak" },
    { type: "text", text: "<Tickets>", marks: [
      ...["bold", "italic", "underline", "strike"].map(type => ({ type })),
      { type: "link", attrs: { href: "https://example.invalid/?a=1&b=2", target: "discard-me" } },
    ] },
  ] };
  const draft = normalizeNewsletterDraft({
    subject: "News", body: "discard-me", images: [{ url: "discard-me" }],
    edition: { style: "digest", heading: "discard-me", sections: [] },
    action: { label: "Reserve", url: "https://example.invalid/book" },
    document: { type: "doc", content: [
      { type: "heading", attrs: { level: 2, textAlign: "center", style: "discard-me" }, content: [{ type: "text", text: "Concert" }] },
      { type: "image", attrs: { src, alt: 'Photo "1"', onerror: "discard-me" } },
      { type: "blockquote", content: [paragraph] },
      { type: "horizontalRule" },
      { type: "orderedList", attrs: { start: 3 }, content: [
        { type: "listItem", content: [
          { type: "paragraph", content: [{ type: "text", text: "Stage" }] },
          { type: "bulletList", content: [{ type: "listItem", content: [
            { type: "paragraph", content: [{ type: "text", text: "Doors" }] },
            { type: "image", attrs: { src: second, alt: null } },
          ] }] },
        ] },
      ] },
    ] },
  });
  assert(draft);
  assertEquals(draft.images, [{ url: src, alt: 'Photo "1"' }, { url: second, alt: "" }]);
  assertEquals(normalizeNewsletterDraft(draft), draft);
  assert(!JSON.stringify(draft.document).includes("discard-me"));
  const context = {
    title: "Hall & Park", locale: "en", tone: "formal", trackAction: true,
    organizer: "Organizer", from: prepared.from, replyTo: prepared.replyTo,
    privacyUrls: [], wrapperHtml: "<main>{{content}}</main>",
  };
  const message = renderNewsletter(draft, context, prepared.to, "https://example.invalid/unsubscribe");
  const invitation = renderNewsletter({ ...draft, edition: { ...draft.edition!, style: "feature" } }, context, "", null);
  assert(invitation.html.includes('class="festapp-newsletter-invitation" style="padding:20px 4%;overflow-wrap:anywhere;border-top:5px solid #8a433b;'));
  assert(invitation.html.includes("background-color:#fff8f1;color:#2d2421"));
  assert(!message.html.includes("discard-me") && !message.text?.includes("discard-me"));
  assertEquals(message.html.split(src).length, 2);
  assert(message.html.indexOf(src) < message.html.indexOf("Hello") && message.html.indexOf(second) > message.html.indexOf("Hello"));
  assert(message.html.includes('<h2 style="text-align:center;'));
  assert(message.html.includes("Hello Hall &amp; Park<br>"));
  assert(message.html.includes("<s><u><em><strong>&lt;Tickets&gt;</strong></em></u></s>"));
  assert(message.html.includes('<a ses:no-track href="https://example.invalid/?a=1&amp;b=2"'));
  assert(message.html.includes('<a ses:no-track href="https://example.invalid/unsubscribe"'));
  assert(message.html.includes('<a href="https://example.invalid/book"'));
  assert(message.html.includes('class="festapp-newsletter-programme"'));
  assert(message.html.includes('background-color:#f8f8ef;color:#282d22'));
  assert(message.text?.includes("Hello Hall & Park\n> <Tickets> (https://example.invalid/?a=1&b=2)"));
  assert(message.text?.includes("3. Stage\n  - Doors"));
  assert(message.text?.includes("Unsubscribe: https://example.invalid/unsubscribe"));
});

Deno.test("newsletter documents reject unsafe, oversized and structurally invalid input", () => {
  const draft = (content: unknown[]) => ({ subject: "News", body: "Legacy", document: { type: "doc", content } });
  const paragraph = (marks: unknown[] = [], text = "News") =>
    ({ type: "paragraph", content: [{ type: "text", text, marks }] });
  const image = (src: string) => ({ type: "image", attrs: { src } });
  const empty = draft([{ type: "paragraph" }]);
  assert(normalizeNewsletterDraft(empty, true));
  assertEquals(normalizeNewsletterDraft(empty), null);
  const photo = image("https://img.festapp.net/images/photo.jpg");
  assertEquals(normalizeNewsletterDraft(draft([photo])), null);
  const flyer = { ...photo, attrs: { ...photo.attrs, alt: "Concert on Friday at 19:00" } };
  assertEquals(normalizeNewsletterDraft(draft([flyer]))?.body, flyer.attrs.alt);
  assert(normalizeNewsletterDraft(draft([paragraph(), photo, photo, photo])));
  assertEquals(normalizeNewsletterDraft(draft([paragraph(), photo, photo, photo, photo])), null);
  assertEquals(normalizeNewsletterDraft({ ...empty, document: "<script>alert()</script>" }, true), null);
  assertEquals(normalizeNewsletterDraft({ ...draft([paragraph()]), composition: {} }), null);
  let nested: unknown = paragraph();
  for (let i = 0; i < 13; i++) nested = { type: "blockquote", content: [nested] };
  for (const bad of [
    { ...paragraph(), attrs: { textAlign: "left;background:red" } },
    nested, { type: "rawHtml" }, { type: "heading", attrs: { level: 4 } },
    { type: "text", text: "orphan" }, { type: "bulletList", content: [paragraph()] },
    image("https://img.festapp.net/images/../other"), image("https://example.invalid/images/test"),
    paragraph([{ type: "script" }]), paragraph([{ type: "bold" }, { type: "bold" }]),
    paragraph([], "{{paymentLink}}"), paragraph([], "a".repeat(24001)),
    ...["javascript:alert(1)", "data:text/html,test", "https://user@host/", "http://host/", "https://host/{{greeting}}"]
      .map(href => paragraph([{ type: "link", attrs: { href } }])),
  ]) assertEquals(normalizeNewsletterDraft(draft([paragraph(), bad])), null);
  assertEquals(normalizeNewsletterDraft(draft(Array(260).fill(paragraph()))), null);
});
