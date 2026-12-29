#!/bin/bash
# ==============================================================================
# CLOUDFLARE PAGES BUILD
# Purpose: shared build script for Cloudflare Pages — runs project.conf
#          propagation, installs Flutter (if missing), builds Flutter web +
#          Web Client, merges them, and emits a single _worker.js that owns
#          all routing (web client, Flutter SPA, /sitemap.xml, /form/<slug>
#          OG inject, auth_bridge, static fallback).
#
# Used by automation/deploy_direct.sh before every production upload.
#
# Required env vars on the CF Pages project (Production + Preview) for the
# dynamic sitemap and OG inject to work at runtime:
#   - SUPABASE_URL
#   - SUPABASE_ANON_KEY
#   - ORGANIZATION_ID
# ==============================================================================
set -euo pipefail

echo "Cloudflare Pages build starting..."

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$PROJECT_ROOT"
source automation/lib/web_project_environment.sh
load_web_project_environment automation/project.conf
bash "$PROJECT_ROOT/automation/build_web_bundle.sh" cloudflare

# 6. Cloudflare-specific routing via Pages Function (_worker.js).
#    Cloudflare Pages applies _redirects BEFORE static assets, so a catch-all
#    "/* /flutter 200" rewrite would hijack every URL (favicon, JS chunks,
#    canvaskit/...) and serve the Flutter HTML for everything. A worker gives
#    us explicit routing AND lets us host the dynamic sitemap and OG inject
#    (the old functions/ Pages Functions are mutually exclusive with
#    _worker.js, so they would not be deployed alongside it).
rm -f build/web/_redirects build/web/_headers

cat > build/web/_worker.js <<'WORKER'
// HELP_ACTION_ROUTE_POLICY
// =============================================================================
// Cloudflare Pages worker — single routing source for the Festapp deployment.
//
// Required env vars on the Pages project (Production + Preview):
//   SUPABASE_URL, SUPABASE_ANON_KEY, ORGANIZATION_ID
//
// All HTML entry-points are kept extension-less so Cloudflare's .html-strip
// does not turn ASSETS.fetch into a 308 redirect (which would corrupt the
// response body and query string).
// =============================================================================

// Replaced with the manifest computed from the final deployed documents.
const CSP_MANIFEST = { profiles: {}, documents: {} };
const CSP_BASE = CSP_MANIFEST.basePolicy || "base-uri 'self'; object-src 'none'";
function cspHeaders(headers, profile = 'none') {
  const policy = CSP_MANIFEST.profiles[profile]?.policy || `${CSP_BASE}; script-src 'self'; script-src-attr 'none'; report-uri /_security/csp-report?profile=none; report-to csp-none`;
  headers.set('content-security-policy', CSP_MANIFEST.mode === 'enforce' ? policy : CSP_BASE);
  headers.delete('content-security-policy-report-only');
  if (CSP_MANIFEST.mode !== 'enforce') headers.set('content-security-policy-report-only', policy);
  headers.set('reporting-endpoints', `csp-${profile}="/_security/csp-report?profile=${profile}"`);
  headers.set('x-content-type-options', 'nosniff');
}
// A per-isolate bounded diagnostic budget avoids unbounded attacker-controlled
// logs. Reports never authorize actions and no request headers/body are logged.
let cspLogWindow = 0;
let cspLogCount = 0;
function sourceOrigin(value) {
  if (['inline', 'eval', 'wasm-eval', 'self', 'none'].includes(value)) return value;
  try {
    const url = new URL(value);
    return ['https:', 'http:'].includes(url.protocol) && url.origin.length <= 160 ? url.origin : 'other';
  } catch { return 'other'; }
}
async function cspReport(request) {
  const reply = status => new Response(null, { status, headers: { 'cache-control': 'no-store', 'allow': 'POST' } });
  if (request.method !== 'POST') return reply(405);
  const mime = (request.headers.get('content-type') || '').split(';')[0].trim().toLowerCase();
  if (!['application/csp-report', 'application/reports+json', 'application/json'].includes(mime)) return reply(415);
  if (Number(request.headers.get('content-length')) > 32768) return reply(413);
  const reader = request.body?.getReader();
  if (!reader) return reply(400);
  let size = 0;
  const chunks = [];
  try {
    while (true) {
      const { value, done } = await reader.read();
      if (done) break;
      size += value.byteLength;
      if (size > 32768) { await reader.cancel(); return reply(413); }
      chunks.push(value);
    }
    const bytes = new Uint8Array(size);
    let offset = 0;
    for (const chunk of chunks) { bytes.set(chunk, offset); offset += chunk.byteLength; }
    const json = JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(bytes));
    const batch = Array.isArray(json) ? json : [{ type: 'csp-violation', body: json['csp-report'] }];
    if (!batch.length || batch.length > 10 || batch.some(r => r?.type !== 'csp-violation' || !r.body || typeof r.body !== 'object' || Array.isArray(r.body))) return reply(400);
    const profileParam = new URL(request.url).searchParams.get('profile');
    const profile = Object.hasOwn(CSP_MANIFEST.profiles, profileParam) ? profileParam : 'none';
    const records = batch.map(({ body }) => {
      const directive = body.effectiveDirective || body['effective-directive'] || body['violated-directive'];
      if (typeof directive !== 'string' || !/^[a-z-]{1,50}$/.test(directive)) throw new Error('invalid directive');
      return { directive, disposition: body.disposition === 'enforce' ? 'enforce' : 'report', profile,
        source: sourceOrigin(body.blockedURL || body['blocked-uri']) };
    });
    const minute = Math.floor(Date.now() / 60000);
    if (cspLogWindow !== minute) { cspLogWindow = minute; cspLogCount = 0; }
    for (const record of records) if (cspLogCount++ < 20) console.info('csp-violation', record);
    return reply(204);
  } catch { return reply(400); }
}

