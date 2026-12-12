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

export async function provisionOrganizerEmailSender(
  domain: string,
  challenge: string,
  config: SesCredentials,
  account: string,
  sendFetch = fetch,
  resolveTxt = (name: string) => Deno.resolveDns(name, "TXT"),
) {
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

  return {
    status: sesDomainCanSend(identity) ? "verified" : "dkim_pending",
    records: tokens.map((token: string) => ({
      name: `${token}._domainkey.${domain}`,
      value: `${token}.${zone}`,
    })),
  } as const;
}
