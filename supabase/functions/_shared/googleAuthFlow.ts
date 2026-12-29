import {
  awaitEmailAccepted,
  emailRpc,
  prepareAccountEmail,
} from "./emailQueueClient.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2.58.0";
import { decodeJwt } from "npm:jose@6.1.3";
import {
  base64url,
  encryptedProof,
  hash,
  mailboxHash,
  randomSecret,
  requireSecret,
  validateGoogleToken,
} from "./googleAuthProtocol.ts";
import { issueExistingUserSession } from "./issueExistingUserSession.ts";

const responseHeaders = {
  "Cache-Control": "no-store",
  "Referrer-Policy": "no-referrer",
  "X-Content-Type-Options": "nosniff",
};
const publicErrors = new Set([
  "mfa_required",
  "passkey_required",
  "passkey_enrollment_required",
  "provider_cancelled",
  "attempt_expired",
  "invalid_provider_proof",
  "account_proof_failed",
  "registration_disabled",
  "identity_already_linked",
  "account_identity_inconsistent",
  "auth_temporarily_unavailable",
  "provider_unavailable",
  "mailbox_proof_required",
  "profile_required",
  "rate_limited",
]);
const boundedFetch: typeof fetch = (input, init) =>
  fetch(input, { ...init, signal: AbortSignal.timeout(8000) });
const options = {
  auth: {
    persistSession: false,
    autoRefreshToken: false,
    detectSessionInUrl: false,
  },
  global: { fetch: boundedFetch },
};
const makeAdmin = () =>
  createClient(
    Deno.env.get("SUPABASE_URL")!,
    Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
    options,
  );
const makeAnon = () =>
  createClient(
    Deno.env.get("SUPABASE_URL")!,
    Deno.env.get("SUPABASE_ANON_KEY")!,
    options,
  );

function webAuthnIngress(): string | null {
  const value = Deno.env.get("GOOGLE_AUTH_WEBAUTHN_INGRESS");
  if (!value) return null;
  try {
    const url = new URL(value);
    if (url.protocol === "https:" && url.origin === value) return url.origin;
  } catch {
    throw new Error("provider_unavailable");
  }
  throw new Error("provider_unavailable");
}

