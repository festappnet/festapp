import {
  isFestappOrganizerSesIdentity,
  organizerSenderDnsMatches,
  organizerSesIdentityTag,
  type SesCredentials,
  sesDomainCanSend,
  SesFailure,
  sesRequest,
  verifySesAccount,
} from "../_shared/sesProvider.ts";

export const organizerGatewayPolicyName = "FestappOrganizerGateway";

function canonicalPolicy(value: unknown): string {
  return JSON.stringify(
    value,
    (_key, item) =>
      item && typeof item === "object" && !Array.isArray(item)
        ? Object.fromEntries(
          Object.entries(item).sort(([a], [b]) => a.localeCompare(b)),
        )
        : item,
  );
}

function policyMatches(value: unknown, expected: string): boolean {
  if (typeof value !== "string") return false;
  try {
    return canonicalPolicy(JSON.parse(value)) === expected;
  } catch {
    return false;
  }
}

async function ensureOrganizerSendingAuthorization(
  domain: string,
  config: SesCredentials,
  account: string,
  identity: Record<string, any>,
  path: string,
  readIdentity: () => Promise<Record<string, any>>,
  sendFetch: typeof fetch,
) {
  const policy = canonicalPolicy({
    Version: "2012-10-17",
    Statement: [{
      Sid: organizerGatewayPolicyName,
      Effect: "Allow",
      Principal: { AWS: `arn:aws:iam::${account}:user/festapp-email-gateway` },
      Action: "ses:SendEmail",
      Resource: `arn:aws:ses:${config.region}:${account}:identity/${domain}`,
      Condition: { StringLike: { "ses:FromAddress": `*@${domain}` } },
    }],
  });
  const existing = identity.Policies?.[organizerGatewayPolicyName];
  if (existing !== undefined) {
    if (!policyMatches(existing, policy)) {
      throw new SesFailure("dead", "organizer_sender_policy_conflict");
    }
    return;
  }
  try {
    await sesRequest(
      config,
      "POST",
      `${path}/policies/${organizerGatewayPolicyName}`,
      { Policy: policy },
      sendFetch,
    );
  } catch (error) {
    if (
      !(error instanceof SesFailure) || error.code !== "AlreadyExistsException"
    ) throw error;
  }
  const current = await readIdentity();
  if (
    current.IdentityType !== "DOMAIN" ||
    !isFestappOrganizerSesIdentity(current) ||
    !sesDomainCanSend(current) ||
    !policyMatches(current.Policies?.[organizerGatewayPolicyName], policy)
  ) {
    throw new SesFailure("retry", "organizer_sender_policy_unconfirmed");
  }
}

export async function provisionOrganizerEmailSender(
  domain: string,
  challenge: string,
  config: SesCredentials,
  account: string,
  sendFetch = fetch,
  resolveTxt = (name: string) => Deno.resolveDns(name, "TXT"),
) {
  if (
    domain.length > 253 ||
    !/^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$/
      .test(domain) ||
    /(^|\.)(festapp\.net|vstupenky\.online)$/.test(domain)
  ) throw new SesFailure("dead", "organizer_sender_invalid_domain");
  if (!await organizerSenderDnsMatches(domain, challenge, resolveTxt)) {
    return { status: "txt_pending" } as const;
  }
  await verifySesAccount(config, account, sendFetch);
  const path = `/v2/email/identities/${encodeURIComponent(domain)}`;
  const readIdentity = () => sesRequest(config, "GET", path, null, sendFetch);
  let identity;
  try {
    identity = await readIdentity();
  } catch (error) {
    if (!(error instanceof SesFailure) || error.code !== "NotFoundException") {
      throw error;
    }
    try {
      await sesRequest(config, "POST", "/v2/email/identities", {
        EmailIdentity: domain,
        Tags: [organizerSesIdentityTag],
      }, sendFetch);
    } catch (createError) {
      if (
        !(createError instanceof SesFailure) ||
        createError.code !== "AlreadyExistsException"
      ) throw createError;
    }
    identity = await readIdentity();
  }
  if (
    identity.IdentityType !== "DOMAIN" ||
    !isFestappOrganizerSesIdentity(identity)
  ) {
    return { status: "domain_in_use" } as const;
  }

  const { Tokens: tokens, SigningHostedZone: zone } = identity.DkimAttributes ??
    {};
  if (
    !Array.isArray(tokens) || tokens.length !== 3 ||
    new Set(tokens).size !== 3 ||
    !tokens.every((token) =>
      typeof token === "string" && /^[a-z0-9]{20,64}$/.test(token)
    ) ||
    typeof zone !== "string" ||
    !/^dkim(?:\.[a-z0-9-]+)*\.amazonses\.com$/.test(zone)
  ) throw new SesFailure("retry", "organizer_sender_dkim_unavailable");

  const verified = sesDomainCanSend(identity);
  if (verified) {
    await ensureOrganizerSendingAuthorization(
      domain,
      config,
      account,
      identity,
      path,
      readIdentity,
      sendFetch,
    );
  }
  return {
    status: verified ? "verified" : "dkim_pending",
    records: tokens.map((token: string) => ({
      name: `${token}._domainkey.${domain}`,
      value: `${token}.${zone}`,
    })),
  } as const;
}