const WEB_CLIENT_INDEX = "/webclient";
const FLUTTER_ENTRY = "/flutter";
const AUTH_BRIDGE = "/auth_bridge";
const OCCASION_CARD_PREVIEW = "/occasion-card-preview";
const FORCED_OCCASION_PATH = null; // replaced from project.conf after generation
const HELP_PAGES = Object.keys(CSP_MANIFEST.documents).filter(file => /^(?:napoveda|help)\/(?:[a-z-]+\/)?index\.html$/.test(file));
const LOCALIZED_ASSETS = "/_localized"; // private document variants, not public URLs
function localizedDocument(url, document) {
  const requested = url.searchParams.getAll("lang");
  if (requested.length !== 1 || !/^[a-z]{2}$/.test(requested[0])) return document;
  const variant = LOCALIZED_ASSETS.slice(1) + "/" + requested[0] + "/" + document;
  return Object.hasOwn(CSP_MANIFEST.documents, variant) ? variant : document;
}
const CANONICAL_ORIGIN = null; // stamped from tenant WEB_LINK
const MARKETING = {enabled:false,pages:[],sitemapPaths:["/"]}; // stamped from shared context
const ORGANIZERS_ENABLED = MARKETING.enabled;
const DEFAULT_LANGUAGE = "cs";
function localized(cs, en) { return DEFAULT_LANGUAGE === "en" ? en : cs; }
const SITE_NAME = "Festapp"; // replaced from project.conf after generation
const IS_APP_SUPPORTED = true; // replaced from project.conf after generation
const PUBLIC_WEB_ANALYTICS = null; // stamped from the public hostname registry
// PUBLIC_OCCASION_ROUTE_POLICY

// Web client SPA routes (form list handled by /form/<slug> below).
const WEB_CLIENT_EXACT = new Set(["/", "/events"]);

// Flutter SPA routes (admin / handover).
const FLUTTER_PREFIXES = ["/team-invitation", "/login-qr", "/admin", "/bank-accounts", "/transfer", "/organizationEdit", "/unit", "/signup", "/settings", "/install", "/scan", "/check", "/map-editor", "/forgotPassword", "/forgot-password"];

// auth_bridge.html alias — RouterService still posts to /auth_bridge.html.
const AUTH_BRIDGE_PATHS = new Set(["/auth_bridge", "/auth_bridge.html"]);

// Internal asset names (extension-less HTML entry points). Cloudflare serves
// these as application/octet-stream to direct hits, which triggers a browser
// download. They must never be reachable as a user-facing URL — redirect to /.
const INTERNAL_ASSET_PATHS = new Set(["/flutter", "/webclient", "/organizers-page", ...MARKETING.pages.map(page=>page.asset)]);

// Flutter's entry/runtime files use stable, unversioned names that change on
// every deploy (main.dart.js, its main.dart.js_<n>.part.js deferred chunks,
// the bootstrap/loader, and the canvaskit/skwasm wasm runtime). These must be
// revalidated on every load so a client never mixes assets from two builds.
const MUTABLE_RUNTIME_ASSET = /(?:^|\/)(?:public-web-analytics\.js|embed\.js|payment-return-measurement\.js|backend-activation\.json|client-sync-config\.json|festapp-version\.json|main\.dart\.js(?:_\d+\.part\.js)?|main\.dart\.mjs|flutter_bootstrap\.js|flutter\.js|flutter_service_worker\.js|festapp_service_worker\.js|festapp_update_prompt\.js|(?:canvaskit|skwasm)[\w.]*\.(?:js|mjs|wasm))$/;

function htmlResponse(body, originHeaders, status = 200, profile = "webclient") {
  const headers = new Headers(originHeaders || {});
  headers.set("content-type", "text/html; charset=utf-8");
  headers.set("cache-control", "no-cache, must-revalidate");
  headers.set("x-festapp-runtime", "cloudflare-pages");
  cspHeaders(headers, profile);
  headers.delete("location");
  headers.delete("content-length");
  headers.delete("content-range");
  headers.delete("accept-ranges");
  return new Response(body, { status, headers });
}

function escapeHtml(value) {
  return String(value ?? "").replace(/[&<>"']/g, character => ({
    "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;",
  })[character]);
}

function publicAnalyticsHtml(html, request) {
  const url = new URL(request.url);
  if (!PUBLIC_WEB_ANALYTICS || url.origin !== CANONICAL_ORIGIN ||
      !/^[a-f0-9]{32}$/.test(PUBLIC_WEB_ANALYTICS.token)) return html;
  // This helper is called only by the public catalogue/form/marketing owners.
  // The browser makes the final decision for fragments, private parameters and frames.
  const collector = PUBLIC_WEB_ANALYTICS.collector === '/cdn-cgi/rum' ? ' data-analytics-collector="/cdn-cgi/rum"' : '';
  const script = `<script src="/public-web-analytics.js" data-analytics-host="${escapeHtml(url.hostname)}" data-analytics-token="${PUBLIC_WEB_ANALYTICS.token}"${collector}></script>`;
  return html.replace(/<head\b[^>]*>/i, match => match + script);
}

// Must match the native links on OccasionCard (covered by contract tests).
function occasionHref(occasion) {
  const form = occasion.features?.find(feature => feature.code === "form" &&
    (feature.is_enabled === true || feature.isEnabled === true));
  if (form) {
    const data = { ...form, ...form.data };
    if (data.use_external_form === true && data.external_form_link) {
      try {
        const url = new URL(data.external_form_link);
        if (["https:", "http:"].includes(url.protocol)) return url.href;
      } catch { /* Fall back to an internal destination. */ }
    }
    const slug = (occasion.form?.link || occasion.link || "").split("?")[0].replace(/^\/+|\/+$/g, "");
    return slug ? `/form/${encodeURIComponent(slug)}` : null;
  }
  const slug = (occasion.link || "").split("?")[0].replace(/^\/+|\/+$/g, "");
  return IS_APP_SUPPORTED && slug ? `/${encodeURIComponent(slug)}/event` : null;
}

async function publicCatalogue(env, unitId = null) {
  if (!env.SUPABASE_URL || !env.SUPABASE_ANON_KEY || !Number.isSafeInteger(Number(env.ORGANIZATION_ID)) || Number(env.ORGANIZATION_ID) < 1) throw new Error("Public catalog is not configured");
  const rpc = await fetch(`${env.SUPABASE_URL}/rest/v1/rpc/get_available_occasions`, {
    method: "POST",
    headers: { "content-type": "application/json", apikey: env.SUPABASE_ANON_KEY,
      authorization: `Bearer ${env.SUPABASE_ANON_KEY}` },
    body: JSON.stringify({ p_organization_id: env.ORGANIZATION_ID, p_unit_id: unitId }),
    signal: AbortSignal.timeout(2500),
  });
  if (!rpc.ok) throw new Error(`Public catalog HTTP ${rpc.status}`);
  const data = await rpc.json();
  return { title: typeof data?.title === "string" ? data.title : null, occasions: extractPublicOccasions(data) };
}

