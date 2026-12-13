import assert from "node:assert/strict";
import { emailVariableContract } from "./emailVariables.ts";
import { renderEmail } from "./emailDelivery.ts";
import { orderIdentityValues } from "./emailCommunication.ts";
import cases from "../../../packages/festapp_contracts/email-composition-cases.json" with {
  type: "json",
};
import { generateFullOrder } from "./orderOverview.ts";

Deno.test("identity producers expose only the canonical variables", () => {
  assert.deepEqual(orderIdentityValues("Slavnost", "ABC123"), {
    occasionTitle: "Slavnost",
    orderSymbol: "ABC123",
  });
  assert.equal(Object.hasOwn(emailVariableContract, "aliases"), false);
});

for (
  const retired of [
    "order_symbol",
    "occasion_title",
    "eventTitle",
    "eventUrl",
    "resetPasswordLink",
  ]
) {
  for (const part of ["subject", "html", "wrapper"]) {
    Deno.test(`retired placeholders cannot enter email preparation ${retired} through ${part}`, async () => {
      await assert.rejects(
        renderEmail({
          to: "preview@example.invalid",
          templateCode: "TICKET_ORDER_CONFIRMATION",
          context: { organization: 1 },
          substitutions: { orderSymbol: "ABC123", occasionTitle: "Slavnost" },
        }, async () => ({
          template: {
            id: 1,
            subject: part === "subject" ? `{{${retired}}}` : "Test",
            html: part === "html"
              ? `{{ ${retired} }}`
              : "<p>{{orderSymbol}}</p>",
          },
          wrapper: {
            html: part === "wrapper"
              ? `<main>{{${retired}}} {{content}}</main>`
              : "<main>{{content}}</main>",
          },
        })),
        /noncanonical_email_template/,
      );
    });
  }
}

Deno.test("retired-looking customer data remains literal and never becomes a template", async () => {
  const prepared = await renderEmail(
    {
      to: "preview@example.invalid",
      templateCode: "TICKET_ORDER_CONFIRMATION",
      context: { organization: 1 },
      substitutions: { occasionTitle: "{{order_symbol}}" },
    },
    async () => ({
      template: {
        id: 1,
        subject: "{{occasionTitle}}",
        html: "<p>{{occasionTitle}}</p>",
      },
    }),
  );
  assert.equal(prepared.subject, "{{order_symbol}}");
  assert.equal(prepared.html, "<p>{{order_symbol}}</p>");
});

Deno.test("the shared overview escapes raw identity, contact, note and product fields once", () => {
  const html = generateFullOrder(
    {
      name: "Jan & <img src=x>",
      surname: "Novák",
      email: "jan@example.invalid",
      note: "<script>note</script>",
    },
    [{
      ticket_symbol: "ABC<svg>",
      note: "<img src=x>",
      products: [{
        title: "<script>product</script>",
        price: 100,
        currency_code: "CZK",
      }],
    }],
    [],
    "cs",
    "ORDER<img>",
  );
  assert.doesNotMatch(html, /<img|<svg|<script/);
  assert.match(html, /Jan &amp; &lt;img/);
  assert.doesNotMatch(html, /&amp;amp;/);
});

for (const c of cases) {
  Deno.test(`shared delivery/preview composition: ${c.name}`, async () => {
    const prepared = await renderEmail({
      templateCode: "TICKET_ORDER_CONFIRMATION",
      to: "preview@example.invalid",
      context: { organization: 1 },
      substitutions: c.values,
    }, async () => ({ template: { id: 1, subject: c.subject, html: c.html } }));
    assert.equal(prepared.subject, c.expectedSubject);
    assert.equal(prepared.html, c.expectedHtml);
  });
}

Deno.test("actual rendering substitutes once regardless of value ordering or insertion order", async () => {
  const render = (substitutions: Record<string, string>) =>
    renderEmail(
      {
        templateCode: "TICKET_ORDER_CONFIRMATION",
        to: "preview@example.invalid",
        context: { organization: 1 },
        substitutions,
      },
      async () => ({
        template: {
          id: 1,
          subject: "{{orderSymbol}}",
          html: "<p>{{occasionTitle}} / {{orderSymbol}}</p>",
        },
      }),
    );
  for (
    const values of [
      { occasionTitle: "{{orderSymbol}}", orderSymbol: "ABC" },
      { orderSymbol: "ABC", occasionTitle: "{{orderSymbol}}" },
    ]
  ) {
    const prepared = await render(values);
    assert.equal(prepared.subject, "ABC");
    assert.equal(prepared.html, "<p>{{orderSymbol}} / ABC</p>");
  }
});

