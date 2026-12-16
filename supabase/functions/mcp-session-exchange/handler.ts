import { decodeJwt } from "npm:jose@6.1.3";
import { base64url, hash } from "../_shared/googleAuthProtocol.ts";
import { boundedRetryAfter } from "./retry-after.ts";
import { handleMcpManagement } from "./management.ts";
import type { Session, SupabaseClient } from "https://esm.sh/@supabase/supabase-js@2.58.0";
import type { McpTenant } from "./config.ts";
import { issueExistingUserSession } from "../_shared/issueExistingUserSession.ts";
import { accountAssuranceFailureStatus, type AccountAssuranceDecision } from "../_shared/accountAssurance.ts";

type Dependencies = { config: McpTenant; admin: SupabaseClient; makeAnon: () => SupabaseClient; fetch?: typeof fetch;
  assurance: (accessToken: string) => Promise<AccountAssuranceDecision>;
  issue?: typeof issueExistingUserSession; passkeyAuthOrigin?: string; redeemPasskey?: typeof fetch };

const opaque = /^[A-Za-z0-9_-]{43}$/;
const uuid = /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/;

async function passkeyVerifier(config: McpTenant, request: string, lease: string, sourceSession: string) {
  const encoder = new TextEncoder();
  const key = await crypto.subtle.importKey("raw", encoder.encode(config.brokerSecret),
    { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const scope = JSON.stringify(["festapp-delegated-passkey-v1", config.issuer, config.tenantId,
    config.tenantOrigin, config.organizationId, request, lease, sourceSession]);
  return base64url(new Uint8Array(await crypto.subtle.sign("HMAC", key, encoder.encode(scope))));
}

export async function handleMcpExchange(req: Request, deps: Dependencies): Promise<Response> {
  const { config, admin } = deps;
  const headers = { "Access-Control-Allow-Origin": config.tenantOrigin,
    "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info, x-festapp-mcp-issuer",
    "Access-Control-Expose-Headers": "Retry-After",
    "Access-Control-Allow-Methods": "POST, OPTIONS", "Vary": "Origin",
    "Cache-Control": "no-store", "Content-Type": "application/json" };
  const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers });
  let minted: Session | undefined;
  let transferred = false;
  let redeemedToken: string | undefined;
  let releasePasskey: (() => Promise<unknown>) | undefined;
  try {
    if (req.headers.get("origin") !== config.tenantOrigin ||
        new URL(config.tenantOrigin).protocol !== "https:" ||
        new URL(config.issuer).protocol !== "https:" || config.brokerSecret.length < 43) return json({ error: "forbidden" }, 403);
    if (req.method === "OPTIONS") return new Response(null, { status: 204, headers });
    if (req.method !== "POST") return json({ error: "invalid_request" }, 405);
    // Bound streamed bodies, including chunked requests. A valid consent with
    // 100 organizers, 100 occasions and all canonical scopes exceeds 8 KiB.
    const reader = req.body?.getReader();
    if (!reader) throw new Error();
    const chunks: Uint8Array[] = []; let size = 0;
    for (;;) {
      const { value, done } = await reader.read(); if (done) break;
      size += value.length; if (size > 16384) { await reader.cancel(); throw new Error(); }
      chunks.push(value);
    }
    const bytes = new Uint8Array(size); let offset = 0;
    for (const c of chunks) { bytes.set(c, offset); offset += c.length; }
    const body = JSON.parse(new TextDecoder().decode(bytes));
    if (["connections.list", "connections.revoke"].includes(body?.operation)) {
      return await handleMcpManagement(req, body, { config, admin, assurance: deps.assurance, fetch: deps.fetch }, json);
    }
    if (typeof body.request !== "string" || !opaque.test(body.request) || !["details", "approve", "cancel", "status", "abandonPasskey"].includes(body.operation)) throw new Error();
    const broker = async (payload: Record<string, unknown>) => {
      const result = await (deps.fetch ?? fetch)(`${config.issuer}/tenant-connection`, {
        method: "POST", redirect: "error", signal: AbortSignal.timeout(15000),
        headers: { "Content-Type": "application/json", "X-Festapp-Mcp-Broker": config.brokerSecret },
        body: JSON.stringify({ ...payload, request: body.request, tenantId: config.tenantId,
          tenantOrigin: config.tenantOrigin, organizationId: config.organizationId }),
      });
      if (result.status === 429) throw Object.assign(new Error(), { rateLimited: true, retryAfter: boundedRetryAfter(result.headers.get("Retry-After")) });
      if (!result.ok) throw new Error();
      return await result.json();
    };
    if (body.operation === "cancel") return json({ ...await broker({ operation: "cancel" }), issuer: config.issuer });
    const accessToken = req.headers.get("authorization")?.match(/^Bearer (.+)$/i)?.[1];
    if (!accessToken || accessToken.length > 8192) return json({ error: "authentication_required" }, 401);
    const { data, error } = await admin.auth.getUser(accessToken);
    if (error || !data.user) return json({ error: "authentication_required" }, 401);
    const assurance = await deps.assurance(accessToken);
    if (assurance !== "allowed") {
      return json({ error: assurance }, accountAssuranceFailureStatus(assurance));
    }
    if (["details", "status"].includes(body.operation)) return json(await broker({ operation: body.operation, accessToken }));
    if (body.operation === "abandonPasskey") {
      if (typeof body.passkey?.lease !== "string" || !opaque.test(body.passkey.lease)) throw new Error();
      const sourceSession = decodeJwt(accessToken).session_id;
      const live = await broker({ operation: "check", lease: body.passkey.lease, sourceSession });
      if (live.valid !== true || live.userId !== data.user.id) throw new Error();
      return json(await broker({ operation: "abandonPasskey", lease: body.passkey.lease, sourceSession }));
    }

    // Resolve from the verified actor before choosing a delegated sign-in method.
    const target = await admin.rpc("resolve_existing_user_session_v1", { p_user: data.user.id });
    if (target.error || target.data?.organization !== config.organizationId || !target.data.authEmail) throw new Error();
    const factors = data.user.factors?.filter(f => f.status === "verified" && f.factor_type === "totp") ?? [];
    const requiresMfa = data.user.factors?.some(f => f.status === "verified") ?? false;
    if (requiresMfa && (!factors.some(f => f.id === body.mfa?.factorId) ||
        typeof body.mfa?.code !== "string" || !/^\d{6}$/.test(body.mfa.code)))
      return json({ error: "mfa_required" }, 401);

    const delegatedAuth = deps.makeAnon();
    const completeMfa = async () => {
      const result = await delegatedAuth.auth.mfa.challengeAndVerify({ factorId: body.mfa.factorId, code: body.mfa.code });
      if (result.error || !result.data) throw new Error("mfa_required");
      const current = await delegatedAuth.auth.getSession();
      if (current.error || !current.data.session) throw new Error("mfa_required");
      return current.data.session;
    };
    const prepare = async (sourceSession?: string) => {
      const prepared = await broker({ operation: "prepare", accessToken, access: body.access, ...(sourceSession ? { sourceSession } : {}) });
      if (prepared.userId !== data.user.id || prepared.organizationId !== config.organizationId ||
        typeof prepared.lease !== "string" || (sourceSession && !opaque.test(prepared.lease))) throw new Error();
      return prepared.lease as string;
    };
    const validateContext = async (lease: string, sourceSession?: string) => {
      const current = await admin.auth.getUser(accessToken);
      if (current.error || current.data.user?.id !== data.user.id ||
          await deps.assurance(accessToken) !== "allowed") return false;
      const live = await broker({ operation: "check", lease, ...(sourceSession ? { sourceSession } : {}) });
      return live.valid === true && live.userId === data.user.id;
    };
    let lease: string;
    let passkeySource: string | undefined;
    if (target.data.requiresPasskey) {
      if (target.data.requiresPasskeyEnrollment) return json({ error: "passkey_enrollment_required" }, 403);
      const authOrigin = deps.passkeyAuthOrigin && new URL(deps.passkeyAuthOrigin);
      if (!authOrigin || authOrigin.protocol !== "https:" || authOrigin.origin !== deps.passkeyAuthOrigin) {
        return json({ error: "passkey_unavailable" }, 503);
      }
      // getUser and account assurance above established the identity and live
      // source session. Bind the independent ceremony to that session and consent.
      const sourceSession = decodeJwt(accessToken).session_id;
      if (typeof sourceSession !== "string" || !uuid.test(sourceSession)) throw new Error();
      passkeySource = sourceSession;
      if (body.passkey == null) {
        lease = await prepare(sourceSession);
        return json({ passkeyApproval: { lease, challenge: await hash(await passkeyVerifier(config, body.request, lease, sourceSession)) } });
      }
      const proof = body.passkey;
      if (typeof proof.code !== "string" || !opaque.test(proof.code) ||
          typeof proof.lease !== "string" || !opaque.test(proof.lease) ||
          !["web", "flutter-web"].includes(proof.platform)) throw new Error();
      lease = proof.lease;
      if (!await validateContext(lease, sourceSession)) throw new Error();
      releasePasskey = () => broker({ operation: "abandonPasskey", lease, sourceSession });
      const response = await (deps.redeemPasskey ?? fetch)(new URL("/auth/v1/festapp/passkey/sign-in/exchange", authOrigin), {
        method: "POST", redirect: "error", signal: AbortSignal.timeout(8000),
        headers: { "Content-Type": "application/json", Origin: config.tenantOrigin },
        body: JSON.stringify({ clientId: `${config.organizationId}:${proof.platform}:${config.tenantOrigin}`,
          organization: config.organizationId, code: proof.code,
          codeVerifier: await passkeyVerifier(config, body.request, lease, sourceSession) }),
      });
      if (!response.ok) throw new Error();
      const delegated = await response.json();
      redeemedToken = delegated.session?.access_token;
      if (!redeemedToken || typeof delegated.session?.refresh_token !== "string" ||
          delegated.userId !== data.user.id || delegated.organization !== config.organizationId ||
          decodeJwt(redeemedToken).session_id === sourceSession ||
          await deps.assurance(redeemedToken) !== "allowed") throw new Error();
      const installed = await delegatedAuth.auth.setSession({ access_token: redeemedToken, refresh_token: delegated.session.refresh_token });
      if (installed.error || installed.data.user?.id !== data.user.id || !installed.data.session) throw new Error();
      minted = requiresMfa ? await completeMfa() : installed.data.session;
      if (!await validateContext(lease, sourceSession) || await deps.assurance(minted.access_token) !== "allowed") throw new Error();
    } else {
      if (body.passkey != null) throw new Error();
      lease = await prepare();
      minted = await (deps.issue ?? issueExistingUserSession)(
        { targetUserId: data.user.id, expectedAuthEmail: target.data.authEmail }, admin, delegatedAuth, {
          purpose: "delegation",
          ...(requiresMfa ? { completeMfa } : {}),
          validateContext: () => validateContext(lease),
        });
    }
    const result = await broker({ operation: "complete", lease, ...(passkeySource ? { sourceSession: passkeySource } : {}),
      session: { access_token: minted.access_token, refresh_token: minted.refresh_token } });
    transferred = true;
    return json({ ...result, issuer: config.issuer });
  } catch (error) {
    const undelivered = minted?.access_token ?? redeemedToken;
    if (undelivered && !transferred) await admin.auth.admin.signOut(undelivered, "local").catch(() => undefined);
    if (!transferred) await releasePasskey?.().catch(() => undefined);
    if (error && typeof error === "object" && "rateLimited" in error && "retryAfter" in error) {
      const response = json({ error: "connection_unavailable" }, 429);
      response.headers.set("Retry-After", String(error.retryAfter));
      return response;
    }
    return json({ error: "connection_unavailable" }, 403);
  }
}