async function publicOccasions(env, unitId = null) {
  return (await publicCatalogue(env, unitId)).occasions;
}

// SHARED_CATALOG_CLASSIFICATION

async function handleHome(request, env) {
  const base = await serveAsset(env, request, WEB_CLIENT_INDEX);
  let html = await base.text();
  const unitMatch = new URL(request.url).pathname.match(/^\/unit\/([1-9]\d*)\/?$/);
  if (ORGANIZERS_ENABLED && !unitMatch) {
    const canonical = (CANONICAL_ORIGIN || new URL(request.url).origin) + "/events";
    html = html.replace(/(<link[^>]*rel="canonical"[^>]*href=")[^"]*/i, (_, prefix) => prefix + canonical)
      .replace(/(<meta[^>]*property="(?:og:url|twitter:url)"[^>]*content=")[^"]*/gi, (_, prefix) => prefix + canonical);
  }
  if (unitMatch) html = html.replace(/<!-- ORGANIZERS_NAV_START -->[\s\S]*?<!-- ORGANIZERS_NAV_END -->/, '');
  try {
    const { occasions, title } = await publicCatalogue(env, unitMatch ? Number(unitMatch[1]) : null);
    if (unitMatch && title) {
      html = html.replace(/<section id="unit-introduction"[^>]*>[\s\S]*?<\/section>/,
        () => `<section id="unit-introduction" class="unit-introduction"><h1>${escapeHtml(title)}</h1><p>${localized("Akce a vstupenky tohoto pořadatele", "Events and tickets from this organizer")}</p></section>`);
      html = html.replace(/<title>[\s\S]*?<\/title>/, () => `<title>${escapeHtml(title)} | ${escapeHtml(SITE_NAME)}</title>`);
    }
    const groups = classifyOccasions(occasions);
    const date = value => {
      if (!value || !Number.isFinite(new Date(value).getTime())) return "";
      return `<time datetime="${escapeHtml(new Date(value).toISOString())}">${escapeHtml(new Date(value).toLocaleDateString(DEFAULT_LANGUAGE, { timeZone: "Europe/Prague" }))}</time>`;
    };
    const section = (title, list, archive = false) => {
      if (!list.length) return "";
      const links = occasions => occasions.map(occasion => {
        const href = occasionHref(occasion);
        return href ? `<li><a href="${escapeHtml(href)}">${escapeHtml(occasion.title)}</a> ${date(occasion.start_time)}</li>` : "";
      }).join("");
      const years = archive ? groupPastOccasionsByYear(list) : [];
      const body = years.length
        ? years.map(({year, occasions}) => `<h3>${year}</h3><ul>${links(occasions)}</ul>`).join("")
        : `<ul>${links(list)}</ul>`;
      return `<section${archive ? ' class="catalog-archive"' : ""}><h2>${title}</h2>${body}</section>`;
    };
    const content = section(localized("Právě probíhá", "Happening now"), groups.present) + section(localized("Nadcházející akce", "Upcoming events"), groups.upcoming) +
      section(localized("Další akce", "More events"), groups.undated) + section(localized("Proběhlé události", "Past events"), groups.past, true);
    html = html.replace('<div id="events-grid"></div>', () => `<div id="events-grid" data-server-catalog="ready">${content || `<p>${localized("Zatím zde nejsou žádné akce.", "No events have been published yet.")}</p>`}</div>`);
  } catch (error) {
    console.error("Public catalog HTML unavailable", error.message);
    html = html.replace('<div id="events-grid"></div>', `<div id="events-grid" data-server-catalog="unavailable"><p role="status">${localized("Akce se nepodařilo načíst. Zkuste stránku znovu načíst.", "Events could not be loaded. Please reload the page.")}</p></div>`);
  }
  return htmlResponse(publicAnalyticsHtml(html, request), base.headers);
}

function notFound() {
  return htmlResponse(`<!doctype html><html lang="${DEFAULT_LANGUAGE}"><head><meta charset="utf-8"><meta name="robots" content="noindex"><meta name="viewport" content="width=device-width,initial-scale=1"><title>${localized('Stránka nenalezena','Page not found')}</title></head><body><main><h1>${localized('Stránka nenalezena','Page not found')}</h1><p><a href="/">${localized('Zpět na hlavní stránku','Back to home')}</a></p></main></body></html>`, null, 404, "none");
}

function activationCorsHeaders(originHeaders) {
  const headers = new Headers(originHeaders || {});
  // The activation document is public, contains no credential, and is fetched
  // by immutable preview builds from the tenant's production origin. Keep that
  // cross-origin lookup explicit so previews exercise the real activation gate
  // instead of silently falling back after a failed browser preflight.
  headers.set("access-control-allow-origin", "*");
  headers.set("access-control-allow-methods", "GET, HEAD, OPTIONS");
  headers.set("access-control-allow-headers", "cache-control");
  headers.set("access-control-max-age", "86400");
  return headers;
}

async function serveAsset(env, request, path) {
  const url = new URL(request.url);
  url.pathname = path;
  // Preserve original query so downstream HTML scripts can read it.
  return env.ASSETS.fetch(new Request(url.toString(), { method: "GET" }));
}

