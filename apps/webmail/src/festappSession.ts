import type { LoginOrganization } from './api';

const REQUEST = 'festapp-mail:token-request';
const RESPONSE = 'festapp-mail:token';

export function exactAppOrigin(value: string) {
  try {
    const url = new URL(value);
    if (url.origin !== value) return null;
    if (url.protocol === 'https:') return url.origin;
    if (window.location.hostname === '127.0.0.1' && url.hostname === '127.0.0.1' && url.protocol === 'http:') return url.origin;
    return null;
  } catch { return null; }
}

function tokenIdentity(token: string) {
  const encoded = token.split('.')[1]?.replaceAll('-', '+').replaceAll('_', '/');
  if (!encoded) return null;
  try {
    const claims = JSON.parse(atob(encoded)) as { sub?: string; session_id?: string };
    if (typeof claims.sub === 'string' && typeof claims.session_id === 'string') return `${claims.sub}/${claims.session_id}`;
  } catch { /* The token could not identify an existing session. */ }
  return null;
}

export function festappSession(organizations: LoginOrganization[], organization: number) {
  const app = organizations.find((entry) => entry.id === organization);
  const allowedOrigin = app?.appOrigin && exactAppOrigin(app.appOrigin);
  const opener = window.opener as Window | null;
  if (!allowedOrigin || !opener) return null;
  const origin: string = allowedOrigin;
  const parent: Window = opener;
  let pending: Promise<string> | null = null;
  let identity: string | null = null;

  function getToken() {
    if (pending) return pending;
    pending = new Promise<string>((resolve, reject) => {
      const nonce = crypto.randomUUID();
      const timer = window.setTimeout(() => finish(), 6000);
      function finish(token?: string) {
        window.clearTimeout(timer);
        window.removeEventListener('message', receive);
        const nextIdentity = token && tokenIdentity(token);
        if (!token || !nextIdentity || (identity && identity !== nextIdentity)) reject(new Error('festapp_session_unavailable'));
        else { identity = nextIdentity; resolve(token); }
      }
      function receive(event: MessageEvent) {
        if (event.origin !== origin || event.source !== parent || event.data?.type !== RESPONSE || event.data.nonce !== nonce) return;
        const token = event.data.accessToken;
        finish(typeof token === 'string' && token.length <= 8192 ? token : undefined);
      }
      window.addEventListener('message', receive);
      try { parent.postMessage({ type: REQUEST, nonce }, origin); }
      catch { finish(); }
    }).finally(() => { pending = null; });
    return pending;
  }

  return { getToken };
}
