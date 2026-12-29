import { assertEquals, assertRejects } from "jsr:@std/assert@1";
import {
  organizerGatewayPolicyName,
  provisionOrganizerEmailSender,
} from "./provision.ts";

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

Deno.test("TXT and DKIM activate exact gateway authorization once", async () => {
  let created = false;
  let verified = false;
  let policyText: string | undefined;
  let writes = 0;
  let useConflictingPolicy = false;
  const zone = "dkim.eu-central-1.amazonses.com";
  const sendFetch: typeof fetch = async (input, init) => {
    const url = new URL(input instanceof Request ? input.url : input);
    if (url.hostname.startsWith("sts.")) {
      return new Response(`<Account>${account}</Account>`);
    }
    if (
      init?.method === "POST" &&
      url.pathname.endsWith(`/policies/${organizerGatewayPolicyName}`)
    ) {
      assertEquals(verified, true);
      assertEquals(writes++, 0);
      assertEquals(
        url.pathname,
        `/v2/email/identities/${domain}/policies/${organizerGatewayPolicyName}`,
      );
      policyText = JSON.parse(String(init.body)).Policy;
      assertEquals(JSON.parse(policyText!), {
        Version: "2012-10-17",
        Statement: [{
          Sid: organizerGatewayPolicyName,
          Effect: "Allow",
          Principal: {
            AWS: `arn:aws:iam::${account}:user/festapp-email-gateway`,
          },
          Action: "ses:SendEmail",
          Resource:
            `arn:aws:ses:${config.region}:${account}:identity/${domain}`,
          Condition: { StringLike: { "ses:FromAddress": `*@${domain}` } },
        }],
      });
      return new Response(null, { status: 200 });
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
      Policies: policyText
        ? {
          [organizerGatewayPolicyName]: useConflictingPolicy
            ? "{}"
            : policyText,
        }
        : {},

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
  assertEquals(
    (await provisionOrganizerEmailSender(
      domain,
      challenge,
      config,
      account,
      sendFetch,
      resolveTxt,
    )).status,
    "verified",
  );
  useConflictingPolicy = true;
  await assertRejects(
    () =>
      provisionOrganizerEmailSender(
        domain,
        challenge,
        config,
        account,
        sendFetch,
        resolveTxt,
      ),
    Error,
    "organizer_sender_policy_conflict",
  );
  assertEquals(writes, 1);
});

Deno.test("restart failed Easy DKIM only after the current CNAME records are published", async () => {
  const zone = "dkim.eu-central-1.amazonses.com";
  const records = tokens.map((token) => ({
    name: `${token}._domainkey.${domain}`,
    value: `${token}.${zone}`,
  }));
  let status = "FAILED";
  let policies = {};
  let restarts = 0;
  const sendFetch: typeof fetch = (input, init) => {
    const url = new URL(input instanceof Request ? input.url : input);
    if (url.hostname.startsWith("sts.")) {
      return Promise.resolve(new Response(`<Account>${account}</Account>`));
    }
    if (init?.method === "PUT") {
      assertEquals(status, "FAILED");
      assertEquals(url.pathname, `/v2/email/identities/${domain}/dkim/signing`);
      assertEquals(JSON.parse(String(init.body)), {
        SigningAttributesOrigin: "AWS_SES",
        SigningAttributes: { NextSigningKeyLength: "RSA_2048_BIT" },
      });
      restarts++;
      status = "PENDING";
      return Promise.resolve(
        Response.json({ DkimStatus: status, DkimTokens: tokens }),
      );
    }
    assertEquals(init?.method, "GET");
    return Promise.resolve(Response.json({
      IdentityType: "DOMAIN",
      Tags: [{ Key: "FestappPurpose", Value: "organizer-email" }],
      VerifiedForSendingStatus: false,
      Policies: policies,
      DkimAttributes: {
        Tokens: tokens,
        SigningHostedZone: zone,
        SigningEnabled: true,
        SigningAttributesOrigin: "AWS_SES",
        NextSigningKeyLength: "RSA_2048_BIT",
        Status: status,
      },
    }));
  };
  const publishedCname = (name: string) =>
    Promise.resolve([
      `${records.find((record) => record.name === name)!.value}.`,
    ]);
  const checkSender = (resolveCname: typeof publishedCname) =>
    provisionOrganizerEmailSender(
      domain,
      challenge,
      config,
      account,
      sendFetch,
      resolveTxt,
      resolveCname,
    );
  const pending = { status: "dkim_pending", records } as const;
  assertEquals(
    await checkSender(() => Promise.resolve(["unrelated.example."])),
    pending,
  );
  assertEquals(restarts, 0);
  policies = { [organizerGatewayPolicyName]: "{}" };
  assertEquals(await checkSender(publishedCname), pending);
  assertEquals(restarts, 0);

  policies = {};
  assertEquals(await checkSender(publishedCname), pending);
  assertEquals(await checkSender(publishedCname), pending);
  assertEquals(restarts, 1);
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
