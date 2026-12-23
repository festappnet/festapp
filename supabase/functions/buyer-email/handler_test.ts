import {
  assertEquals,
  assertMatch,
  assertStringIncludes,
} from "jsr:@std/assert@1";
import { buyerEmailHandler } from "./handler.ts";
import {
  normalizeBuyerDraft,
  renderBuyerEmail,
} from "../_shared/buyerEmail.ts";

const draft = {
  subject: "Změna místa",
  body: "První odstavec <b>\r\n\r\nDruhý odstavec",
};
const requestId = "1abc4321-1255-4db4-b0eb-ade6d6c6d19f";
const context = {
  title: "<Koncert>",
  locale: "cs-CZ",
  tone: "formal",
  replyTo: "organizer@example.com",
};

Deno.test("buyer message normalizes line endings, escapes HTML, labels the test and rejects links", () => {
  const clean = normalizeBuyerDraft(draft)!;
  assertEquals(clean.body, "První odstavec <b>\n\nDruhý odstavec");
  const actual = renderBuyerEmail(clean, context, true);
  assertEquals(actual.subject, "[TEST] Změna místa");
  assertMatch(actual.html, /&lt;Koncert&gt;.*&lt;b&gt;<\/p><p>Druhý/);
  for (
    const body of [
      "https://example.com",
      "example.com",
      "{{order}}",
      "www.example.com",
      "a".repeat(8001),
    ]
  ) {
    assertEquals(normalizeBuyerDraft({ ...draft, body }), null);
  }
  assertEquals(
    normalizeBuyerDraft({ ...draft, subject: "x\r\nBcc: other@example.com" }),
    null,
  );
});

Deno.test("buyer notices use the template composer and shared greeting", () => {
  const composed = normalizeBuyerDraft({
    subject: "Změna pro {{occasionTitle}}",
    body: "{{greeting}},\n\nZměna pro {{occasionTitle}}.",
  });
  assertEquals(composed?.body, "{{greeting}},\n\nZměna pro {{occasionTitle}}.");
  if (!composed) throw new Error("Missing composed draft");
  const actual = renderBuyerEmail(composed, { ...context, tone: "informal" });
  assertEquals(actual.subject, "Změna pro <Koncert>");
  assertEquals(actual.body, "Ahoj,\n\nZměna pro <Koncert>.");
  assertStringIncludes(
    actual.html,
    "<p>Ahoj,</p><p>Změna pro &lt;Koncert&gt;.</p>",
  );
  assertEquals(
    normalizeBuyerDraft({ ...draft, body: "{{orderOverviewUrl}}" }),
    null,
  );
  assertEquals(
    normalizeBuyerDraft({ ...draft, body: "https://{{occasionTitle}}" }),
    null,
  );
});

function request(
  body: unknown,
  authorization: string | null = "Bearer fixture",
) {
  return new Request("https://edge.example.invalid", {
    method: "POST",
    headers: authorization ? { authorization } : {},
    body: JSON.stringify(body),
  });
}

Deno.test("buyer preview and test share the inherited banner wrapper", () => {
  const banner = "https://img.festapp.net/images/test/banner.jpg";
  const context = {
    title: "Jarní koncert",
    locale: "cs",
    tone: "formal",
    replyTo: "organizer@example.invalid",
    bannerUrl: banner,
    wrapperHtml: `<main><img src="${banner}">{{content}}</main>`,
  };
  const draft = { subject: "Změna sálu", body: "{{greeting}}, ahoj." };
  const preview = renderBuyerEmail(draft, context);
  assertEquals(preview.bannerUrl, banner);
  assertEquals(preview.html.split(banner).length, 2);
  assertEquals(preview.html.includes("<p>Dobrý den, ahoj.</p></main>"), true);
  assertEquals(renderBuyerEmail(draft, context, true).html, preview.html);
  const token = "{{buyerNoticeHeading}}";
  const withHeading = normalizeBuyerDraft({
    ...draft,
    body: token + "\n" + draft.body,
    bodyFormat: "template",
  })!;
  assertEquals(renderBuyerEmail(withHeading, context).html, preview.html);
  assertEquals(normalizeBuyerDraft({ ...withHeading, body: token }), null);
  const withoutHeading = normalizeBuyerDraft({
    ...draft,
    bodyFormat: "template",
  })!;
  assertEquals(withoutHeading, { ...draft, bodyFormat: "template" });
  const cleanPreview = renderBuyerEmail(withoutHeading, context);
  assertEquals(cleanPreview.heading, null);
  assertEquals(
    cleanPreview.html,
    `<main><img src="${banner}"><p>Dobrý den, ahoj.</p></main>`,
  );
  assertEquals(
    renderBuyerEmail(withoutHeading, context, true).html,
    cleanPreview.html,
  );
  assertEquals(
    renderBuyerEmail(draft, { ...context, bannerUrl: null, wrapperHtml: null })
      .html.includes("<img"),
    false,
  );
});

