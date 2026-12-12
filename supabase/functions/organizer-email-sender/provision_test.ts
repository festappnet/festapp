import { assertEquals, assertRejects } from "jsr:@std/assert@1";
import { provisionOrganizerEmailSender } from "./provision.ts";

const domain = "tickets.organizer.example";
const challenge = "a".repeat(48);
const config = {
  region: "eu-central-1",
  accessKey: "fixture",
  secretKey: "fixture",
};
const account = "123456789012";
const tokens = ["b".repeat(24), "c".repeat(24), "d".repeat(24)];
const resolveTxt = (name: string) => {
  assertEquals(name, `_festapp-newsletter.${domain}`);
  return Promise.resolve([[challenge.slice(0, 20), challenge.slice(20)]]);
};

Deno.test("no provider request precedes valid TXT proof", async () => {
  const neverFetch = () =>
    Promise.reject(new Error("Provider must not be called"));
  assertEquals(
    await provisionOrganizerEmailSender(
      domain,
      challenge,
      config,
      account,
      neverFetch,
      () => {
        throw new Deno.errors.NotFound();
      },
    ),
    { status: "txt_pending" },
  );
  assertEquals(
    await provisionOrganizerEmailSender(
      domain,
      challenge,
      config,
      account,
      neverFetch,
      () => Promise.resolve([["wrong"]]),
    ),
    { status: "txt_pending" },
  );
});

Deno.test("valid proof creates one exact tagged identity and a repeat check verifies SES DKIM", async () => {
  let created = false;
  let verified = false;
  const zone = "dkim.eu-central-1.amazonses.com";
  const sendFetch: typeof fetch = async (input, init) => {
    const url = new URL(input instanceof Request ? input.url : input);
    if (url.hostname.startsWith("sts.")) {
      return new Response(`<Account>${account}</Account>`);
    }
    if (init?.method === "POST") {
      assertEquals(created, false);
      assertEquals(url.pathname, "/v2/email/identities");
      assertEquals(JSON.parse(String(init.body)), {
        EmailIdentity: domain,
        Tags: [{ Key: "FestappPurpose", Value: "organizer-email" }],
      });
      created = true;
      return Response.json({});
    }
    assertEquals(url.pathname, `/v2/email/identities/${domain}`);
    if (!created) {
      return Response.json({ code: "NotFoundException" }, { status: 404 });
    }
    return Response.json({
      IdentityType: "DOMAIN",
      Tags: [{ Key: "FestappPurpose", Value: "organizer-email" }],
      VerifiedForSendingStatus: verified,
      DkimAttributes: {
        Tokens: tokens,
        SigningHostedZone: zone,
        SigningEnabled: true,
        Status: verified ? "SUCCESS" : "PENDING",
      },
    });
  };
  const expected = tokens.map((token) => ({
    name: `${token}._domainkey.${domain}`,
    value: `${token}.${zone}`,
  }));
  assertEquals(
    await provisionOrganizerEmailSender(
      domain,
      challenge,
      config,
      account,
      sendFetch,
      resolveTxt,
    ),
    {
      status: "dkim_pending",
      records: expected,
    },
  );
  verified = true;
  assertEquals(
    await provisionOrganizerEmailSender(
      domain,
      challenge,
      config,
      account,
      sendFetch,
      resolveTxt,
    ),
    {
      status: "verified",
      records: expected,
    },
  );
});

Deno.test("pre-existing untagged identities and unrelated SES accounts cannot be activated", async () => {
  const fetchExisting: typeof fetch = async (input, init) => {
    const url = new URL(input instanceof Request ? input.url : input);
    if (url.hostname.startsWith("sts.")) {
      return new Response(`<Account>${account}</Account>`);
    }
    assertEquals(init?.method, "GET");
    return Response.json({ IdentityType: "DOMAIN" });
  };
  assertEquals(
    await provisionOrganizerEmailSender(
      domain,
      challenge,
      config,
      account,
      fetchExisting,
      resolveTxt,
    ),
    {
      status: "domain_in_use",
    },
  );
  await assertRejects(
    () =>
      provisionOrganizerEmailSender(
        domain,
        challenge,
        config,
        "000000000000",
        fetchExisting,
        resolveTxt,
      ),
    Error,
    "account_identity_mismatch",
  );
});
