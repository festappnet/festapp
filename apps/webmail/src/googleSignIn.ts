import { newsletterUrl, positiveId } from './newsletterApi';
import { mailHash, parseMailHash } from './mailRoute';
import type { Connection } from './api';
import { MailError } from './notice';
import { m } from './paraglide/messages.js';
import { authChannel, base64Url, type JsonOptions } from './passkey';

const STORAGE_KEY = 'festapp-mail/google-attempt-v1';
const OPAQUE = /^[A-Za-z0-9_-]{43}$/;
const UUID = /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/i;

type Pending = { attempt: string; organization: number; verifier: string; expires: number; mailHash?: string; newsletter?: { unit?: number; form?: number } };
export type GoogleCallback = { organization: number; pending?: Pending; code?: string; cancelled: boolean };
export type GoogleStep = {
  status: 'needs_account_proof'; continuation: string; email: string;
} | {
  status: 'needs_mfa'; continuation: string; webAuthnOptions?: JsonOptions;
};
export type GoogleProof =
  { operation: 'prove_existing'; email: string; password: string; supportsWebAuthn: boolean } |
  { operation: 'mfa_verify'; mfaCode: string } |
  { operation: 'mfa_verify'; mfaAssertion: object };

type GoogleResult = GoogleStep | {
  status: 'authenticated'; userId: string; organization: number;
  session: { access_token: string; refresh_token: string };
};

async function request<T>(connection: Connection, organization: number, endpoint: 'start' | 'complete', body: object) {
  const { clientId } = authChannel(organization);
  const { data, error } = await connection.client.functions.invoke<T & { error?: string }>(
    'google-auth-' + endpoint, { body: { ...body, organization, clientId } },
  );
  if (error || !data || data.error) {
    const response = error?.context;
    const failure = data?.error ?? (response instanceof Response ? (await response.json().catch(() => null))?.error : undefined);
    if (failure === 'passkey_enrollment_required') throw new MailError(m.passkeyEnrollmentHint);
    if (failure === 'passkey_required') throw new MailError(m.verifyPasskey);
    if (failure === 'account_proof_failed') throw new MailError(m.googleProofFailed);
    if (failure === 'provider_cancelled') throw new MailError(m.googleCancelled);
    throw new MailError(m.googleFailed);
  }
  return data;
}

export async function offersGoogle(connection: Connection, organization: number) {
  if (!organization) return false;
  try {
    return (await request<{ enabled: boolean }>(connection, organization, 'start', { operation: 'capability' })).enabled === true;
  } catch { return false; }
}

export async function startGoogle(connection: Connection, organization: number) {
  const verifier = base64Url(crypto.getRandomValues(new Uint8Array(32)));
  const challenge = base64Url(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(verifier)));
  const result = await request<{ attempt: string; url: string }>(connection, organization, 'start', { challenge, intent: 'login' });
  const destination = new URL(result.url);
  if (!UUID.test(result.attempt) || destination.origin !== new URL(connection.origin).origin ||
      destination.pathname !== '/functions/v1/google-auth-start' || destination.username || destination.password ||
      destination.searchParams.get('attempt') !== result.attempt) throw new MailError(m.googleFailed);
  const route = parseMailHash(location.hash, organization);
  const query = new URLSearchParams(location.search);
  const newsletter = query.get('view') === 'newsletters' &&
    (connection.tenant?.id ?? positiveId(query.get('organization'))) === organization
    ? { unit: positiveId(query.get('unit')), form: positiveId(query.get('form')) } : undefined;
  sessionStorage.setItem(STORAGE_KEY, JSON.stringify({
    newsletter,
    mailHash: route ? mailHash(route) : undefined,
    attempt: result.attempt, organization, verifier, expires: Date.now() + 600_000,
  } satisfies Pending));
  location.assign(destination.href);
}

export function clearGoogleCallback() {
  if (location.pathname.replace(/\/$/, '') === '/google-auth' && location.search) {
    history.replaceState(history.state, '', location.pathname);
  }
}

export function takeGoogleCallback(): GoogleCallback | null {
  if (location.pathname.replace(/\/$/, '') !== '/google-auth') return null;
  const query = new URLSearchParams(location.search);
  if (!query.has('google_code') && !query.has('google_error')) return null;
  const callback = query.get('google_attempt');
  const code = query.get('google_code');
  const cancelled = query.get('google_error') === 'provider_cancelled';
  const singleCode = query.getAll('google_code').length === 1;
  clearGoogleCallback();
  let pending: Pending | undefined;
  try {
    const value = sessionStorage.getItem(STORAGE_KEY);
    sessionStorage.removeItem(STORAGE_KEY);
    if (value) pending = JSON.parse(value) as Pending;
  } catch { /* Missing tab state fails closed. */ }
  const organization = Number.isSafeInteger(pending?.organization) ? pending!.organization : 0;
  if (!pending || !organization || !Number.isFinite(pending.expires) || pending.expires <= Date.now() ||
      !callback || pending.attempt !== callback || !UUID.test(callback) || !OPAQUE.test(pending.verifier) ||
      !singleCode || !code || !OPAQUE.test(code) || query.has('google_error')) return { organization, cancelled };
  return { organization, pending, code, cancelled: false };
}

export class GoogleSignIn {
  private continuation?: string;

  constructor(private readonly connection: Connection, private readonly pending: Pending) {}

  claim(code: string, signal: AbortSignal) {
    return this.complete({ operation: 'claim', code }, signal);
  }

  advance(proof: GoogleProof, signal: AbortSignal) {
    if (!this.continuation) throw new MailError(m.googleFailed);
    return this.complete({ ...proof, continuation: this.continuation }, signal);
  }

  private async complete(body: object, signal: AbortSignal): Promise<GoogleStep | null> {
    signal.throwIfAborted();
    if (this.pending.expires <= Date.now()) throw new MailError(m.googleFailed);
    const { organization, attempt, verifier } = this.pending;
    const result = await request<GoogleResult>(this.connection, organization, 'complete', { ...body, attempt, verifier });
    signal.throwIfAborted();
    if (result.status === 'authenticated') {
      this.continuation = undefined;
      if (result.organization !== organization || !UUID.test(result.userId) ||
          typeof result.session?.access_token !== 'string' || typeof result.session.refresh_token !== 'string') {
        throw new MailError(m.invalidLogin);
      }
      const installed = await this.connection.client.auth.setSession(result.session);
      if (installed.error || installed.data.user?.id !== result.userId) {
        await this.connection.client.auth.signOut({ scope: 'local' });
        throw new MailError(m.invalidLogin);
      }
      const route = parseMailHash(this.pending.mailHash ?? '', organization);
      const newsletter = this.pending.newsletter;
      history.replaceState(history.state, '', newsletter
        ? newsletterUrl(organization, positiveId(String(newsletter.unit)), positiveId(String(newsletter.form)))
        : route ? '/' + mailHash(route) : '/');
      return null;
    }
    if ((result.status !== 'needs_account_proof' && result.status !== 'needs_mfa') || !OPAQUE.test(result.continuation)) {
      throw new MailError(m.googleFailed);
    }
    this.continuation = result.continuation;
    return result;
  }
}
