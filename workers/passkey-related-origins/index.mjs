export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    const isAssetLinks = url.pathname === '/.well-known/assetlinks.json';
    const isAppleAssociation = url.pathname === '/.well-known/apple-app-site-association';
    if (url.origin !== `https://${env.RELYING_PARTY_ID}` || (!isAssetLinks && !isAppleAssociation && url.pathname !== '/.well-known/webauthn')) {
      return new Response(null, { status: 404 });
    }

    const headers = {
      'cache-control': 'no-store',
      'content-type': 'application/json',
      'x-content-type-options': 'nosniff',
    };
    if (request.method !== 'GET' && request.method !== 'HEAD') {
      return new Response(null, { status: 405, headers: { ...headers, allow: 'GET, HEAD' } });
    }

    if (isAssetLinks) {
      const upstream = new URL(url.pathname, env.ASSOCIATION_ORIGIN);
      if (!env.ANDROID_PASSKEY_PACKAGE && !env.ANDROID_PASSKEY_CERT_SHA256) {
        return fetch(upstream, { method: request.method, redirect: 'error' });
      }
      if (!/^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$/.test(env.ANDROID_PASSKEY_PACKAGE ?? '') ||
          !/^(?:[0-9A-F]{2}:){31}[0-9A-F]{2}$/.test(env.ANDROID_PASSKEY_CERT_SHA256 ?? '')) {
        return new Response(null, { status: 503, headers });
      }
      let existing;
      try {
        const response = await fetch(upstream, { redirect: 'error' });
        if (!response.ok) return new Response(null, { status: 503, headers });
        existing = await response.json();
      } catch {
        return new Response(null, { status: 503, headers });
      }
      if (!Array.isArray(existing)) return new Response(null, { status: 503, headers });
      const statement = {
        relation: ['delegate_permission/common.get_login_creds'],
        target: {
          namespace: 'android_app',
          package_name: env.ANDROID_PASSKEY_PACKAGE,
          sha256_cert_fingerprints: [env.ANDROID_PASSKEY_CERT_SHA256],
        },
      };
      return new Response(request.method === 'HEAD' ? null : JSON.stringify([...existing, statement]), { headers });
    }

    if (isAppleAssociation) {
      const upstream = new URL(url.pathname, env.ASSOCIATION_ORIGIN);
      if (!env.IOS_PASSKEY_APP_ID) return fetch(upstream, { method: request.method, redirect: 'error' });
      if (!/^[A-Z0-9]{10}\.[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+$/.test(env.IOS_PASSKEY_APP_ID)) {
        return new Response(null, { status: 503, headers });
      }
      let existing;
      try {
        const response = await fetch(upstream, { redirect: 'error' });
        if (!response.ok) return new Response(null, { status: 503, headers });
        existing = await response.json();
      } catch {
        return new Response(null, { status: 503, headers });
      }
      if (!existing || typeof existing !== 'object' || Array.isArray(existing)) {
        return new Response(null, { status: 503, headers });
      }
      const apps = existing.webcredentials?.apps ?? [];
      if (!Array.isArray(apps) || !apps.every(app => typeof app === 'string')) {
        return new Response(null, { status: 503, headers });
      }
      const body = {
        ...existing,
        webcredentials: { ...existing.webcredentials, apps: [...new Set([...apps, env.IOS_PASSKEY_APP_ID])] },
      };
      return new Response(request.method === 'HEAD' ? null : JSON.stringify(body), { headers });
    }

    let origins;
    try {
      origins = JSON.parse(env.RELATED_ORIGINS);
    } catch {
      return new Response(null, { status: 503, headers });
    }
    if (!Array.isArray(origins) || origins.length === 0 || !origins.every(isHttpsOrigin)) {
      return new Response(null, { status: 503, headers });
    }
    const body = request.method === 'HEAD' ? null : JSON.stringify({ origins });
    return new Response(body, { headers });
  },
};

function isHttpsOrigin(value) {
  if (typeof value !== 'string') return false;
  const url = URL.parse(value);
  return url?.protocol === 'https:' && !url.hostname.includes('*') && url.origin === value;
}
