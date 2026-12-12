export default {
  fetch(request, env) {
    const url = new URL(request.url);
    if (url.origin !== `https://${env.RELYING_PARTY_ID}` || url.pathname !== '/.well-known/webauthn') {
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