async function webAuthnProof(
  ingress: string,
  origin: string,
  token: string,
  factor: string,
  operation: "challenge" | "verify",
  body: object,
) {
  if (!/^[0-9a-f-]{36}$/.test(factor)) throw new Error("account_proof_failed");
  const response = await boundedFetch(`${ingress}/auth/v1/factors/${factor}/${operation}`, {
    method: "POST",
    redirect: "error",
    headers: {
      Authorization: `Bearer ${token}`,
      apikey: Deno.env.get("SUPABASE_ANON_KEY")!,
      "Content-Type": "application/json",
      Origin: origin,
    },
    body: JSON.stringify(body),
  });
  if (!response.ok) throw new Error("account_proof_failed");
  return await response.json();
}
type Attempt = {
  id: string;
  organization: number;
  status: string;
  challenge: string;
  state_hash: string;
  nonce_hash: string;
  browser_hash: string;
  verifier_encrypted: string;
  expires_at: string;
  origin: string;
  redirectUri: string;
  target_user: string;
  issuer: string;
  subject: string;
  email: string;
  proposed_name: string;
  mailbox_verified: boolean;
  mailbox_tries: number;
  intent: string;
  mfa_user: string;
  mfa_session_encrypted: string;
};
function json(body: unknown, origin?: string, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      ...responseHeaders,
      "Content-Type": "application/json",
      ...(origin
        ? {
          "Access-Control-Allow-Origin": origin,
          "Vary": "Origin",
          "Access-Control-Allow-Headers":
            "content-type,apikey,x-client-info,authorization",
          "Access-Control-Allow-Methods": "POST,OPTIONS",
        }
        : {}),
    },
  });
}
function config() {
  const clientId = Deno.env.get("GOOGLE_OIDC_CLIENT_ID"),
    clientSecret = Deno.env.get("GOOGLE_OIDC_CLIENT_SECRET");
  const callback = Deno.env.get("GOOGLE_OIDC_CALLBACK_URL"),
    encryption = Deno.env.get("GOOGLE_AUTH_ENCRYPTION_KEY");
  if (
    !clientId || !clientSecret || !callback?.startsWith("https://") ||
    !/^[0-9a-f]{64}$/i.test(encryption ?? "") ||
    !/^[0-9a-f]{64}$/i.test(Deno.env.get("GOOGLE_AUTH_MAILBOX_HMAC_KEY") ?? "")
  ) throw new Error("provider_unavailable");
  return { clientId, clientSecret, callback, encryption: encryption! };
}
async function transition(
  admin: ReturnType<typeof makeAdmin>,
  op: string,
  attempt: string,
  secret: string,
  payload: Record<string, unknown> = {},
): Promise<Attempt> {
  const { data, error } = await admin.rpc("google_auth_transition_v1", {
    p_operation: op,
    p_attempt: attempt,
    p_secret_hash: secret,
    p_payload: payload,
  });
  if (error || !data) {
    throw new Error(
      publicErrors.has(error?.message ?? "")
        ? error!.message
        : "auth_temporarily_unavailable",
    );
  }
  return data;
}
async function rate(
  admin: ReturnType<typeof makeAdmin>,
  key: string,
  family: "source" | "client" | "global" | "attempt" | "proof" = "source",
) {
  const { data, error } = await admin.rpc("consume_auth_abuse_v1", {
    p_key_hash: Array.from(
      new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(key))),
      byte => byte.toString(16).padStart(2, "0"),
    ).join(""),
    p_family: `google.${family}`,
  });
  if (error || data !== true) throw new Error("rate_limited");
}
function cookieName(id: string) {
  return `__Host-festapp-google-${id}`;
}
function readCookie(req: Request, id: string) {
  return (req.headers.get("cookie") ?? "").split(";").map((v) => v.trim()).find(
    (v) => v.startsWith(`${cookieName(id)}=`),
  )?.split("=")[1] ?? "";
}
async function confirmAndroidGoogleProof(
  admin: ReturnType<typeof makeAdmin>,
  cfg: ReturnType<typeof config>,
  client: { platform: string; native_google_android_client_id: string | null },
  stored: Attempt,
  idToken: unknown,
): Promise<string> {
  const androidClientId = client.native_google_android_client_id;
  if (client.platform !== "android" || !androidClientId) {
    throw new Error("provider_unavailable");
  }
  if (
    stored.status !== "bootstrapped" || stored.intent === "unlink" ||
    typeof idToken !== "string" || !idToken || idToken.length > 6144
  ) throw new Error("invalid_provider_proof");

  const proof = JSON.parse(
    await encryptedProof(stored.verifier_encrypted, cfg.encryption, true),
  );
  if (proof.androidClientId !== androidClientId) {
    throw new Error("invalid_provider_proof");
  }
  let claims: Awaited<ReturnType<typeof validateGoogleToken>>;
  try {
    claims = await validateGoogleToken(
      idToken, cfg.clientId, stored.nonce_hash, undefined, androidClientId,
    );
  } catch {
    throw new Error("invalid_provider_proof");
  }
  const handoffHash = await hash(randomSecret());
  await transition(admin, "provider", stored.id, stored.state_hash, {
    ...claims,
    browserHash: stored.browser_hash,
    handoffHash,
  });
  return handoffHash;
}

