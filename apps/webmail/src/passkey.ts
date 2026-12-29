import { MailError } from './notice';
import { m } from './paraglide/messages.js';
import type { Connection } from './api';

const PATH = '/auth/v1/festapp/';
export function base64Url(input: ArrayBuffer | Uint8Array) {
  const octets = input instanceof Uint8Array ? input : new Uint8Array(input);
  return btoa(String.fromCharCode(...octets)).replaceAll('+', '-').replaceAll('/', '_').replace(/=+$/, '');
}
const bytes = (value: string) => Uint8Array.from(atob(value.replaceAll('-', '+').replaceAll('_', '/')), (character) => character.charCodeAt(0));

export function authChannel(organization: number) {
  return { organization, clientId: `${organization}:web:${location.origin}`, redirectUri: new URL('/google-auth', location.origin).href };
}

async function request<T>(connection: Connection, operation: string, value?: object,
  auth?: { token: string; signal: AbortSignal }): Promise<T> {
  const result = await fetch(new URL(PATH + operation, connection.origin), {
    method: value ? 'POST' : 'GET', cache: 'no-store', credentials: 'omit', redirect: 'error', signal: auth?.signal,
    headers: {
      ...(value ? { 'content-type': 'application/json' } : {}),
      ...(auth ? { apikey: connection.publicKey, authorization: `Bearer ${auth.token}` } : {}),
    },
    body: value ? JSON.stringify(value) : undefined,
  });
  if (!result.ok) throw new MailError(m.passkeyFailed);
  return result.json() as Promise<T>;
}

export async function offersPasskey(connection: Connection, organization: number) {
  if (!organization || !window.isSecureContext || !window.PublicKeyCredential || !navigator.credentials?.get) return false;
  const config = authChannel(organization);
  const query = new URLSearchParams({ organization: String(organization), client_id: config.clientId, redirect_uri: config.redirectUri });
  try {
    const result = await request<{ methods?: { passkey?: { offer?: boolean; signIn?: boolean } } }>(connection, 'mfa/channel?' + query);
    return result.methods?.passkey?.offer === true && result.methods.passkey.signIn === true;
  } catch { return false; }
}

export async function offersAccountPasskey(connection: Connection, organization: number,
  accessToken: () => Promise<string>, signal: AbortSignal) {
  if (!await offersPasskey(connection, organization) || signal.aborted) return false;
  try {
    const keys = await request<unknown>(connection, 'passkey/manage/list', {}, { token: await accessToken(), signal });
    return !Array.isArray(keys) || keys.length > 0;
  } catch {
    // A management-list outage does not revoke a supported method of verification.
    return !signal.aborted;
  }
}

export type JsonOptions = { challenge: string; rpId?: string; timeout?: number; allowCredentials?: { type: 'public-key'; id: string; transports?: AuthenticatorTransport[] }[] };

export async function passkeyAssertion(options: JsonOptions, signal?: AbortSignal) {
  const publicKey: PublicKeyCredentialRequestOptions = { ...options, challenge: bytes(options.challenge),
    allowCredentials: options.allowCredentials?.map((item) => ({ ...item, id: bytes(item.id) })), userVerification: 'required' };
  const credential = await navigator.credentials.get({ publicKey, signal }) as PublicKeyCredential | null;
  if (!credential) throw new MailError(m.passkeyCancelled);
  const proof = credential.response as AuthenticatorAssertionResponse;
  return typeof credential.toJSON === 'function' ? credential.toJSON() : {
    id: credential.id, rawId: base64Url(credential.rawId), type: credential.type,
    authenticatorAttachment: credential.authenticatorAttachment, clientExtensionResults: credential.getClientExtensionResults(),
    response: { authenticatorData: base64Url(proof.authenticatorData), clientDataJSON: base64Url(proof.clientDataJSON), signature: base64Url(proof.signature),
      userHandle: proof.userHandle ? base64Url(proof.userHandle) : null },
  };
}

export async function revokePasskeySession(connection: Connection, accessToken: string) {
  await fetch(new URL('/auth/v1/logout?scope=local', connection.origin), {
    method: 'POST', headers: { apikey: connection.publicKey, authorization: `Bearer ${accessToken}` },
    credentials: 'omit', redirect: 'error', signal: AbortSignal.timeout(5_000),
  }).catch(() => undefined);
}

export async function requestPasskeySession(connection: Connection, organization: number, expectedUser?: string, signal?: AbortSignal, bind?: (codeChallenge: string) => Promise<unknown>) {
  const config = authChannel(organization);
  const codeVerifier = base64Url(crypto.getRandomValues(new Uint8Array(32)));
  const codeChallenge = base64Url(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(codeVerifier)));
  await bind?.(codeChallenge);
  signal?.throwIfAborted();
  const { challenge_id, options } = await request<{ challenge_id: string; options: JsonOptions }>(connection, 'passkey/sign-in/options', { ...config, codeChallenge });
  const payload = await passkeyAssertion(options, signal);
  const { callback } = await request<{ callback: string }>(connection, 'passkey/sign-in/verify', { challengeId: challenge_id, credential: payload });
  const returned = new URL(callback);
  const code = returned.searchParams.get('passkey_code');
  if (!code || !/^[A-Za-z0-9_-]{43}$/.test(code) || [...returned.searchParams].length !== 1) throw new MailError(m.invalidLogin);
  returned.search = '';
  if (returned.href !== config.redirectUri) throw new MailError(m.invalidLogin);
  signal?.throwIfAborted();
  const result = await request<{ organization: number; userId: string; session: { access_token: string; refresh_token: string } }>(connection,
    'passkey/sign-in/exchange', { clientId: config.clientId, organization: config.organization, code, codeVerifier });
  if (result.organization !== organization || !result.userId || (expectedUser && result.userId !== expectedUser)) {
    await revokePasskeySession(connection, result.session.access_token);
    throw new MailError(m.passkeyMismatch);
  }
  return result;
}

export async function signInWithPasskey(connection: Connection, organization: number, expectedUser?: string) {
  const result = await requestPasskeySession(connection, organization, expectedUser);
  const installed = await connection.client.auth.setSession(result.session);
  if (installed.error || installed.data.user?.id !== result.userId) {
    await connection.client.auth.signOut({ scope: 'local' });
    throw new MailError(m.invalidLogin);
  }
}
