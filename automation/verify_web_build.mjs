#!/usr/bin/env node
import {verifyBundleEntries} from './lib/verify_bundle_entries.mjs';
import { verifyMarketingBundle, verifyLocalizedPublicBundle } from './release/organizers/verify.mjs';
import { readConfig } from './release/organizers/context.mjs';

import assert from 'node:assert/strict';
import { webProfileContract } from './lib/web_profile_contract.mjs';
import { verifyManifest } from './generate_csp_policy.mjs';
import { access, readFile, readdir } from 'node:fs/promises';
import path from 'node:path';
import {
  parseSupabaseOrigin,
  resolvedAuthStorageKey,
} from './lib/supabase_client_config.mjs';
import {
  backendActivationDocument,
  canonicalBackendActivationSha256,
  canonicalBackendProfileSha256,
} from './lib/backend_activation_manifest.mjs';

const buildDir = path.resolve(process.argv[2] || 'build/web');
const expectedVersion = process.argv[3];
const configPath = path.resolve(process.argv[4] || 'automation/project.conf');
const target = process.argv[5] || 'cloudflare';
if (!expectedVersion) {
  throw new Error('Usage: verify_web_build.mjs <build-dir> <expected-version> [project-conf] [cloudflare|static]');
}
assert.ok(['cloudflare', 'static'].includes(target), `unsupported deploy target: ${target}`);
const cspManifest = await verifyManifest(buildDir);
const escapedVersion = expectedVersion.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');

const manifest = JSON.parse(await readFile(
  path.join(buildDir, 'festapp-version.json'),
  'utf8',
));
assert.equal(manifest.version, expectedVersion, 'manifest version differs from release version');
assert.equal(
  manifest.main,
  `main.dart.${expectedVersion.replace('+', '-')}.js`,
  'manifest points to an unexpected main bundle',
);

const flutterEntry = target === 'cloudflare' ? 'flutter' : 'flutter.html';
const webClientEntry = target === 'cloudflare' ? 'webclient' : 'index.html';
const webClientHtml = await readFile(path.join(buildDir, webClientEntry), 'utf8');
assert.match(
  webClientHtml,
  new RegExp(`window\\.__FESTAPP_BUILD_VERSION__\\s*=\\s*"${escapedVersion}"`),
  'Web client HTML must report its exact generation before loading modules',
);
assert.ok(webClientHtml.includes('web-client-startup'),
  'Web client HTML must remain visible when its entry module cannot load');
await verifyBundleEntries(buildDir, webClientHtml);
const previewEntry = target === 'cloudflare' ? 'occasion-card-preview' : 'occasion-card-preview.html';
const previewHtml = await readFile(path.join(buildDir, previewEntry), 'utf8');
assert.match(previewHtml, /<main id="preview">/, 'occasion preview is missing its mount point');
await verifyBundleEntries(buildDir, previewHtml);
const authBridgeEntry = target === 'cloudflare' ? 'auth_bridge' : 'auth_bridge.html';
const [flutterHtml, main, versionedMain, worker, siteManifestText, authBridge] = await Promise.all([
  readFile(path.join(buildDir, flutterEntry), 'utf8'),
  readFile(path.join(buildDir, 'main.dart.js')),
  readFile(path.join(buildDir, manifest.main)),
  readFile(path.join(buildDir, 'festapp_service_worker.js'), 'utf8'),
  readFile(path.join(buildDir, 'site.webmanifest'), 'utf8'),
  readFile(path.join(buildDir, authBridgeEntry), 'utf8'),
]);
assert.match(
  flutterHtml,
  new RegExp(`window\\.__FESTAPP_BUILD_VERSION__\\s*=\\s*"${escapedVersion}"`),
  'Flutter HTML has a different build version',
);
assert.ok(flutterHtml.includes('/payment-return-measurement.js'),
  'Flutter payment return must reference its measurement module');
const paymentReturnMeasurement = await readFile(path.join(buildDir, 'payment-return-measurement.js'), 'utf8');
assert.match(paymentReturnMeasurement, /\bexport\s*\{[^}]*\bupdatePaymentReturnMeasurement\b/,
  'Payment return measurement module must export its public entry point');