// ---------------------------------------------------------------------------
// /sitemap.xml — dynamic from Supabase get_available_occasions
// ---------------------------------------------------------------------------
async function handleSitemap(request, env) {
  const url = new URL(request.url);
  const baseUrl = CANONICAL_ORIGIN || url.origin;
  const xmlHeaders = { "content-type": "application/xml", "cache-control": "no-store, max-age=0" };

  const helpEntries = HELP_PAGES.map(file => `<url><loc>${escapeHtml(baseUrl)}/${file.replace(/index\.html$/, "")}</loc></url>`).join("");
  const translatedEntries = Object.keys(CSP_MANIFEST.documents)
    .filter(file => file.startsWith(LOCALIZED_ASSETS.slice(1) + "/"))
    .flatMap(file => {
      const [, locale, ...segments] = file.split("/");
      const document = segments.join("/");
      const path = document === "organizers-page" ? "/" : HELP_PAGES.includes(document)
        ? "/" + document.replace(/index\.html$/, "") : null;
      return path ? [`<url><loc>${escapeHtml(baseUrl + path + "?lang=" + locale)}</loc></url>`] : [];
    }).join("");
  const organizerEntry = MARKETING.sitemapPaths.filter(path=>path !== "/").map(path=>`<url><loc>${escapeHtml(baseUrl + path)}</loc></url>`).join("") + helpEntries + translatedEntries;
  const fallback = `<?xml version="1.0" encoding="UTF-8"?>
<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">
  <url>
    <loc>${baseUrl}/</loc>
    <priority>1.0</priority>
  </url>
${organizerEntry}
</urlset>`;

  try {
    const unitMatch = new URL(request.url).pathname.match(/^\/unit\/([1-9]\d*)\/?$/);
    const occasions = await publicOccasions(env, unitMatch ? Number(unitMatch[1]) : null);
    if (occasions.length === 0) return new Response(fallback, { headers: xmlHeaders });

    let xml = `<?xml version="1.0" encoding="UTF-8"?>\n<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n`;
    xml += `  <url>\n    <loc>${escapeHtml(baseUrl)}/</loc>\n    <priority>1.0</priority>\n  </url>\n`;
    xml += organizerEntry;
    const seen = new Set();
    for (const occ of occasions) {
      const href = occasionHref(occ);
      if (!href) continue;
      const destination = new URL(href, baseUrl);
      if (destination.origin !== baseUrl) continue;
      const canonical = baseUrl + destination.pathname;
      if (seen.has(canonical)) continue;
      seen.add(canonical);
      xml += `  <url>\n    <loc>${escapeHtml(canonical)}</loc>\n    <priority>0.8</priority>\n  </url>\n`;
    }
    xml += `</urlset>`;
    return new Response(xml, { headers: xmlHeaders });
  } catch (e) {
    console.error("sitemap error", e);
    return new Response(fallback, { headers: xmlHeaders });
  }
}