Deno.test("buyer Edge takes identity from validated JWT and never accepts a recipient", async () => {
  let calls = 0;
  let received: Record<string, unknown> | undefined;
  const handler = buyerEmailHandler({
    actor: async () => "verified-actor",
    command: async (args) => {
      calls++;
      received = args;
      return {
        data: { ...context, recipients: 2, testAvailable: false },
        error: null,
      };
    },
    hash: async () => "fixture-hash",
    seal: async () => ({ ciphertext: "fixture" }),
    open: () => Promise.reject(new Error("Unexpected snapshot read")),
  });
  const base = { action: "preview", occasionId: 7, draft };
  assertEquals((await handler(request(base, null))).status, 401);
  assertEquals(
    (await handler(request({ ...base, to: "other@example.com" }))).status,
    400,
  );
  assertEquals(
    (await handler(request({ ...base, actor: "admin" }))).status,
    400,
  );
  assertEquals(
    (await handler(request({ ...base, draft: { ...draft, html: "<b>" } })))
      .status,
    400,
  );
  assertEquals(
    (await handler(
      request({ ...base, draft: { ...draft, bodyFormat: "unknown" } }),
    )).status,
    400,
  );
  assertEquals(calls, 0);
  const response = await handler(request(base));
  assertEquals(response.status, 200);
  assertEquals(received, {
    p_actor: "verified-actor",
    p_occasion: 7,
    p_action: "preview",
    p_input: { contentHash: "fixture-hash" },
  });
  assertStringIncludes(
    (await response.json()).preview.html,
    "Zpráva pořadatele akce",
  );
  assertEquals(
    (await handler(request({ ...base, includeWaitlist: "true" }))).status,
    400,
  );
  assertEquals(
    (await handler(request({ ...base, includeWaitlist: true }))).status,
    200,
  );
  assertEquals(received, {
    p_actor: "verified-actor",
    p_occasion: 7,
    p_action: "preview",
    p_input: { contentHash: "fixture-hash", includeWaitlist: true },
  });
  const withoutHeading = await handler(
    request({ ...base, draft: { ...draft, bodyFormat: "template" } }),
  );
  assertEquals(withoutHeading.status, 200);
  assertEquals((await withoutHeading.json()).preview.heading, null);
});

Deno.test("buyer Edge forwards only sealed draft and returns machine codes for stale audience and limits", async () => {
  let code = "PT409";
  const handler = buyerEmailHandler({
    actor: async () => "verified-actor",
    command: async ({ p_input }) => {
      assertEquals((p_input as Record<string, unknown>).draft, undefined);
      assertEquals((p_input as Record<string, unknown>).content, {
        ciphertext: "fixture",
      });
      return {
        data: null,
        error: {
          code,
          message: code === "PT409"
            ? "buyer_email_audience_changed"
            : "private-db-error",
          details: '{"retryAfterSeconds":45,"recipient":"private@example.com"}',
        },
      };
    },
    hash: async () => "fixture-hash",
    seal: async () => ({ ciphertext: "fixture" }),
    open: () => Promise.reject(new Error("Unexpected snapshot read")),
  });
  const base = {
    action: "send",
    occasionId: 7,
    draft,
    requestId,
    previewId: requestId,
    confirmedCount: 2,
    operational: true,
  };
  const changed = await handler(request(base));
  assertEquals(changed.status, 409);
  assertEquals(await changed.json(), { code: "buyer_email_audience_changed" });
  code = "PT429";
  const limited = await handler(request(base));
  assertEquals(limited.status, 429);
  assertEquals(await limited.json(), {
    code: "buyer_email_budget",
    retryAfterSeconds: 45,
  });
});

