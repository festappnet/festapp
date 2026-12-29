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

function dkimRecords(
  domain: string,
  attributes?: Record<string, unknown> | null,
) {
  const { Tokens: tokens, SigningHostedZone: zone } = attributes ?? {};
  if (
    !Array.isArray(tokens) || tokens.length !== 3 ||
    new Set(tokens).size !== 3 ||
    !tokens.every((token) =>
      typeof token === "string" && /^[a-z0-9]{20,64}$/.test(token)
    ) ||
    typeof zone !== "string" ||
    !/^dkim(?:\.[a-z0-9-]+)*\.amazonses\.com$/.test(zone)
  ) throw new SesFailure("retry", "organizer_sender_dkim_unavailable");
  return tokens.map((token: string) => ({
    name: `${token}._domainkey.${domain}`,
    value: `${token}.${zone}`,
  }));
}

function dkimRestartKeyLength(identity: Record<string, any>) {
  const attributes = identity.DkimAttributes;
  const keyLength = attributes?.NextSigningKeyLength ??
    attributes?.CurrentSigningKeyLength;
  if (
    identity.IdentityType === "DOMAIN" &&
    isFestappOrganizerSesIdentity(identity) &&
    identity.VerifiedForSendingStatus === false &&
    Object.keys(identity.Policies ?? {}).length === 0 &&
    attributes?.Status === "FAILED" &&
    attributes.SigningAttributesOrigin === "AWS_SES" &&
    (keyLength === "RSA_2048_BIT" || keyLength === "RSA_1024_BIT")
  ) return keyLength;
  return null;
}

async function publishedDkimMatches(
  records: ReturnType<typeof dkimRecords>,
  resolveCname: (name: string) => Promise<string[]>,
): Promise<boolean> {
  const matches = await Promise.all(records.map(async ({ name, value }) => {
    try {
      const targets = await resolveCname(name);
      return targets.length === 1 &&
        targets[0].toLowerCase().replace(/\.$/, "") === value;
    } catch (error) {
      if (error instanceof Deno.errors.NotFound) return false;
      throw error;
    }
  }));
  return matches.every(Boolean);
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
  resolveCname = (name: string) => Deno.resolveDns(name, "CNAME"),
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

  let records = dkimRecords(domain, identity.DkimAttributes);
  const restartKeyLength = dkimRestartKeyLength(identity);
  if (
    restartKeyLength && await publishedDkimMatches(records, resolveCname)
  ) {
    // DNS lookups can take time. Recheck ownership, status and records before writing.
    const current = await readIdentity();
    if (
      current.IdentityType !== "DOMAIN" ||
      !isFestappOrganizerSesIdentity(current)
    ) return { status: "domain_in_use" } as const;
    const currentRecords = dkimRecords(domain, current.DkimAttributes);
    if (
      dkimRestartKeyLength(current) === restartKeyLength &&
      currentRecords.every(({ name, value }) =>
        records.some((record) => record.name === name && record.value === value)
      )
    ) {
      await sesRequest(
        config,
        "PUT",
        `${path}/dkim/signing`,
        {
          SigningAttributesOrigin: "AWS_SES",
          SigningAttributes: { NextSigningKeyLength: restartKeyLength },
        },
        sendFetch,
      );
      identity = await readIdentity();
      if (
        identity.IdentityType !== "DOMAIN" ||
        !isFestappOrganizerSesIdentity(identity)
      ) return { status: "domain_in_use" } as const;
      records = dkimRecords(domain, identity.DkimAttributes);
    } else {
      identity = current;
      records = currentRecords;
    }
  }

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
    records,
  } as const;
}