assert.ok(
  flutterHtml.includes(`"mainJsPath":"${manifest.main}"`),
  'Flutter HTML does not load its immutable versioned main bundle',
);
assert.ok(
  !flutterHtml.includes('"mainJsPath":"main.dart.js"'),
  'Flutter HTML still loads the mutable main.dart.js entrypoint',
);
for (const script of [
  'festapp_update_prompt.js', 'festapp_flutter_bootstrap_guard.js', 'festapp_pwa_bridge.js',
]) {
  assert.ok(flutterHtml.includes(`src="${script.replace(/\.js$/, `.${expectedVersion.replaceAll('+', '-')}.js`)}?v=${encodeURIComponent(expectedVersion)}"`),
    `Flutter support script ${script} is not bound to this release`);
}
assert.ok(versionedMain.equals(main), 'versioned and canonical main bundles differ');
for (const [chunk] of main.toString().matchAll(/main\.dart\.[^"'\s]+\.part\.js/g)) {
  assert.ok(chunk.startsWith(`${manifest.main}_`), `Mutable deferred library: ${chunk}`);
  const content = await readFile(path.join(buildDir, chunk), 'utf8');
  assert.ok(content.includes('$__dart_deferred_initializers__'), `Invalid deferred library: ${chunk}`);
}


await verifyMarketingBundle(buildDir, configPath);
if (cspManifest.documents.webclient) {
  await verifyLocalizedPublicBundle(buildDir, readConfig(configPath), cspManifest);
}

const projectConfig = await readFile(configPath, 'utf8');
const configValue = (key) => projectConfig.match(new RegExp(`^${key}=(.*)$`, 'm'))?.[1]
  .trim()
  .replace(/^(['"])(.*)\1$/, '$2');
const profile = webProfileContract(configValue);
const configuredDomain = configValue('DOMAIN');
assert.equal(Boolean(cspManifest.documents['organizers-page']), profile.organizerEnabled,
  'organizer document must match the configured tenant');
if (profile.organizerEnabled) {
  const organizerHtml = await readFile(path.join(buildDir, 'organizers-page'), 'utf8');
  const media = new Set([...organizerHtml.matchAll(/\/organizers-media\/[A-Za-z0-9._/-]+/g)].map(match => match[0]));
  assert.ok(media.size > 0, 'organizer page lacks product media');
  for (const asset of media) await access(path.join(buildDir, asset.slice(1)));
}

const configuredAppName = configValue('APP_NAME');
const legalPages = [
  ['PRIVACY_URL', '/privacy/', 'privacy/index.html'],
  ['PRIVACY_CHOICES_URL', '/privacy/choices/', 'privacy/choices/index.html'],
  ['TERMS_URL', '/terms/', 'terms/index.html'],
  ['SUPPORT_URL', '/support/', 'support/index.html'],
];
const expectedLegalOrigin = `https://${configuredDomain}`;
const legalBodies = [];
for (const [key, expectedPath, output] of legalPages) {
  const configuredUrl = configValue(key);
  assert.ok(configuredUrl, `project.conf is missing ${key}`);
  const url = new URL(configuredUrl);
  assert.equal(url.origin, expectedLegalOrigin, `${key} must use the configured deploy origin`);
  assert.equal(url.pathname, expectedPath, `${key} must use the canonical path`);
  assert.equal(url.search, '', `${key} must not contain a query`);
  assert.equal(url.hash, '', `${key} must not contain a fragment`);
  const body = await readFile(path.join(buildDir, output), 'utf8');
  assert.match(body, profile.legalNavigationMarker, `${output} is not a rendered legal page`);
  assert.match(body, /<h1>[^<]+<\/h1>/, `${output} lacks its legal heading`);
  assert.match(body, new RegExp(`<title>[^<]+ \\| ${configuredAppName.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}</title>`), `${output} has foreign tenant branding`);
  assert.doesNotMatch(body, /window\.__FESTAPP_BUILD_VERSION__/, `${output} resolved to the Flutter SPA shell`);
  for (const [, navigationPath] of legalPages) {
    assert.match(body, new RegExp(`href="${navigationPath.replaceAll('/', '\\/')}"`), `${output} lacks the canonical legal navigation`);
  }
  legalBodies.push(body);
}
assert.equal(new Set(legalBodies).size, legalBodies.length, 'legal routes resolve to duplicate fallback content');
const deleteAccountUrl = configValue('DELETE_ACCOUNT_URL');
assert.ok(deleteAccountUrl, 'project.conf is missing DELETE_ACCOUNT_URL');
const parsedDeleteAccountUrl = new URL(deleteAccountUrl);
assert.equal(parsedDeleteAccountUrl.origin, expectedLegalOrigin, 'DELETE_ACCOUNT_URL must use the configured deploy origin');
assert.equal(parsedDeleteAccountUrl.pathname, '/delete-account/', 'DELETE_ACCOUNT_URL must use the canonical path');
const deleteAccountBody = await readFile(path.join(buildDir, 'delete-account/index.html'), 'utf8');
assert.match(deleteAccountBody, profile.deletionPageMarker, 'account deletion route lacks its confirmation page');
assert.match(deleteAccountBody, /href="\/privacy\/choices/, 'account deletion page lacks the privacy choices link');
const supabaseUrl = configValue('SUPABASE_URL');
const expectedAnonKey = configValue('SUPABASE_ANON_KEY');
const expectedAuthStorageKey = resolvedAuthStorageKey(
  supabaseUrl,
  configValue('SUPABASE_AUTH_STORAGE_KEY'),
);
const parsedSupabaseUrl = new URL(supabaseUrl);
assert.equal(parsedSupabaseUrl.protocol, 'https:', 'project.conf SUPABASE_URL must use HTTPS');
assert.equal(parsedSupabaseUrl.origin + '/', parsedSupabaseUrl.href.replace(/\/?$/, '/'),
  'project.conf SUPABASE_URL must be an origin without a path, query, or fragment');
const expectedProjectRef = parsedSupabaseUrl.hostname.match(/^([a-z0-9]+)\.supabase\.co$/)?.[1];
const activationTenantId = configValue('BACKEND_ACTIVATION_TENANT_ID');
const activationPhase = configValue('BACKEND_ACTIVATION_PHASE');
const activationCanonicalUrl = configValue('BACKEND_ACTIVATION_CANONICAL_SUPABASE_URL');
const activationCanonicalKey = configValue('BACKEND_ACTIVATION_CANONICAL_SUPABASE_ANON_KEY');
const activationCanonicalOrganizationValue = configValue(
  'BACKEND_ACTIVATION_CANONICAL_ORGANIZATION_ID',
);
const activationValues = [
  activationTenantId,
  activationPhase,
  activationCanonicalUrl,
  activationCanonicalKey,
  activationCanonicalOrganizationValue,
];
const activationEnabled = activationValues.some(Boolean);
let expectedCanonicalProfileSha256 = '';
assert.equal(
  activationValues.every(Boolean),
  activationEnabled,
  'backend activation configuration must be complete or entirely disabled',
);
assert.ok(expectedAnonKey, 'project.conf is missing SUPABASE_ANON_KEY');
const expectedDeleteAccountOrigin = activationPhase === 'canonical'
  ? activationCanonicalUrl
  : supabaseUrl;
const expectedDeleteAccountKey = activationPhase === 'canonical'
  ? activationCanonicalKey
  : expectedAnonKey;
assert.ok(
  deleteAccountBody.includes(`${expectedDeleteAccountOrigin}/functions/v1/confirm-account-deletion`),
  'account deletion page targets the wrong backend',
);
assert.ok(
  deleteAccountBody.includes(expectedDeleteAccountKey),
  'account deletion page uses the wrong anon key',
);
const anonPayload = JSON.parse(
  Buffer.from(expectedAnonKey.split('.')[1] || '', 'base64url').toString('utf8'),
);
assert.equal(anonPayload.role, 'anon', 'project.conf Supabase JWT must use the anon role');
assert.equal(anonPayload.iss, 'supabase', 'project.conf Supabase JWT must be issued by Supabase');
if (expectedProjectRef) {
  assert.equal(
    anonPayload.ref,
    expectedProjectRef,
    'project.conf anon JWT belongs to a different Supabase project',
  );
}
assert.ok(
  main.includes(Buffer.from(expectedAnonKey)),
  'compiled Flutter bundle does not contain the configured Supabase anon key',
);
if (activationEnabled) {
  assert.match(activationTenantId, /^[a-z0-9][a-z0-9-]*$/,
    'backend activation tenant must be a lowercase slug');
  assert.ok(['legacy', 'canonical'].includes(activationPhase),
    'backend activation phase must be legacy or canonical');
  assert.equal(parseSupabaseOrigin(activationCanonicalUrl), 'https://api.festapp.net',
    'canonical activation origin must be https://api.festapp.net');
  assert.notEqual(activationCanonicalUrl, supabaseUrl,
    'legacy and canonical activation origins must be distinct');
  const activationCanonicalOrganizationId = Number(activationCanonicalOrganizationValue);
  assert.ok(Number.isSafeInteger(activationCanonicalOrganizationId) &&
    activationCanonicalOrganizationId > 0,
  'canonical activation organization ID must be a positive integer');
  expectedCanonicalProfileSha256 = canonicalBackendProfileSha256({
    tenantId: activationTenantId,
    canonicalOrigin: parseSupabaseOrigin(activationCanonicalUrl),
    canonicalAnonKey: activationCanonicalKey,
    canonicalOrganizationId: activationCanonicalOrganizationId,
  });
  const canonicalAnonPayload = JSON.parse(
    Buffer.from(activationCanonicalKey.split('.')[1] || '', 'base64url').toString('utf8'),
  );
  assert.equal(canonicalAnonPayload.role, 'anon',
    'canonical activation JWT must use the anon role');
  assert.equal(canonicalAnonPayload.iss, 'supabase',
    'canonical activation JWT must be issued by Supabase');
  assert.ok(main.includes(Buffer.from(activationCanonicalUrl)),
    'compiled Flutter bundle lacks the canonical activation origin');
  assert.ok(main.includes(Buffer.from(activationCanonicalKey)),
    'compiled Flutter bundle lacks the canonical activation key');
  assert.equal(
    await readFile(path.join(buildDir, 'backend-activation.json'), 'utf8'),
    backendActivationDocument(activationTenantId, activationPhase),
    'built activation manifest differs from project.conf',
  );
  const clientSyncConfig = JSON.parse(await readFile(
    path.join(buildDir, 'client-sync-config.json'),
    'utf8',
  ));
  assert.deepEqual(clientSyncConfig, {
    schemaVersion: 1,
    tenantId: activationTenantId,
    syncHeadOrigin: configValue('SYNC_HEAD_ORIGIN'),
    syncAssetOrigin: configValue('SYNC_ASSET_ORIGIN'),
  }, 'built client sync runtime configuration differs from project.conf');
  assert.ok(main.includes(Buffer.from(canonicalBackendActivationSha256(activationTenantId))),
    'compiled Flutter bundle lacks the pinned activation digest');
  assert.ok(main.includes(Buffer.from(expectedCanonicalProfileSha256)),
    'compiled Flutter bundle lacks the canonical profile fingerprint');
}
const loadingLogo = configValue('WEB_LOADING_LOGO_ASSET');
assert.ok(loadingLogo, 'project.conf is missing WEB_LOADING_LOGO_ASSET');
assert.match(
  flutterHtml,
  new RegExp(`<img class="initial-logo" src="${loadingLogo.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}"`),
  'Flutter loader does not use the configured tenant asset',
);
assert.doesNotMatch(flutterHtml, /CSM Ostrava 2026/, 'Flutter loader contains foreign tenant branding');

const flutterConfigPath = path.resolve(path.dirname(configPath), '..', 'lib/app_config.dart');
const flutterConfig = await readFile(flutterConfigPath, 'utf8');
if (activationEnabled) {
  assert.match(
    flutterConfig,
    new RegExp(`static const int backendActivationCanonicalOrganizationId = ${activationCanonicalOrganizationValue};`),
    'generated Flutter canonical organization differs from project.conf',
  );
}
for (const [key, dartName] of [
  ['PRIVACY_URL', 'privacyUrl'],
  ['PRIVACY_CHOICES_URL', 'privacyChoicesUrl'],
  ['TERMS_URL', 'termsUrl'],
  ['SUPPORT_URL', 'supportUrl'],
  ['DELETE_ACCOUNT_URL', 'deleteAccountUrl'],
]) {
  const expected = configValue(key).replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
  assert.match(
    flutterConfig,
    new RegExp(`static const String ${dartName}\\s*=\\s*"${expected}";`),
    `generated Flutter ${dartName} differs from project.conf`,
  );
}
const expectedIsAllUnit = configValue('WEB_IS_ALL_UNIT');
const expectedIsAppSupported = configValue('IS_APP_SUPPORTED');
assert.match(
  flutterConfig,
  new RegExp(`static const bool isAppSupported\\s*=\\s*bool\\.fromEnvironment\\(\\s*'FESTAPP_APP_SUPPORTED',\\s*defaultValue:\\s*${expectedIsAppSupported}\\s*\\);`),
  'generated Flutter isAppSupported differs from project.conf',
);
assert.match(
  worker,
  new RegExp(`const IS_APP_SUPPORTED = ${expectedIsAppSupported};`),
  'service worker public occasion policy differs from project.conf',
);
assert.match(
  flutterConfig,
  new RegExp(`static const bool isAllUnit = ${expectedIsAllUnit};`),
  'generated Flutter isAllUnit differs from project.conf',
);
assert.match(
  worker,
  new RegExp(`const BUILD_VERSION = "${escapedVersion}"`),
  'service worker has a different build version',
);
assert.match(worker, /FESTAPP_QUERY_BUILD_VERSION/);

// Validate the actual published catalogs, not only Flutter's source strings.
const catalogDir = path.resolve(path.dirname(configPath), '..', 'assets/translations');
const catalogs = (await readdir(catalogDir)).filter(filename => filename.endsWith('.json'));
for (const filename of catalogs) {
  const locale = path.basename(filename, '.json');
  const published = JSON.parse(await readFile(path.join(buildDir, 'assets/translations', filename), 'utf8'));
  const canonical = JSON.parse(await readFile(path.join(catalogDir, filename), 'utf8'));
  for (const namespace of ['Waitlist', 'CustomerSelfService', 'FeatureCustomerSelfService']) {
    assert.deepEqual(published[namespace], canonical[namespace], `published ${locale} ${namespace} translations differ from canonical source`);
  }
  assert.deepEqual(published.Scanner, canonical.Scanner, `published ${locale} scanner translations differ from canonical source`);
  assert.deepEqual(published.FeatureBlueprint, canonical.FeatureBlueprint, `published ${locale} blueprint translations differ from canonical source`);
}

const siteManifest = JSON.parse(siteManifestText);
const configuredStartPath = new URL(siteManifest.start_url, 'https://festapp.test')
  .pathname.replace(/\/$/, '');
const expectedForcedPath = configuredStartPath || null;
const parseForcedPath = (source, owner) => {
  const match = source.match(/const FORCED_OCCASION_PATH = (null|"[^"]+");/);
  assert.ok(match, `${owner} does not expose its forced-occasion routing contract`);
  return JSON.parse(match[1]);
};
assert.equal(
  parseForcedPath(worker, 'service worker'),
  expectedForcedPath,
  'service worker routing differs from site.webmanifest start_url',
);
if (target === 'cloudflare') {
  const edgeWorker = await readFile(path.join(buildDir, '_worker.js'), 'utf8');
  assert.deepEqual(JSON.parse(edgeWorker.match(/^const CSP_MANIFEST = (.+);$/m)?.[1] || 'null'), cspManifest, 'Worker CSP differs from final documents');
  assert.match(
    edgeWorker,
    new RegExp(`const IS_APP_SUPPORTED = ${expectedIsAppSupported};`),
    'edge worker public occasion policy differs from project.conf',
  );
  assert.equal(
    parseForcedPath(edgeWorker, 'edge worker'),
    expectedForcedPath,
    'edge worker routing differs from site.webmanifest start_url',
  );
}

const authStorageKey = authBridge.match(
  /const SUPABASE_KEY = '([^']+)'/,
)?.[1];
assert.equal(
  authStorageKey,
  expectedAuthStorageKey,
  'auth bridge does not use the configured Supabase storage key',
);
const webAssetDir = path.join(buildDir, 'web-assets');
const webAssetFiles = (await readdir(webAssetDir)).filter((name) => name.endsWith('.js'));
const webAssetSources = await Promise.all(
  webAssetFiles.map((name) => readFile(path.join(webAssetDir, name), 'utf8')),
);
const webAssetBytes = Buffer.from(webAssetSources.join('\n'));
assert.ok(
  webAssetBytes.includes(Buffer.from(supabaseUrl)),
  'vanilla web bundle does not contain the configured Supabase origin',
);
assert.ok(
  webAssetBytes.includes(Buffer.from(expectedAnonKey)),
  'vanilla web bundle does not contain the configured Supabase anon key',
);
if (activationEnabled) {
  assert.ok(webAssetBytes.includes(Buffer.from(activationCanonicalUrl)),
    'vanilla web bundle lacks the canonical activation origin');
  assert.ok(webAssetBytes.includes(Buffer.from(activationCanonicalKey)),
    'vanilla web bundle lacks the canonical activation key');
  assert.ok(webAssetBytes.includes(Buffer.from(expectedCanonicalProfileSha256)),
    'vanilla web bundle lacks the canonical profile fingerprint');
}
const bundledCloudOrigins = new Set(
  webAssetSources.flatMap((source) =>
    [...source.matchAll(/https:\/\/[a-z0-9]+\.supabase\.co/g)].map((match) => match[0]),
  ),
);
assert.deepEqual(
  [...bundledCloudOrigins],
  [
    ...(expectedProjectRef ? [supabaseUrl] : []),
    ...(activationCanonicalUrl?.match(/^https:\/\/[a-z0-9]+\.supabase\.co$/)
      ? [activationCanonicalUrl] : []),
  ],
  'vanilla web bundle contains a stale Supabase Cloud origin',
);
const bundledAuthKeys = new Set(
  webAssetSources.flatMap((source) =>
    [...source.matchAll(/sb-[a-z0-9-]+-auth-token/g)].map((match) => match[0]),
  ),
);
assert.deepEqual(
  [...bundledAuthKeys],
  [authStorageKey],
  'web client and auth bridge disagree on the Supabase session storage key',
);

console.log(`verify_web_build: ok (${expectedVersion})`);