// ---------------------------------------------------------------------------
// /form/<slug> — web client HTML with OG / twitter / canonical meta injected
// ---------------------------------------------------------------------------
// SHARED_PUBLIC_PAGE_SEO
function publicSeoHtml(baseHtml, seo) {
  let page = baseHtml.replace(/<title[^>]*>[\s\S]*?<\/title>/i, () => `<title>${escapeHtml(seo.title)}</title>`);
  // Remove both attribute orders and stale catalog structured data, then emit one identity.
  page = page.replace(/<meta\b[^>]*(?:name|property)=["'](?:description|(?:og|twitter):(?:title|description|image(?::(?:width|height))?|url))["'][^>]*>/gi, '')
    .replace(/<link\b[^>]*rel=["']canonical["'][^>]*>/gi, '')
    .replace(/<script\b[^>]*type=["']application\/ld\+json["'][^>]*>[\s\S]*?<\/script>/gi, '');
  const tags = `<link rel="canonical" href="${escapeHtml(seo.canonical)}"><meta name="description" content="${escapeHtml(seo.description)}">`
    + ['og', 'twitter'].map(prefix => Object.entries({ title: seo.title, description: seo.description, image: seo.image, url: seo.canonical })
      .map(([name, value]) => `<meta ${prefix === 'twitter' ? 'name' : 'property'}="${prefix}:${name}" content="${escapeHtml(value)}">`).join('')).join('');
  return page.replace('</head>', () => tags + '</head>');
}

// A backend outage is temporary, never an unrelated successful catalog page.
function publicSeoUnavailable(baseHtml, headers, url, kind) {
  const seo = publicPageSeo({ title: localized("Informace o akci jsou dočasně nedostupné", "Event information is temporarily unavailable") }, {
    origin: CANONICAL_ORIGIN || url.origin, siteName: SITE_NAME, path: url.pathname, kind,
  });
  const response = htmlResponse(publicSeoHtml(baseHtml, seo), headers, 503, kind === "event" ? "flutter" : "webclient");
  response.headers.set('cache-control', 'no-store, max-age=0');
  response.headers.set('retry-after', '60');
  return response;
}

async function handlePublicPage(request, env, path, kind) {
  const baseRes = await serveAsset(env, request, kind === 'form' ? WEB_CLIENT_INDEX : FLUTTER_ENTRY);
  const baseHtml = await baseRes.text();
  const url = new URL(request.url);
  const parts = path.split('/').filter(Boolean);
  if (parts.length !== 2) return notFound();
  let slug;
  try { slug = decodeURIComponent(parts[kind === 'form' ? 1 : 0]); } catch { return notFound(); }
  if (!slug || /[\/\u0000-\u001f]/.test(slug)) return notFound();
  try {
    if (!env.SUPABASE_URL || !env.SUPABASE_ANON_KEY) throw new Error('SEO backend configuration unavailable');
    const rpc = await fetch(`${env.SUPABASE_URL}/rest/v1/rpc/get_occasion_seo_data`, {
      method: 'POST', headers: { 'content-type': 'application/json', apikey: env.SUPABASE_ANON_KEY, authorization: `Bearer ${env.SUPABASE_ANON_KEY}` },
      body: JSON.stringify({ p_link_slug: slug, p_route_type: kind, p_organization_id: Number(env.ORGANIZATION_ID) }), signal: AbortSignal.timeout(2500),
    });
    if (!rpc.ok) throw new Error(`SEO backend HTTP ${rpc.status}`);
    const data = await rpc.json();
    if (data === null) return notFound();
    if (typeof data !== 'object' || Array.isArray(data) || typeof data.title !== 'string') throw new Error('Invalid SEO backend response');
    const seo = publicPageSeo(data, { origin: CANONICAL_ORIGIN || url.origin, siteName: SITE_NAME, path, kind });
    // Only a resolved saved identity can redirect an alias. Preserve payment/OAuth queries.
    if ((kind === 'form' ? data.form_link : data.occasion_link) && url.pathname !== new URL(seo.canonical).pathname) {
      const target = new URL(seo.canonical); target.search = url.search;
      return Response.redirect(target.href, 308);
    }
    let page = publicSeoHtml(baseHtml, seo);
    const summary = `<section id="public-seo-summary" style="max-width:48rem;margin:2rem auto;padding:1rem"><h1>${escapeHtml(seo.name)}</h1><p>${escapeHtml(seo.description)}</p>${data.start_time && Number.isFinite(Date.parse(data.start_time)) ? `<p><time datetime="${escapeHtml(data.start_time)}">${escapeHtml(new Intl.DateTimeFormat(DEFAULT_LANGUAGE, {dateStyle:'long', timeStyle:'short', timeZone:'Europe/Prague'}).format(new Date(data.start_time)))}</time></p>` : ''}</section>`;
    page = page.replace(/<body\b[^>]*>/i, match => match + summary);

    return htmlResponse(kind === 'form' ? publicAnalyticsHtml(page, request) : page,
      baseRes.headers, 200, kind === "event" ? "flutter" : "webclient");
  } catch (error) {
    console.error('Public SEO unavailable', error.message);
    return publicSeoUnavailable(baseHtml, baseRes.headers, url, kind);
  }
}

// ---------------------------------------------------------------------------
// Entry-point
// ---------------------------------------------------------------------------
async function routeRequest(request, env) {
    const url = new URL(request.url);
    const path = url.pathname;
    if (path === "/_security/csp-report") return cspReport(request);
    if (path === OCCASION_CARD_PREVIEW || path === OCCASION_CARD_PREVIEW + ".html") {
      const res = await serveAsset(env, request, OCCASION_CARD_PREVIEW);
      if (!res.ok) return notFound();
      const response = htmlResponse(res.body, res.headers, 200, "occasion-card-preview");
      response.headers.set("x-robots-tag", "noindex");
      response.headers.set("x-frame-options", "SAMEORIGIN");
      return response;
    }
    // Reserve the complete document namespace, including retired assets that
    // can survive in an upstream asset cache after their source is removed.
    if (path === "/organizers" || path.startsWith("/organizers/")) {
      return Response.redirect(new URL("/",url).href,301);
    }

    if (path === LOCALIZED_ASSETS || path.startsWith(LOCALIZED_ASSETS + "/")) return notFound();

    const marketingPage = ORGANIZERS_ENABLED ? MARKETING.pages.find(page=>page.path === path || (page.path !== '/' && page.path + '/' === path)) : null;
    const marketingRedirect = ORGANIZERS_ENABLED ? (MARKETING.redirects ?? []).find(redirect=>path === redirect.from || path === redirect.from + '/') : null;
    if (marketingRedirect) return Response.redirect(new URL(marketingRedirect.to + url.search,url).href,308);
    const updateNamespace = /^\/(?:co-je-nove|[a-z]{2}\/whats-new)(?:\/|$)/.test(path) || path === "/platform-updates.json";
    const appRedirect = !IS_APP_SUPPORTED && !marketingPage && !updateNamespace ? unsupportedOccasionAppRedirect(path) : null;
    if (appRedirect) {
      return Response.redirect(new URL(appRedirect, url).toString(), 302);
    }

    if (path === "/backend-activation.json" && request.method === "OPTIONS") {
      return new Response(null, {
        status: 204,
        headers: activationCorsHeaders(),
      });
    }

    // Previously shared links are a boundary adapter into the canonical web flow.
    if (path === "/login" && url.searchParams.getAll("redirect").length === 1) {
      if (url.searchParams.get("redirect") === "/organizer-action/create") {
        return Response.redirect(new URL("/login?create=1", url).href, 302);
      }
      const help = helpActionFromPath(url.searchParams.get("redirect"));
      if (help) return Response.redirect(new URL(helpActionWebPath(help), url).href, 302);
    }

    if (path === "/pro-poradatele" || path === "/pro-poradatele/") {
      if (!ORGANIZERS_ENABLED) return notFound();
      return Response.redirect(new URL("/" + url.search, url).href, 308);
    }
    if (path.startsWith("/organizers-assets/")) {
      if (!ORGANIZERS_ENABLED) return notFound();
      const response = await serveAsset(env, request, path);
      return response.ok ? response : notFound();
    }
    if (ORGANIZERS_ENABLED) {
      if (["/", "/events", "/events/"].includes(path) && url.searchParams.get("create") === "1") {
        const target = new URL("/login", url); target.search = url.search;
        return Response.redirect(target.href, 308);
      }
      if (path === "/events/" || (path === "/" && url.searchParams.has("q"))) {
        return Response.redirect(new URL("/events" + url.search, url).href, 308);
      }
      if (marketingPage && path !== marketingPage.path) return Response.redirect(new URL(marketingPage.path + url.search,url).href,308);
      if (marketingPage) {
        const document = localizedDocument(url, marketingPage.asset.slice(1));
        const res = await serveAsset(env, request, "/" + document);
        const response = res.ok ? htmlResponse(publicAnalyticsHtml(await res.text(), request), res.headers, 200, CSP_MANIFEST.documents[document]?.profile || "organizers") : notFound();
        response.headers.set("referrer-policy", "origin");
        return response;
      }
      if (path === "/events") return handleHome(request, env);
    }

    const publicHelpBase = publicHelpRootFromPath(path);
    if (publicHelpBase) {
      if (!HELP_PAGES.some(file => file.startsWith(publicHelpBase.slice(1)))) return notFound();
      if (path === publicHelpBase.slice(0,-1)) return Response.redirect(new URL(publicHelpBase + url.search, url).href, 308);
      if (!path.startsWith(publicHelpBase + "assets/")) {
        const document = path.slice(1).replace(/index\.html$/, "").replace(/\/?$/, "/") + "index.html";
        if (!HELP_PAGES.includes(document)) return notFound();
        if (path !== "/" + document.replace(/index\.html$/, "")) return Response.redirect(new URL("/" + document.replace(/index\.html$/, "") + url.search, url).href, 308);
        // Conditional browser headers can make ASSETS return a bodyless 304.
        // This route assembles the full HTML response, so fetch the document
        // through the same unconditional asset boundary as other HTML entries.
        const variant = localizedDocument(url, document);
        const asset = variant === document ? path : "/" + variant.replace(/index\.html$/, "");
        const response = await serveAsset(env, request, asset);
        if (!response.ok) return notFound();
        return htmlResponse(response.body, response.headers, 200, CSP_MANIFEST.documents[variant].profile);
      }
    }

    if (MARKETING.feeds?.includes(path)) {
      const response=await serveAsset(env,request,path);
      return new Response(response.body,{status:response.status,headers:{"content-type":"application/json; charset=utf-8","cache-control":"no-cache"}});
    }
    if (updateNamespace) {
      if (path.startsWith("/co-je-nove/_assets/") && MARKETING.feeds?.includes("/platform-updates.json")) {
        const response = await serveAsset(env, request, path);
        return response.ok ? response : notFound();
      }
      return notFound();
    }
    if (path === "/sitemap.xml") return handleSitemap(request, env);

    if (path === "/" && FORCED_OCCASION_PATH) {
      const res = await serveAsset(env, request, WEB_CLIENT_INDEX);
      return htmlResponse(res.body, res.headers);
    }

    if (INTERNAL_ASSET_PATHS.has(path)) {
      if (url.searchParams.get("pwa-cache") === "1") {
        const res = await serveAsset(env, request, path);
        return htmlResponse(res.body, res.headers, 200, path === "/flutter" ? "flutter" : CSP_MANIFEST.documents[path.slice(1)]?.profile || (path === "/organizers-page" ? "organizers" : "webclient"));
      }
      return Response.redirect(new URL("/", url).toString(), 301);
    }

    const signup = /^\/(activities|shifts)\/([a-z0-9][a-z0-9_-]*)\/?$/i.exec(path);
    if (signup) {
      const canonical = "/activities/" + signup[2];
      if (path !== canonical) {
        const response = new Response(null, {status: 308, headers: {
          "location": new URL(canonical + url.search, url).href,
          "cache-control": "no-store",
          "referrer-policy": "no-referrer",
        }});
        return response;
      }
      const res = await serveAsset(env, request, WEB_CLIENT_INDEX);
      const response = htmlResponse(res.body, res.headers, res.status, "webclient");
      response.headers.set("cache-control", "no-store");
      response.headers.set("referrer-policy", "no-referrer");
      response.headers.set("x-robots-tag", "noindex, nofollow");
      return response;
    }

    if (path === "/order") {
      const res = await serveAsset(env, request, WEB_CLIENT_INDEX);
      const response = htmlResponse(res.body, res.headers);
      response.headers.set("cache-control", "no-store");
      response.headers.set("referrer-policy", "no-referrer");
      response.headers.set("x-robots-tag", "noindex, nofollow");
      return response;
    }

    if (path.startsWith("/form/") &&
        ["order_id", "offer_id", "token", "waitlist"].some(key => url.searchParams.has(key))) {
      return new Response("Tento odkaz již není podporován.", { status: 410, headers: {
        "content-type": "text/plain; charset=utf-8", "cache-control": "no-store",
        "referrer-policy": "no-referrer", "x-robots-tag": "noindex, nofollow",
      }});
    }
    if (resolveScannerRoute(path)) {
      const res = await serveAsset(env, request, WEB_CLIENT_INDEX);
      const response = htmlResponse(res.body, res.headers);
      response.headers.set("cache-control", "no-store");
      response.headers.set("referrer-policy", "no-referrer");
      return response;
    }
    if (path.startsWith("/form/")) return handlePublicPage(request, env, path, 'form');
    if (/^\/[^/]+\/event\/?$/.test(path) && IS_APP_SUPPORTED) return handlePublicPage(request, env, path, 'event');

    // Account links must reach the correct adapter and never enter HTML caches.
    const paymentPrivateRoute = /^\/(?:app\/)?(?:stripe\/(?:connect\/callback|pay|return)|payments\/[a-z][a-z0-9_-]{0,31}\/(?:pay|return))$/.test(path);
    const walletPrivateRoute = path === "/wallet" || path === "/wallet/";
    const passwordResetRoute = /^\/(?:resetPassword|reset-password)\/?$/.test(path);
    const flutterGoogleCallback = path === "/app/google-auth" || path === "/app/web-google-auth";
    const googleCallback = flutterGoogleCallback || path === "/google-auth";
    if (path === "/login" || path === "/login/" || walletPrivateRoute || passwordResetRoute || paymentPrivateRoute || googleCallback || path === "/settings/mcp-connect" || path === "/settings/connections") {
      const entry = paymentPrivateRoute || flutterGoogleCallback ? FLUTTER_ENTRY : WEB_CLIENT_INDEX;
      // The browser retains callback parameters; the static asset fetch needs none.
      const assetUrl = new URL(request.url);
      assetUrl.search = "";
      const res = await serveAsset(env, paymentPrivateRoute || walletPrivateRoute || passwordResetRoute || googleCallback ? new Request(assetUrl) : request, entry);
      const response = htmlResponse(res.body, res.headers, 200, entry === FLUTTER_ENTRY ? "flutter" : "webclient");
      response.headers.set("cache-control", "no-store");
      response.headers.set("referrer-policy", /^(?:\/app)?\/payments\/gopay\/pay$/.test(path) ? "origin" : "no-referrer");
      response.headers.set("x-robots-tag", "noindex, nofollow");
      return response;
    }

    if (["/.well-known/apple-app-site-association", "/apple-app-site-association", "/.well-known/assetlinks.json", "/.well-known/webauthn"].includes(path)) {
      const response = await env.ASSETS.fetch(request);
      const headers = new Headers(response.headers);
      headers.set("content-type", "application/json");
      return new Response(response.body, { status: response.status, headers });
    }

    if (WEB_CLIENT_EXACT.has(path) || /^\/unit\/[1-9]\d*\/?$/.test(path)) {
      return handleHome(request, env);
    }

    if (AUTH_BRIDGE_PATHS.has(path)) {
      const res = await serveAsset(env, request, AUTH_BRIDGE);
      return htmlResponse(res.body, res.headers, 200, "auth_bridge");
    }

    if (FLUTTER_PREFIXES.some(p => path === p || path.startsWith(p + "/"))) {
      const res = await serveAsset(env, request, FLUTTER_ENTRY);
      return htmlResponse(res.body, res.headers, 200, "flutter");
    }

    // Real static asset (favicon, web-assets/*, canvaskit/*, main.dart.js, ...).
    const assetRes = await env.ASSETS.fetch(request);
    if (assetRes.status !== 404) {
      // Flutter ships main.dart.js, its deferred *.part.js chunks and the wasm
      // runtime under STABLE, unversioned filenames that are overwritten on every
      // deploy. Cloudflare Pages serves them with max-age=14400, so after a deploy
      // a browser can hold e.g. a fresh main.dart.js next to a stale .part.js from
      // the previous build — an incompatible mix that crashes the app in a
      // render/paint loop. Force these runtime files to revalidate on every load
      // (index.html is already no-cache) so the whole JS/wasm graph always matches.
      if (MUTABLE_RUNTIME_ASSET.test(path)) {
        const headers = path === "/backend-activation.json"
          ? activationCorsHeaders(assetRes.headers)
          : new Headers(assetRes.headers);
        headers.set(
          "cache-control",
          path === "/backend-activation.json" || path === "/client-sync-config.json" || path === "/payment-return-measurement.js"
            ? "no-store, max-age=0"
            : "no-cache, must-revalidate",
        );
        return new Response(assetRes.body, {
          status: assetRes.status,
          statusText: assetRes.statusText,
          headers,
        });
      }
      if ((assetRes.headers.get('content-type') || '').includes('text/html')) {
        const file = path.slice(1);
        const doc = CSP_MANIFEST.documents[file] || CSP_MANIFEST.documents[file + 'index.html'] || CSP_MANIFEST.documents[file + '/index.html'];
        return htmlResponse(assetRes.body, assetRes.headers, assetRes.status, doc?.profile || 'none');
      }
      return assetRes;
    }

    // Missing images/scripts must never be returned as a successful HTML asset.
    if (/\.(?:png|svg|ico|jpg|jpeg|webp|gif|js|mjs|css|wasm|woff2?|ttf|json|xml|txt)$/i.test(path)) return notFound();

    // Preserve real occasion/private app deep links. Only a successful backend
    // answer may establish non-existence; an outage must not become a 404.
    if (env.SUPABASE_URL && env.SUPABASE_ANON_KEY) {
      try {
        const slug = decodeURIComponent(path.split('/').filter(Boolean)[0] || '');
        const response = await fetch(`${env.SUPABASE_URL}/rest/v1/rpc/get_occasion_seo_data`, {
          method: "POST", headers: { "content-type": "application/json",
            apikey: env.SUPABASE_ANON_KEY, authorization: `Bearer ${env.SUPABASE_ANON_KEY}` },
          body: JSON.stringify({ p_link_slug: slug }), signal: AbortSignal.timeout(2500),
        });
        if (response.ok && await response.json() === null) return notFound();
      } catch { /* Keep the established Flutter fallback during an outage. */ }
    }
    const fallback = await serveAsset(env, request, FLUTTER_ENTRY);
    return htmlResponse(fallback.body, fallback.headers, 200, "flutter");
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    const production = CANONICAL_ORIGIN && [new URL(CANONICAL_ORIGIN).hostname, "www." + new URL(CANONICAL_ORIGIN).hostname].includes(url.hostname);
    let response;
    if (production && (url.origin !== CANONICAL_ORIGIN)) {
      const target = new URL(CANONICAL_ORIGIN);
      target.pathname = url.pathname;
      target.search = url.search;
      response = Response.redirect(target.href, 308);
    } else {
      try { response = await routeRequest(request, env); }
      catch (error) {
        console.error("Public route unavailable", error.message);
        response = new Response("Service temporarily unavailable", { status: 503 });
      }
    }
    const headers = new Headers(response.headers);
    // Transient module failures must never survive as four-hour browser-cache
    // entries and prevent a later, complete deployment from starting.
    if (response.status >= 400 && !/\bno-store\b/i.test(headers.get('cache-control') || '')) {
      headers.set('cache-control', 'no-store, max-age=0');
    }
    // Prevent a zone-wide automatic beacon from bypassing the public-only owner.
    // Cloudflare documents no-transform as suppressing automatic RUM injection.
    const isHtml = headers.get('content-type')?.includes('text/html');
    if (isHtml) {
      const cache = headers.get('cache-control') || 'no-cache';
      headers.set('cache-control', cache + (/(?:^|,)\s*no-transform\b/i.test(cache) ? '' : ', no-transform'));
      if (!headers.has('referrer-policy')) headers.set('referrer-policy', 'origin');
    }
    if (!headers.has("content-security-policy")) headers.set("content-security-policy", CSP_BASE);
    headers.set("x-content-type-options", "nosniff");
    if (production && url.protocol === "https:") headers.set("strict-transport-security", "max-age=300");
    let body = request.method === "HEAD" ? null : response.body;
    let encodeBody = 'automatic';
    // no-transform also disables edge compression. Compress at the response
    // owner so public-only analytics protection does not inflate HTML transfers.
    if (isHtml && response.status === 200 && !headers.has('content-encoding')) {
      const vary = headers.get('vary');
      if (!vary?.split(',').some(value => ['*', 'accept-encoding'].includes(value.trim().toLowerCase()))) {
        headers.set('vary', vary ? vary + ', Accept-Encoding' : 'Accept-Encoding');
      }
      const encodings = new Map((request.headers.get('accept-encoding') || '').split(',').map(value => {
        const [name, ...parameters] = value.trim().toLowerCase().split(';');
        const quality = parameters.map(parameter => parameter.trim()).find(parameter => parameter.startsWith('q='));
        return [name, quality ? Number(quality.slice(2)) : 1];
      }));
      if ((encodings.get('gzip') ?? encodings.get('*') ?? 0) > 0) {
        headers.set('content-encoding', 'gzip');
        headers.delete('content-length');
        const etag = headers.get('etag');
        if (etag && !etag.startsWith('W/')) headers.set('etag', 'W/' + etag);
        if (body) body = body.pipeThrough(new CompressionStream('gzip'));
        encodeBody = 'manual';
      }
    }
    return new Response(body, { status: response.status, statusText: response.statusText, headers, encodeBody });
  },
};
WORKER

node --input-type=module - <<'CSP'
import {readFile, writeFile} from 'node:fs/promises';
const file = 'build/web/_worker.js';
const manifest = JSON.parse(await readFile('build/web/csp-manifest.json', 'utf8'));
const source = await readFile(file, 'utf8');
await writeFile(file, source.replace('const CSP_MANIFEST = { profiles: {}, documents: {} };', () => 'const CSP_MANIFEST = ' + JSON.stringify(manifest) + ';'));
CSP
node --input-type=module <<'HELP_ACTION_POLICY'
import { readFileSync, writeFileSync } from 'node:fs';
import { helpActionWorkerSource } from './automation/lib/help_action_worker_source.mjs';
const file = 'build/web/_worker.js';
const source = readFileSync(file, 'utf8');
if (!source.includes('// HELP_ACTION_ROUTE_POLICY')) throw new Error('Missing help action policy marker');
writeFileSync(file, source.replace('// HELP_ACTION_ROUTE_POLICY', () => helpActionWorkerSource));
HELP_ACTION_POLICY

python3 - build/web/_worker.js automation/project.conf <<'PY'
import json
import pathlib
import re
import sys

worker_path, config_path = sys.argv[1:]
source = pathlib.Path(worker_path).read_text(encoding="utf-8")
scanner_routes = pathlib.Path("web_client/src/services/scanner_routes.js").read_text(encoding="utf-8").replace("export function", "function")
source = scanner_routes + "\n" + source
catalog = pathlib.Path("web_client/src/components/occasion/catalog.js").read_text(encoding="utf-8").replace("export function", "function")
source = source.replace("// SHARED_CATALOG_CLASSIFICATION", catalog)
public_seo = pathlib.Path("web_client/src/services/public_page_seo.js").read_text(encoding="utf-8").replace("export function", "function")
source = source.replace("// SHARED_PUBLIC_PAGE_SEO", public_seo)
config = pathlib.Path(config_path).read_text(encoding="utf-8")
app_supported = re.search(r'^IS_APP_SUPPORTED=(true|false)\s*$', config, re.MULTILINE)
if not app_supported:
    raise SystemExit("IS_APP_SUPPORTED must be true or false")
source = source.replace('const IS_APP_SUPPORTED = true;', 'const IS_APP_SUPPORTED = ' + app_supported.group(1) + ';', 1)
policy = pathlib.Path('web_client/src/services/public_occasion_routes.js').read_text(encoding="utf-8")
source = source.replace('// PUBLIC_OCCASION_ROUTE_POLICY', policy.replace('export function ', 'function '), 1)
match = re.search(r"^FORCE_OCCASION_LINK=(.*)$", config, re.MULTILINE)
occasion_link = match.group(1).strip().strip('"').strip("'") if match else ""
occasion_link = occasion_link.strip().strip("/")
replacement = json.dumps(f"/{occasion_link}/event" if occasion_link and app_supported.group(1) == 'true' else None)
web_link_match = re.search(r'^WEB_LINK=(.*)$', config, re.MULTILINE)
web_link = web_link_match.group(1).strip().strip('"').strip("'").rstrip('/') if web_link_match else ''
from urllib.parse import urlparse
canonical = urlparse(web_link)
if canonical.scheme != 'https' or not canonical.hostname or canonical.path or canonical.query or canonical.fragment or canonical.username or canonical.port:
    raise SystemExit("WEB_LINK must be a bare HTTPS origin for canonical routing")
source = source.replace('const CANONICAL_ORIGIN = null;', 'const CANONICAL_ORIGIN = ' + json.dumps(web_link) + ';', 1)
analytics_sites = json.loads(pathlib.Path('automation/cloudflare/web-analytics-sites.json').read_text())
analytics_site = analytics_sites.get(canonical.hostname)
if analytics_site and not all(re.fullmatch('[a-f0-9]{32}', analytics_site.get(key, '')) for key in ('siteTag', 'token')):
    raise SystemExit('Invalid public Web Analytics identity')
if analytics_site and analytics_site.get('collector') not in (None, '/cdn-cgi/rum'):
    raise SystemExit('Invalid public Web Analytics collector')
source = source.replace('const PUBLIC_WEB_ANALYTICS = null;', 'const PUBLIC_WEB_ANALYTICS = ' + json.dumps(analytics_site) + ';', 1)
import subprocess
expected = json.loads(subprocess.check_output(['node','automation/release/organizers/context.mjs','--config',config_path],text=True))
marketing = json.loads(pathlib.Path(worker_path).parent.joinpath('organizer-pages.json').read_text(encoding='utf-8'))
if marketing != expected: raise SystemExit('Rendered public registry differs from current source/configuration')
for feed in marketing.get('feeds', []):
    if not pathlib.Path(worker_path).parent.joinpath(feed.lstrip('/')).is_file(): raise SystemExit('Missing registered public feed: ' + feed)
for page in marketing['pages']:
    if not pathlib.Path(worker_path).parent.joinpath(page['asset'].lstrip('/')).is_file():
        raise SystemExit('Missing registered marketing asset: ' + page['asset'])
source = source.replace('const MARKETING = {enabled:false,pages:[],sitemapPaths:["/"]};', 'const MARKETING = ' + json.dumps(marketing) + ';', 1)
language_match = re.search(r'^WEB_SUPPORTED_LANGUAGES=(.*)$', config, re.MULTILINE)
language = language_match.group(1).strip().strip('"').strip("'").split(',')[0] if language_match else 'cs'
if not re.fullmatch('[a-z]{2}', language): raise SystemExit('Invalid default language')
source = source.replace('const DEFAULT_LANGUAGE = "cs";', 'const DEFAULT_LANGUAGE = ' + json.dumps(language) + ';', 1)
name_match = re.search(r'^APP_TITLE_SHORT=(.*)$', config, re.MULTILINE) or re.search(r'^APP_NAME=(.*)$', config, re.MULTILINE)
site_name = name_match.group(1).strip().strip('"').strip("'") if name_match else 'Festapp'
source = source.replace('const SITE_NAME = "Festapp";', 'const SITE_NAME = ' + json.dumps(site_name, ensure_ascii=False) + ';', 1)
source, count = re.subn(
    r"const FORCED_OCCASION_PATH = null;",
    f"const FORCED_OCCASION_PATH = {replacement};",
    source,
    count=1,
)
if count != 1:
    raise SystemExit("Could not stamp FORCE_OCCASION_LINK into _worker.js")
pathlib.Path(worker_path).write_text(source, encoding="utf-8")
PY

python3 automation/ci/telemetry.py release.artifact-checks node automation/verify_web_build.mjs build/web \
  "$(node automation/release/project_version.mjs --full)" \
  automation/project.conf cloudflare

python3 automation/release/build_receipt.py seal cloudflare

echo "Build complete. Output in build/web"
ls -la build/web | head -25