export async function handleGoogleAuth(
  endpoint: "start" | "callback" | "complete",
  req: Request,
): Promise<Response> {
  let allowedOrigin: string | undefined;
  try {
    const cfg = config(), admin = makeAdmin(), url = new URL(req.url);
    if (endpoint === "start" && req.method === "GET") {
      const id = url.searchParams.get("attempt")!;
      if (!/^[0-9a-f-]{36}$/.test(id)) {
        throw new Error("invalid_provider_proof");
      }
      if (
        (req.headers.get("cookie")?.match(/__Host-festapp-google-/g)?.length ??
          0) >= 5
      ) throw new Error("rate_limited");
      const browser = randomSecret();
      const a = await transition(
        admin,
        "bootstrap",
        id,
        await hash(requireSecret(url.searchParams.get("bootstrap"))),
        { browserHash: await hash(browser) },
      );
      const proof = JSON.parse(
        await encryptedProof(a.verifier_encrypted, cfg.encryption, true),
      );
      const google = new URL("https://accounts.google.com/o/oauth2/v2/auth");
      google.search = new URLSearchParams({
        client_id: cfg.clientId,
        redirect_uri: cfg.callback,
        response_type: "code",
        scope: "openid email profile",
        state: proof.state,
        nonce: proof.nonce,
        code_challenge: await hash(proof.verifier),
        code_challenge_method: "S256",
        prompt: "select_account",
      }).toString();
      return new Response(null, {
        status: 303,
        headers: {
          ...responseHeaders,
          Location: google.href,
          "Set-Cookie": `${
            cookieName(id)
          }=${browser}; Secure; HttpOnly; SameSite=Lax; Path=/; Max-Age=600`,
        },
      });
    }
    if (endpoint === "callback") {
      if (req.method !== "GET") {
        return json({ error: "invalid_provider_proof" }, undefined, 405);
      }
      const stateHash = await hash(
        requireSecret(url.searchParams.get("state")),
      );
      const { data: stored, error } = await admin.from(
        "external_login_attempts",
      ).select("*").eq("state_hash", stateHash).eq("status", "bootstrapped")
        .single();
      if (
        error || !stored ||
        new Date(stored.expires_at).getTime() <= Date.now() ||
        stored.browser_hash !==
          await hash(requireSecret(readCookie(req, stored.id)))
      ) throw new Error("invalid_provider_proof");
      await rate(admin, `callback:${stored.id}`, "proof");
      const { data: client } = await admin.from("external_login_clients")
        .select("*").eq("client_id", stored.client_id).eq("enabled", true)
        .single();
      if (!client) throw new Error("provider_unavailable");
      const proof = JSON.parse(
        await encryptedProof(stored.verifier_encrypted, cfg.encryption, true),
      );
      if (proof.androidClientId != null) {
        throw new Error("invalid_provider_proof");
      }
      const redirect = new URL(client.redirect_uri);
      if (
        proof.browserReturn === true && client.platform === "flutter-web" &&
        redirect.href === client.origin + "/app/google-auth"
      ) {
        redirect.pathname = "/app/web-google-auth";
      }
      redirect.searchParams.set("google_attempt", stored.id);
      if (url.searchParams.has("error")) {
        await admin.from("external_login_attempts").update({
          status: "failed",
          verifier_encrypted: null,
        }).eq("id", stored.id).eq("status", "bootstrapped");
        redirect.searchParams.set("google_error", "provider_cancelled");
      } else {
        const code = url.searchParams.get("code");
        if (!code || code.length > 4096) {
          throw new Error("invalid_provider_proof");
        }
        const response = await boundedFetch(
          "https://oauth2.googleapis.com/token",
          {
            method: "POST",
            body: new URLSearchParams({
              code,
              client_id: cfg.clientId,
              client_secret: cfg.clientSecret,
              redirect_uri: cfg.callback,
              grant_type: "authorization_code",
              code_verifier: proof.verifier,
            }),
          },
        );
        const token = await response.json();
        if (!response.ok || typeof token.id_token !== "string") {
          throw new Error("invalid_provider_proof");
        }
        const claims = await validateGoogleToken(
          token.id_token,
          cfg.clientId,
          stored.nonce_hash,
        );
        const handoff = randomSecret();
        await transition(admin, "provider", stored.id, stateHash, {
          ...claims,
          browserHash: stored.browser_hash,
          handoffHash: await hash(handoff),
        });
        redirect.searchParams.set("google_code", handoff);
      }
      return new Response(null, {
        status: 303,
        headers: {
          ...responseHeaders,
          Location: redirect.href,
          "Set-Cookie": `${
            cookieName(stored.id)
          }=; Secure; HttpOnly; SameSite=Lax; Path=/; Max-Age=0`,
        },
      });
    }
    // Preflight must use the same exact client registry; no wildcard CORS.
    if (req.method === "OPTIONS") {
      const origin = req.headers.get("origin");
      const { data } = await admin.from("external_login_clients").select(
        "client_id",
      ).eq("origin", origin).eq("enabled", true).limit(1);
      return data?.length
        ? json({}, origin!, 200)
        : json({ error: "provider_unavailable" }, undefined, 403);
    }
    if (req.method !== "POST") {
      return json({ error: "invalid_provider_proof" }, undefined, 405);
    }
    const reader = req.body?.getReader();
    if (!reader) throw new Error("invalid_provider_proof");
    const chunks: Uint8Array[] = [];
    let size = 0;
    for (;;) {
      const { value, done } = await reader.read();
      if (done) break;
      size += value.byteLength;
      if (size > 8192) {
        await reader.cancel();
        throw new Error("invalid_provider_proof");
      }
      chunks.push(value);
    }
    const bytes = new Uint8Array(size);
    let offset = 0;
    for (const chunk of chunks) {
      bytes.set(chunk, offset);
      offset += chunk.length;
    }
    const body = JSON.parse(new TextDecoder().decode(bytes));
    const { data: client } = await admin.from("external_login_clients").select(
      "*",
    ).eq("client_id", body.clientId).eq("enabled", true).single();
    if (
      !client || client.organization !== body.organization ||
      req.headers.get("origin") !== client.origin
    ) throw new Error("provider_unavailable");
    allowedOrigin = client.origin;
    // Global/client/attempt limits also apply when forwarded IP is unavailable.
    // Only a gateway-owned trusted header may be configured as an extra key.
    await rate(admin, `global:${endpoint}`, "global");
    await rate(admin, `${endpoint}:${client.client_id}`, "client");
    const ipHeader = Deno.env.get("GOOGLE_AUTH_TRUSTED_IP_HEADER");
    if (ipHeader) {
      await rate(
        admin,
        `${endpoint}:${req.headers.get(ipHeader) ?? "unknown"}`,
      );
    }
    if (endpoint === "start") {
      if (body.operation === "identity_status") {
        const token = req.headers.get("authorization")?.replace(
          /^Bearer /i,
          "",
        );
        if (!token) throw new Error("account_proof_failed");
        const { data, error } = await admin.auth.getUser(token);
        if (error || !data.user) throw new Error("account_proof_failed");
        const { data: target } = await admin.rpc(
          "resolve_existing_user_session_v1",
          { p_user: data.user.id },
        );
        if (!target || target.organization !== client.organization) {
          throw new Error("account_proof_failed");
        }
        const { data: link } = await admin.from("external_login_identities")
          .select("user_id").eq("organization", client.organization).eq(
            "user_id",
            data.user.id,
          ).limit(1);
        return json({ enabled: true, linked: !!link?.length }, allowedOrigin);
      }
      if (body.operation === "capability") {
        return json({ enabled: true }, allowedOrigin);
      }
      const intent = body.intent === "unlink" ? "unlink" : "login";
      const androidClientId =
        body.nativeAndroid === true && client.platform === "android" &&
          intent === "login"
          ? client.native_google_android_client_id
          : null;
      const challenge = requireSecret(body.challenge), id = crypto.randomUUID();
      const state = randomSecret(),
        nonce = randomSecret(),
        verifier = randomSecret(),
        bootstrap = randomSecret();
      const bootstrapHash = await hash(bootstrap);
      await transition(admin, "start", id, bootstrapHash, {
        intent,
        clientId: client.client_id,
        organization: client.organization,
        origin: client.origin,
        challenge,
        stateHash: await hash(state),
        nonceHash: await hash(nonce),
        verifierEncrypted: await encryptedProof(
          JSON.stringify({
            state,
            nonce,
            verifier,
            ...(androidClientId ? { androidClientId } : {}),
            browserReturn: client.platform === "flutter-web" &&
              body.browserReturn === true,
          }),
          cfg.encryption,
        ),
      });
      if (androidClientId) {
        // The native attempt is bootstrapped by the broker. The browser
        // cookie secret and bootstrap URL are never issued to this client.
        await transition(admin, "bootstrap", id, bootstrapHash, {
          browserHash: await hash(randomSecret()),
        });
        return json({ attempt: id, nonce, serverClientId: cfg.clientId }, allowedOrigin);
      }
      const start = new URL(
        cfg.callback.replace(/google-auth-callback$/, "google-auth-start"),
      );
      start.search = new URLSearchParams({ attempt: id, bootstrap }).toString();
      return json({ attempt: id, url: start.href }, allowedOrigin);
    }
    if (!/^[0-9a-f-]{36}$/.test(body.attempt)) {
      throw new Error("invalid_provider_proof");
    }
    await rate(admin, `attempt:${body.attempt}`, "attempt");
    const challenge = await hash(requireSecret(body.verifier)),
      continuation = randomSecret();
    const { data: stored } = await admin.from("external_login_attempts").select(
      "*",
    ).eq("id", body.attempt).eq("client_id", client.client_id).single();
    if (!stored || new Date(stored.expires_at).getTime() <= Date.now()) {
      throw new Error("attempt_expired");
    }
    if (stored.challenge !== challenge) {
      throw new Error("invalid_provider_proof");
    }
    let a: Attempt;
    const nativeClaim = body.operation === "native_claim";
    let secret = nativeClaim
      ? await confirmAndroidGoogleProof(admin, cfg, client, stored, body.idToken)
      : await hash(requireSecret(body.code ?? body.continuation));
    const payload = { challenge, continuationHash: await hash(continuation) };
    if (body.operation === "claim" || nativeClaim) {
      a = await transition(admin, "claim", stored.id, secret, payload);
      if (a.target_user) {
        const { data: target, error } = await admin.rpc("resolve_existing_user_session_v1", { p_user: a.target_user });
        if (error || target?.organization !== a.organization) throw new Error("account_identity_inconsistent");
        if (target.requiresPasskey) throw new Error(target.requiresPasskeyEnrollment ? "passkey_enrollment_required" : "passkey_required");
      }
    } else {
      if (stored.continuation_hash !== secret) {
        throw new Error("invalid_provider_proof");
      }
      if (body.operation === "prove_existing") {
        if (
          typeof body.email !== "string" || body.email.length > 254 ||
          typeof body.password !== "string" || !body.password ||
          body.password.length > 1024
        ) throw new Error("account_proof_failed");
        const { data: target, error } = await admin.rpc(
          "google_auth_resolve_account_v1",
          { p_organization: client.organization, p_raw_email: body.email },
        );
        if (error?.message === "rate_limited") throw new Error("rate_limited");
        if (error || !target) throw new Error("account_proof_failed");
        const proofClient = makeAnon();
        const proof = await proofClient.auth.signInWithPassword({
          email: target.authEmail,
          password: body.password,
        });
        if (proof.error || proof.data.user?.id !== target.userId) {
          throw new Error("account_proof_failed");
        }
        const current = await admin.rpc("resolve_existing_user_session_v1", { p_user: target.userId });
        if (current.error || current.data?.organization !== client.organization || current.data?.userId !== target.userId) {
          await proofClient.auth.signOut({ scope: "local" });
          throw new Error("account_proof_failed");
        }
        if (current.data.requiresPasskey) {
          await proofClient.auth.signOut({ scope: "local" });
          throw new Error(current.data.requiresPasskeyEnrollment ? "passkey_enrollment_required" : "passkey_required");
        }
        const factors = proof.data.user.factors?.filter((f) =>
          f.status === "verified"
        ) ?? [];
        if (target.requiresMfa && !factors.length) {
          await proofClient.auth.signOut({ scope: "local" });
          throw new Error("mfa_required");
        }
        if (factors.length) {
          const securityKey = body.supportsWebAuthn === true
            ? factors.find((f) => f.factor_type === "webauthn")
            : undefined;
          const session = proof.data.session;
          let requestOptions: unknown;
          try {
            if (!session) throw new Error("account_proof_failed");
            const totp = factors.find((f) => f.factor_type === "totp");
            const ingress = !totp && securityKey ? webAuthnIngress() : null;
            const factor = totp ?? (ingress ? securityKey : undefined) ??
              factors.find((f) => f.factor_type === "phone");
            if (!factor) throw new Error("mfa_required");
            const securityKeySelected = factor.factor_type === "webauthn";
            let challengeId: string;
            if (securityKeySelected && ingress) {
              const result = await webAuthnProof(ingress, client.origin, session.access_token, factor.id, "challenge", {});
              if (result.webauthn?.type !== "request" || !result.webauthn.credential_options?.publicKey) {
                throw new Error("account_proof_failed");
              }
              challengeId = result.id;
              requestOptions = result.webauthn.credential_options.publicKey;
            } else {
              const result = await proofClient.auth.mfa.challenge(factor.factor_type === "phone"
                ? { factorId: factor.id, channel: "sms" } : { factorId: factor.id });
              if (result.error) throw new Error("account_proof_failed");
              challengeId = result.data.id;
            }
            if (!/^[0-9a-f-]{36}$/.test(challengeId)) throw new Error("account_proof_failed");
            a = await transition(admin, "mfa_begin", stored.id, secret, {
              ...payload,
              provenUser: target.userId,
              sessionEncrypted: await encryptedProof(
                JSON.stringify({
                  access_token: session.access_token,
                  refresh_token: session.refresh_token,
                  factorId: factor.id,
                  challengeId,
                  ...(securityKeySelected
                    ? { method: "webauthn", ingress, origin: client.origin }
                    : { method: "code" }),
                }),
                cfg.encryption,
              ),
            });
          } catch (error) {
            await proofClient.auth.signOut({ scope: "local" });
            throw error;
          }
          return json(
            { status: "needs_mfa", continuation, intent: a.intent,
              ...(requestOptions ? { mfaMethod: "webauthn", webAuthnOptions: requestOptions } : {}) },
            allowedOrigin,
          );
        }
        await proofClient.auth.signOut({ scope: "local" });
        a = await transition(
          admin,
          stored.intent === "unlink" ? "unlink" : "link",
          stored.id,
          secret,
          { ...payload, provenUser: target.userId },
        );
      } else if (body.operation === "mfa_verify") {
        if (stored.status !== "awaiting_mfa") throw new Error("account_proof_failed");
        await rate(admin, `mfa:${stored.id}`, "proof");
        const proof = JSON.parse(
          await encryptedProof(
            stored.mfa_session_encrypted,
            cfg.encryption,
            true,
          ),
        );
        const proofClient = makeAnon();
        const installed = await proofClient.auth.setSession({
          access_token: proof.access_token,
          refresh_token: proof.refresh_token,
        });
        if (installed.error || installed.data.user?.id !== stored.mfa_user || !installed.data.session) {
          throw new Error("account_proof_failed");
        }
        let verifiedSession: { access_token: string; refresh_token: string };
        if (proof.method === "webauthn") {
          const ingress = webAuthnIngress();
          if (!ingress || ingress !== proof.ingress || client.origin !== proof.origin ||
            !body.mfaAssertion || typeof body.mfaAssertion !== "object" || Array.isArray(body.mfaAssertion)) {
            throw new Error("account_proof_failed");
          }
          const result = await webAuthnProof(ingress, client.origin, installed.data.session.access_token, proof.factorId, "verify", {
            challenge_id: proof.challengeId,
            webauthn: { type: "request", credential_response: body.mfaAssertion },
          });
          const upgraded = await proofClient.auth.setSession(result);
          const sessionId = decodeJwt(installed.data.session.access_token).session_id;
          if (upgraded.error || upgraded.data.user?.id !== stored.mfa_user || !upgraded.data.session ||
            typeof sessionId !== "string" || decodeJwt(upgraded.data.session.access_token).session_id !== sessionId) {
            await proofClient.auth.signOut({ scope: "local" });
            throw new Error("account_proof_failed");
          }
          verifiedSession = upgraded.data.session;
        } else {
          if (typeof body.mfaCode !== "string" || !/^\d{6}$/.test(body.mfaCode)) {
            throw new Error("account_proof_failed");
          }
          const verified = await proofClient.auth.mfa.verify({
            factorId: proof.factorId, challengeId: proof.challengeId, code: body.mfaCode,
          });
          if (verified.error || verified.data.user.id !== stored.mfa_user) throw new Error("account_proof_failed");
          verifiedSession = verified.data;
        }
        const assurance = await proofClient.auth.mfa
          .getAuthenticatorAssuranceLevel();
        if (
          assurance.error || assurance.data.currentLevel !== "aal2"
        ) {
          await proofClient.auth.signOut({ scope: "local" });
          throw new Error("account_proof_failed");
        }
        try {
          const policy = await proofClient.rpc("get_account_assurance_v1", { p_organization: stored.organization });
          const legacyWithoutAssurance = proof.method !== "webauthn" && policy.error?.code === "PGRST202";
          if (policy.data === "passkey_required" || policy.data === "passkey_enrollment_required") {
            throw new Error(policy.data);
          }
          if (!legacyWithoutAssurance && (policy.error || policy.data !== "allowed")) {
            throw new Error("account_proof_failed");
          }
          await transition(admin, "mfa_proven", stored.id, secret, {
            challenge,
            provenUser: stored.mfa_user,
          });
          a = await transition(
            admin,
            stored.intent === "unlink" ? "unlink" : "link",
            stored.id,
            secret,
            { ...payload, provenUser: stored.mfa_user },
          );
          if (a.status === "consumed") {
            await proofClient.auth.signOut({ scope: "local" });
            return json({ status: "unlinked" }, allowedOrigin);
          }
          const issuing = await transition(
            admin,
            "issue",
            stored.id,
            await hash(continuation),
            { challenge },
          );
          await transition(
            admin,
            "finish",
            issuing.id,
            await hash(continuation),
            { challenge },
          );
          return json({
            status: "authenticated",
            session: {
              access_token: verifiedSession.access_token,
              refresh_token: verifiedSession.refresh_token,
            },
            userId: stored.mfa_user,
            organization: stored.organization,
          }, allowedOrigin);
        } catch (error) {
          await proofClient.auth.signOut({ scope: "local" });
          throw error;
        }
      } else if (body.operation === "register") {
        const profile = body.profile;
        if (
          !profile || typeof profile.name !== "string" ||
          typeof profile.surname !== "string"
        ) throw new Error("profile_required");
        a = await transition(admin, "register", stored.id, secret, {
          ...payload,
          profile: {
            name: profile.name.trim().slice(0, 100),
            surname: profile.surname.trim().slice(0, 100),
          },
          consent: body.consent === true,
          password: randomSecret(),
          unitTitle: body.unitTitle === "My events" ? "My events" : "Moje akce",
        });
      } else if (body.operation === "mailbox_send") {
        a = stored as Attempt;
        const codeBytes = crypto.getRandomValues(new Uint32Array(1));
        const code = String(codeBytes[0] % 1_000_000).padStart(6, "0");
        const digest = await mailboxHash(
          stored.id,
          code,
          Deno.env.get("GOOGLE_AUTH_MAILBOX_HMAC_KEY") ?? "",
        );
        const snapshot = await prepareAccountEmail({
          to: a.email,
          context: { organization: a.organization },
          template: {
            id: null,
            subject: "FestApp - ověření e-mailu",
            html:
              `<p>Ověřovací kód: <strong>${code}</strong></p><p>Kód platí nejvýše 10 minut.</p>`,
          },
          substitutions: {},
        });
        const queued = await emailRpc("enqueue_account_email", {
          p_operation: "google_mailbox",
          p_domain: {
            attempt_id: stored.id,
            secret_hash: secret,
            payload: { ...payload, mailboxHash: digest },
          },
          p_context: { organization: a.organization },
          p_recipient: a.email,
          ...snapshot,
          p_dedupe: `google-mailbox:${stored.id}`,
          p_code: "",
          p_expires: new Date(Date.now() + 600000).toISOString(),
        });
        if (queued.domain) a = queued.domain;
        await awaitEmailAccepted(queued.message_id);
        return json({
          status: "needs_profile",
          continuation: body.continuation,
          email: a.email,
          name: a.proposed_name,
          mailboxRequired: true,
          mailboxSent: true,
        }, allowedOrigin);
      } else if (body.operation === "mailbox_verify") {
        if (
          typeof body.mailboxCode !== "string" ||
          !/^\d{6}$/.test(body.mailboxCode)
        ) throw new Error("invalid_provider_proof");
        a = await transition(admin, "mailbox_verify", stored.id, secret, {
          ...payload,
          mailboxHash: await mailboxHash(
            stored.id,
            body.mailboxCode,
            Deno.env.get("GOOGLE_AUTH_MAILBOX_HMAC_KEY") ?? "",
          ),
        });
      } else throw new Error("invalid_provider_proof");
    }
    if (a.status === "consumed") {
      return json({ status: "unlinked" }, allowedOrigin);
    }
    secret = await hash(continuation);
    if (a.status === "ready") {
      a = await transition(admin, "issue", a.id, secret, { challenge });
      const { data: target } = await admin.rpc(
        "resolve_existing_user_session_v1",
        { p_user: a.target_user },
      );
      if (!target || target.organization !== a.organization) {
        throw new Error("account_identity_inconsistent");
      }
      const session = await issueExistingUserSession(
        { targetUserId: a.target_user, expectedAuthEmail: target.authEmail },
        admin,
        makeAnon(),
        {
          validateContext: async () => {
            const { data } = await admin.from("external_login_identities")
              .select("user_id").eq("organization", a.organization).eq(
                "subject",
                a.subject,
              ).eq("issuer", a.issuer).eq("user_id", a.target_user).single();
            return !!data;
          },
          useSession: async () => {
            await transition(admin, "finish", a.id, secret, { challenge });
          },
        },
      );
      return json({
        status: "authenticated",
        session: {
          access_token: session.access_token,
          refresh_token: session.refresh_token,
        },
        userId: session.user.id,
        organization: a.organization,
      }, allowedOrigin);
    }
    return json({
      status: a.status === "awaiting_profile"
        ? "needs_profile"
        : "needs_account_proof",
      continuation,
      email: a.email,
      name: a.proposed_name,
      mailboxRequired: !a.mailbox_verified,
      intent: a.intent,
      mailboxAttemptsRemaining: 5 - a.mailbox_tries,
    }, allowedOrigin);
  } catch (error) {
    const code = error instanceof Error && publicErrors.has(error.message)
      ? error.message
      : "auth_temporarily_unavailable";
    return json(
      { error: code },
      allowedOrigin,
      code === "rate_limited" ? 429 : 400,
    );
  }
}