Deno.test("send accepts preview handles and rejects addresses or malformed selections", async () => {
  const calls: Record<string, unknown>[] = [];
  const handler = buyerEmailHandler({
    actor: async () => "actor",
    command: async (args) => {
      calls.push(args.p_input as Record<string, unknown>);
      return { data: { id: requestId }, error: null };
    },
    hash: async () => "fixture-hash",
    seal: async () => ({ ciphertext: "fixture" }),
    open: () => Promise.reject(new Error("Unexpected snapshot read")),
  });
  const base = {
    action: "send",
    occasionId: 7,
    draft,
    requestId,
    previewId: requestId,
    confirmedCount: 1,
    operational: true,
  };
  const id = "a".repeat(64);
  for (
    const excludedRecipientIds of [
      null,
      [id, id],
      [42],
      ["buyer@example.com"],
      Array(501).fill(id),
    ]
  ) {
    assertEquals(
      (await handler(request({ ...base, excludedRecipientIds }))).status,
      400,
    );
  }
  assertEquals(
    (await handler(request({ ...base, recipients: ["buyer@example.com"] })))
      .status,
    400,
  );
  assertEquals(calls, []);
  assertEquals(
    (await handler(request({ ...base, excludedRecipientIds: [id] }))).status,
    200,
  );
  assertEquals(calls[0].excludedRecipientIds, [id]);
});

Deno.test("buyer catalog, preview and submission preserve one normalized notice and exclude client policy", async () => {
  const values: string[] = [];
  const handler = buyerEmailHandler({
    actor: async () => "actor",
    command: async ({ p_action, p_input }) => {
      if (p_action === "catalog") {
        return { data: { compositionKinds: ["arrival"] }, error: null };
      }
      const input = p_input as Record<string, unknown>;
      assertEquals(input.compositionKind, "arrival");
      assertEquals(input.draft, undefined);
      if (p_action === "test") {
        assertEquals(input.content, { ciphertext: "sealed" });
      }
      return { data: context, error: null };
    },
    hash: async (value) => {
      values.push(value);
      return "hash";
    },
    open: () => Promise.reject(new Error("Unexpected snapshot read")),
    seal: async (value) => {
      assertEquals(JSON.stringify(value), values[0]);
      return { ciphertext: "sealed" };
    },
  });
  assertEquals(
    await (await handler(request({ action: "catalog", occasionId: 7 }))).json(),
    { compositionKinds: ["arrival"] },
  );
  const input = {
    occasionId: 7,
    draft: {
      subject: "Příjezd",
      bodyFormat: "template",
      body: "Vyzvedněte si klíče.",
      composition: {
        kind: "arrival",
        heading: "Registrace",
        summary: "Příjezd",
        when: "17 hodin",
        where: " Vchod B ",
      },
    },
  };
  const preview = await handler(request({ ...input, action: "preview" }));
  const shown = (await preview.json()).preview;
  assertStringIncludes(shown.text, "Vchod B");
  assertStringIncludes(shown.html, "Vchod B");
  assertEquals(
    (await handler(request({ ...input, action: "test", requestId }))).status,
    200,
  );
  assertEquals(values[0], values[1]);
  assertEquals(
    (await handler(
      request({ ...input, action: "preview", compositionKind: "arrival" }),
    )).status,
    400,
  );
  assertEquals(
    (await handler(
      request({
        ...input,
        action: "preview",
        draft: { ...input.draft, action: { url: "https://example.invalid" } },
      }),
    )).status,
    400,
  );
});

Deno.test("buyer mailing details expose only authorized delivery rows and message display fields", async () => {
  let allowed = true;
  let opens = 0;
  const recipients = [{ address: "bela@example.com", state: "delivery" }];
  const handler = buyerEmailHandler({
    actor: async () => requestId,
    hash: async () => "",
    seal: async () => {
      throw new Error("Unexpected send");
    },
    command: async (args) => {
      assertEquals(args.p_action, "detail");
      assertEquals(args.p_input, { batchId: requestId });
      return allowed
        ? {
          data: {
            recipients,
            snapshot: { content: { ciphertext: "fixture" } },
          },
          error: null,
        }
        : {
          data: null,
          error: { code: "PT403", message: "buyer_email_forbidden" },
        };
    },
    open: async () => {
      opens++;
      return {
        from: "Festapp <mail@example.com>",
        to: "other@example.com",
        subject: "Změna sálu",
        html: "<p>Sejdeme se v sále B.</p>",
        attachments: [],
      };
    },
  });
  const input = { action: "detail", occasionId: 1, batchId: requestId };
  assertEquals(
    (await handler(request({ ...input, batchId: "invalid" }))).status,
    400,
  );
  const response = await handler(request(input));
  assertEquals(response.headers.get("cache-control"), "no-store");
  assertEquals(await response.json(), {
    recipients,
    message: {
      from: "Festapp <mail@example.com>",
      subject: "Změna sálu",
      html: "<p>Sejdeme se v sále B.</p>",
    },
  });
  allowed = false;
  assertEquals((await handler(request(input))).status, 403);
  assertEquals(opens, 1);
});
