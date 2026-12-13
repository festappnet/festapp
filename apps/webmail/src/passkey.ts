import { MailError } from './notice';
import { m } from './paraglide/messages.js';
import type { Connection } from './api';

const PATH = '/auth/v1/festapp/';
function base64(input: ArrayBuffer | Uint8Array) {
  const octets = input instanceof Uint8Array ? input : new Uint8Array(input);
  return btoa(String.fromCharCode(...octets)).replaceAll('+', '-').replaceAll('/', '_').replace(/=+$/, '');
}
const bytes = (value: string) => Uint8Array.from(atob(value.replaceAll('-', '+').replaceAll('_', '/')), (character) => character.charCodeAt(0));

function channel(organization: number) {
  return { organization, clientId: `${organization}:web:${location.origin}`, redirectUri: new URL('/google-auth', location.origin).href };
}

async function request<T>(connection: Connection, operation: string, value?: object): Promise<T> {
  const result = await fetch(new URL(PATH + operation, connection.origin), {
    method: value ? 'POST' : 'GET', cache: 'no-store', credentials: 'omit', redirect: 'error',
    ...(value ? { headers: { 'content-type': 'application/json' }, body: JSON.stringify(value) } : {}),
  });
  if (!result.ok) throw new MailError(m.passkeyFailed);
  return result.json() as Promise<T>;
}

export async function offersPasskey(connection: Connection, organization: number) {
  if (!organization || !window.isSecureContext || !window.PublicKeyCredential || !navigator.credentials?.get) return false;
  const config = channel(organization);
  const query = new URLSearchParams({ organization: String(organization), client_id: config.clientId, redirect_uri: config.redirectUri });
  try {
    const result = await request<{ methods?: { passkey?: { offer?: boolean; signIn?: boolean } } }>(connection, 'mfa/channel?' + query);
    return result.methods?.passkey?.offer === true && result.methods.passkey.signIn === true;
  } catch { return false; }
}

type JsonOptions = { challenge: string; rpId?: string; timeout?: number; allowCredentials?: { type: 'public-key'; id: string; transports?: AuthenticatorTransport[] }[] };

export async function signInWithPasskey(connection: Connection, organization: number, expectedUser?: string) {
  const config = channel(organization);
  const codeVerifier = base64(crypto.getRandomValues(new Uint8Array(32)));
  const codeChallenge = base64(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(codeVerifier)));
  const { challenge_id, options } = await request<{ challenge_id: string; options: JsonOptions }>(connection, 'passkey/sign-in/options', { ...config, codeChallenge });
  const publicKey: PublicKeyCredentialRequestOptions = { ...options, challenge: bytes(options.challenge),
    allowCredentials: options.allowCredentials?.map((item) => ({ ...item, id: bytes(item.id) })), userVerification: 'required' };
  const credential = await navigator.credentials.get({ publicKey }) as PublicKeyCredential | null;
  if (!credential) throw new MailError(m.passkeyCancelled);
  const proof = credential.response as AuthenticatorAssertionResponse;
  const payload = typeof credential.toJSON === 'function' ? credential.toJSON() : {
    id: credential.id, rawId: base64(credential.rawId), type: credential.type,
    authenticatorAttachment: credential.authenticatorAttachment, clientExtensionResults: credential.getClientExtensionResults(),
    response: { authenticatorData: base64(proof.authenticatorData), clientDataJSON: base64(proof.clientDataJSON), signature: base64(proof.signature),
      userHandle: proof.userHandle ? base64(proof.userHandle) : null },
  };
  const { callback } = await request<{ callback: string }>(connection, 'passkey/sign-in/verify', { challengeId: challenge_id, credential: payload });
  const returned = new URL(callback);
  const code = returned.searchParams.get('passkey_code');
  if (!code || !/^[A-Za-z0-9_-]{43}$/.test(code) || [...returned.searchParams].length !== 1) throw new MailError(m.invalidLogin);
  returned.search = '';
  if (returned.href !== config.redirectUri) throw new MailError(m.invalidLogin);
  const result = await request<{ organization: number; userId: string; session: { access_token: string; refresh_token: string } }>(connection,
    'passkey/sign-in/exchange', { clientId: config.clientId, organization: config.organization, code, codeVerifier });
  if (result.organization !== organization || !result.userId || (expectedUser && result.userId !== expectedUser)) throw new MailError(m.passkeyMismatch);
  const installed = await connection.client.auth.setSession(result.session);
  if (installed.error || installed.data.user?.id !== result.userId) {
    await connection.client.auth.signOut({ scope: 'local' });
    throw new MailError(m.invalidLogin);
  }
}