Deno.test("sealed compositions preserve preview content for independent queue recipients", async () => {
  const fixtures: Record<string, string> = {
    SUPABASE_URL: "http://127.0.0.1:1",
    SUPABASE_SERVICE_ROLE_KEY: "fixture",
    DEFAULT_EMAIL: "sender@example.invalid",
    EMAIL_PAYLOAD_KEY: btoa("s".repeat(32)),
    NEWSLETTER_UNSUBSCRIBE_URL: "https://example.invalid/newsletter-unsubscribe",
  };
  const original = Object.keys(fixtures).map((key) => [key, Deno.env.get(key)] as const);
  try {
    for (const [key, value] of Object.entries(fixtures)) Deno.env.set(key, value);
    const { renderQueuedEmail } = await import("./emailRenderer.ts");
    const { sealEmail } = await import("./emailPayload.ts");
    const { normalizeBuyerDraft, renderBuyerEmail } = await import("./buyerEmail.ts");
    const { normalizeNewsletterDraft, renderNewsletter, newsletterUnsubscribeUrl } = await import("./newsletterEmail.ts");
    const base = { subject: "Příjezd", body: "Zastavte se u registrace." };
    const fields = { heading: "Setkání", summary: "Společný víkend", when: "17 hodin", where: "Sál A" };
    const buyer = normalizeBuyerDraft({ ...base, bodyFormat: "template", composition: { kind: "arrival", ...fields } })!;
    const newsletter = normalizeNewsletterDraft({
      ...base, composition: { kind: "invitation", occasionId: 7, ...fields },
      action: { label: "Přihlásit se", url: "https://example.invalid/form/vikend" },
    })!;
    const event = { title: "Koncert", tone: "formal", locale: "cs", replyTo: "reply@example.invalid" };
    const campaign = {
      ...event, organizer: "Festival", from: fixtures.DEFAULT_EMAIL,
      privacyUrls: [], wrapperHtml: "<main>{{content}}</main>",
    };
    const notice = renderBuyerEmail(buyer, event);
    const sealed = { buyer_notice: await sealEmail(buyer), newsletter: await sealEmail(newsletter) };
    for (const kind of ["newsletter", "buyer_notice"] as const) {
      for (const index of [1, 2]) {
        const recipient = `reader${index}@example.invalid`;
        const token = String(index).repeat(64);
        const row = {
          message_id: crypto.randomUUID(), message_kind: kind, code: "", data: {}, recipient,
          organization: 1, occasion: 7, unit: 4, order_id: 0, attempt_id: crypto.randomUUID(),
          lease_token: crypto.randomUUID(), prepared: null,
        };
        const { prepared, postAction } = await renderQueuedEmail(row, async (name, args) => {
          assert.equal(name, kind === "newsletter" ? "get_newsletter_render_context" : "get_buyer_email_render_context");
          assert.deepEqual(args, { p_message: row.message_id, p_token: row.lease_token });
          return { ...(kind === "newsletter" ? campaign : event), test: false,
            content: sealed[kind], token, activityAllowed: false };
        });
        const expected = kind === "newsletter" ? renderNewsletter(
          newsletter, campaign, recipient, newsletterUnsubscribeUrl(token, "cs"),
        ) : notice;
        assert.equal(prepared.html, expected.html);
        assert.equal(prepared.text, expected.text);
        assert.equal(prepared.to, recipient);
        assert.equal(prepared.replyTo, event.replyTo);
        assert.equal(postAction.tracking_policy, "disabled");
        assert.equal(prepared.html.includes(token), kind === "newsletter");
      }
    }
  } finally {
    for (const [key, value] of original) {
      if (value === undefined) Deno.env.delete(key);
      else Deno.env.set(key, value);
    }
  }
});
