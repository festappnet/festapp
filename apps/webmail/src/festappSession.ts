import type { LoginOrganization } from './api';
import { mobileFestapp, postToMobile } from './mobileFestapp';

const REQUEST = 'festapp-mail:token-request';
const RESPONSE = 'festapp-mail:token';

export class FestappSessionDenied extends Error {}

export function exactAppOrigin(value: string) {
  try {
    const url = new URL(value);
    if (url.origin !== value) return null;
    if (url.protocol === 'https:') return url.origin;
    if (window.location.hostname === '127.0.0.1' && url.hostname === '127.0.0.1' && url.protocol === 'http:') return url.origin;
    return null;
  } catch { return null; }
}

export function initialLoginPlatform(
  organizations: LoginOrganization[], requested: number | undefined, referrer: string, mailOrigin: string,
) {
  const linked = organizations.find(({ id }) => id === requested);
  if (linked) return linked.id;
  if (referrer) {
    try {
      const { origin } = new URL(referrer);
      const matches = organizations.filter(({ appOrigin }) => appOrigin === origin);
      if (matches.length === 1) return matches[0].id;
    } catch { /* The requester can still select a platform. */ }
  }
  return organizations.find((entry) => entry.mailOrigin === mailOrigin)?.id ?? organizations[0]?.id;
}

// A signed-in Mail session uses the tenant of the authenticated account.
export function mailAccountPlatform(
  organizations: LoginOrganization[], dedicated: LoginOrganization | undefined, email: string | undefined,
) {
  if (dedicated) return dedicated;
  if (!email) return undefined;
  const prefix = /^([1-9]\d*)\+/.exec(email);
  if (prefix) return organizations.find(({ id }) => String(id) === prefix[1]);
  const unprefixed = organizations.filter(({ prefixEmail }) => prefixEmail === false);
  return unprefixed.length === 1 ? unprefixed[0] : undefined;
}

// Password reset belongs to the selected application even when managed
// passkey recovery is unavailable. Never put the mailbox address in the URL.
export function recoveryUrl(tenant?: LoginOrganization) {
  if (!tenant?.mailOrigin || tenant.newsletterOnly) return null;
  const origin = tenant.appOrigin && exactAppOrigin(tenant.appOrigin);
  return origin ? new URL('/login#recover-access', origin).href : null;
}

export function tokenIdentity(token: string) {
  const encoded = token.split('.')[1]?.replaceAll('-', '+').replaceAll('_', '/');
  if (!encoded) return null;
  try {
    const claims = JSON.parse(atob(encoded)) as { sub?: string; session_id?: string };
    if (typeof claims.sub === 'string' && typeof claims.session_id === 'string') return `${claims.sub}/${claims.session_id}`;
  } catch { /* The token could not identify an existing session. */ }
  return null;
}

export function festappSession(organizations: LoginOrganization[], organization: number,
  setOfflineImages: (enabled: boolean) => void) {
  const app = organizations.find((entry) => entry.id === organization);
  const mobile = mobileFestapp();
  const origin = app?.appOrigin && exactAppOrigin(app.appOrigin);
  const opener = window.opener as Window | null;
  if (mobile ? app?.mailOrigin !== location.origin : !origin || !opener) return null;
  let pending: Promise<string> | null = null;
  let identity: string | null = null;

  function getToken() {
    if (pending) return pending;
    pending = new Promise<string>((resolve, reject) => {
      const nonce = crypto.randomUUID();
      const timer = window.setTimeout(() => finish(), 6000);
      function finish(token?: string, offlineImages?: unknown) {
        window.clearTimeout(timer);
        window.removeEventListener('message', receive);
        window.removeEventListener('festapp-mail:mobile-token', receiveMobile);
        const nextIdentity = token && tokenIdentity(token);
        if (!token) reject(new Error('festapp_session_unavailable'));
        else if (!nextIdentity || (identity && identity !== nextIdentity)) reject(new FestappSessionDenied());
        else {
          identity = nextIdentity;
          if (mobile && typeof offlineImages === 'boolean') setOfflineImages(offlineImages);
          resolve(token);
        }
      }
      function accept(data: { nonce?: unknown; accessToken?: unknown; offlineImages?: unknown } | null) {
        if (data?.nonce !== nonce) return;
        const token = data.accessToken;
        finish(typeof token === 'string' && token.length <= 8192 ? token : undefined, data.offlineImages);
      }
      function receive(event: MessageEvent) {
        if (event.origin === origin && event.source === opener && event.data?.type === RESPONSE) accept(event.data);
      }
      function receiveMobile(event: Event) {
        if (event instanceof CustomEvent) accept(event.detail);
      }
      try {
        if (mobile) {
          window.addEventListener('festapp-mail:mobile-token', receiveMobile);
          if (!postToMobile({ type: 'token', nonce })) finish();
        } else if (opener && origin) {
          window.addEventListener('message', receive);
          opener.postMessage({ type: REQUEST, nonce }, origin);
        }
      } catch { finish(); }
    }).finally(() => { pending = null; });
    return pending;
  }

  return { getToken };
}
