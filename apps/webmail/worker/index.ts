import { buildExport, exportKey, exportQueue, sweepExports } from "./exportJob";
import { observeExportStream, type ExportTransferState } from './exportTransfer';
import { classifySpam, excerpt, type DecisionsAi } from './classification';
import { digest, imageContentType, inlineType, MAX_MAIL_BYTES, MAX_UPLOAD_BYTES, parseInbound, tidyFilename, UUID } from './mail';
import { authentication, dmarcAlignedSender } from './delivery';
import { inbound, legacyRecipient, recoveryQueue, matchesRecipientDomain, type Envelope, type InboundBindings, type InventoryReceipt, type Receipt, type ReceiveResult } from './inbound';
import { originalWithoutBcc } from './original';
import { readMailPalette } from '../src/theme';

type Env = InboundBindings & {
  AI?: DecisionsAi;
  WEBMAIL_DURABLE_INBOUND_DOMAINS?: string;
  WEBMAIL_SPAM_ALLOWLIST_DOMAINS?: string;
  WEBMAIL_SPAM_LINK_EVIDENCE_DOMAINS?: string;
  WEBMAIL_INBOUND_OPERATIONS_TOKEN?: string;
  ASSETS: Fetcher;
  MAIL: R2Bucket;
  EXPORTS?: R2Bucket;
  EXPORT_SIGNAL?: Queue<string>;
  SUPABASE_URL: string;
  SUPABASE_ANON_KEY: string;
  WEBMAIL_TRANSPORT_TOKEN: string;
  WEBMAIL_STORAGE_TOKEN: string;
  LOGIN_ORGANIZATIONS?: string;
  WORKSPACE_IMPORT_TOKEN?: string;
  WORKSPACE_IMPORT_ORGANIZATION?: string;
};

type Attachment = { id: string; name: string; type: string; size: number; cid?: string };
type Scope = { ok: boolean; key?: string; name?: string; type?: string; size?: number; allowRawBcc?: boolean };
type OrganizationConfig = { id: number; name: string; brandName?: string; mailOrigin?: string; appOrigin?: string; newsletterOnly?: boolean; prefixEmail?: boolean; palette?: unknown; timeZone?: string; iosStoreUrl?: string; androidStoreUrl?: string; mailboxNoticeSender?: string; mailboxNoticeWrapper?: string; mailboxNoticeGuide?: { login: string; mailbox: string } };
const FILE_ROOT = 'mail';
const paidSenderCache = new Map<string, number>();
const PAID_SENDER_CACHE_MS = 60_000;
const PAID_SENDER_CACHE_LIMIT = 2048;


function response(value: unknown, status = 200) {
  return Response.json(value, { status, headers: { 'cache-control': 'no-store', 'x-content-type-options': 'nosniff' } });
}

function authorization(request: Request) {
  return request.headers.get('authorization')?.match(/^Bearer (\S+)$/)?.[1];
}

async function supabase<T>(env: Env, path: string, token: string, data?: unknown): Promise<T> {
  return await backendJson<T>(path === '/auth/v1/user' ? 'auth_user' : 'mailbox_scope', new URL(path, env.SUPABASE_URL), {
    method: data === undefined ? 'GET' : 'POST',
    headers: {
      apikey: env.SUPABASE_ANON_KEY,
      authorization: `Bearer ${token}`,
      'content-type': 'application/json',
    },
    body: data === undefined ? undefined : JSON.stringify(data),
  });
}

class BackendError extends Error {
  constructor(readonly operation: string, readonly status: number) { super('Poštovní služba nepřijala požadavek'); }
}

async function backendJson<T>(operation: string, url: URL, init: RequestInit): Promise<T> {
  try {
    const result = await fetch(url, { ...init, redirect: 'manual' });
    if (!result.ok) throw new BackendError(operation, result.status);
    return await result.json() as T;
  } catch (error) {
    if (error instanceof BackendError) throw error;
    throw new BackendError(operation, 503);
  }
}

async function serviceRpc<T>(env: Env, name: string, data: unknown, timeout = 20_000): Promise<T> {
  return await backendJson<T>(name, new URL(`/functions/v1/webmail-transport/${name}`, env.SUPABASE_URL), {
    method: 'POST', headers: { authorization: `Bearer ${env.WEBMAIL_TRANSPORT_TOKEN}`, 'content-type': 'application/json' },
    body: JSON.stringify(data), signal: AbortSignal.timeout(timeout),
  });
}

function mailboxRpc<T>(env: Env, token: string, action: string, data: unknown) {
  return supabase<T>(env, '/rest/v1/rpc/webmail', token, { p_action: action, p_data: data });
}

async function sameSecret(left: string, right: string) {
  const [a, b] = await Promise.all([digest(left), digest(right)]);
  let different = 0;
  for (let i = 0; i < a.length; i++) different |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return different === 0;
}

function resolveRecipient(env: Env, recipient: string, timeout?: number) {
  return serviceRpc<{ mailboxId: string } | null>(env, 'webmail_resolve_recipient', { p_recipient: recipient }, timeout);
}

async function receive(message: ForwardableEmailMessage, env: Env) {
  if (message.rawSize > MAX_MAIL_BYTES) {
    message.setReject('Message size exceeds the mailbox limit');
    return;
  }
  const recipient = message.to.toLowerCase();
  if (matchesRecipientDomain(recipient, env.WEBMAIL_DURABLE_INBOUND_DOMAINS)) {
    try {
      await durable(env).receive(message);
    } catch {
      // Keep envelope addresses, raw object metadata and platform errors out of logs.
      throw new Error('webmail_inbound_temporarily_unavailable');
    }
    return;
  }
  const mailbox = await resolveRecipient(env, recipient);
  if (!mailbox) {
    message.setReject('Unknown or unavailable mailbox');
    return;
  }
  if (!UUID.test(mailbox.mailboxId)) throw new Error('Invalid route response');
  const raw = await new Response(message.raw).arrayBuffer();
  if (raw.byteLength > MAX_MAIL_BYTES) {
    message.setReject('Message size exceeds the mailbox limit');
    return;
  }
  const result = await materialize(env, mailbox.mailboxId, raw, message.from, recipient);
  if (result.quotaExceeded && result.mailboxId === mailbox.mailboxId) {
    message.setReject('Mailbox quota exceeded');
    return;
  }
  if (!result.id || result.mailboxId !== mailbox.mailboxId) throw new Error('Message was not recorded');
}

function uuidFromHash(hex: string) {
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20, 32)}`;
}

async function materialize(env: Env, mailboxId: string, raw: ArrayBuffer, sender: string, recipient: string,
  envelope?: Envelope, recoverySilent = false): Promise<ReceiveResult> {
  const parsed = await parseInbound(raw, sender, recipient, envelope?.id).catch(error => {
    if (!envelope) throw error;
    return null;
  });
  if (!parsed) return { blocked: 'invalid_mime' };
  const { attachments, completeBody, ...mail } = parsed;
  const objectId = envelope ? uuidFromHash(envelope.id) : crypto.randomUUID();
  const prefix = `${FILE_ROOT}/${mailboxId}/incoming/${mail.digest}/${objectId}`;
  const rawKey = `${prefix}/original.eml`;

  async function put(key: string, data: ArrayBuffer, contentType: string, sha256: string) {
    // Only the live Email Worker writes this stamp. Archive uploads cannot supply it.
    const customMetadata = key === rawKey ? { smtpRecipient: recipient } : undefined;
    if (!envelope) {
      await env.MAIL.put(key, data, { httpMetadata: { contentType }, customMetadata });
      return;
    }
    const object = await env.MAIL.put(key, data, {
      onlyIf: { etagDoesNotMatch: '*' }, sha256, httpMetadata: { contentType }, customMetadata,
    }) ?? await env.MAIL.head(key);
    if (!matchesArchiveObject(object, data.byteLength, sha256)) throw new Error('inbound_file_unavailable');
  }

  await put(rawKey, raw, 'message/rfc822', envelope?.rawHash ?? '');
  const refs = [];
  for (let i = 0; i < attachments.length; i++) {
    const { content, digest: hash, ...attachment } = attachments[i];
    const id = uuidFromHash(await digest(`${mail.digest}/${i}/${hash}`));
    const key = `${prefix}/attachments/${id}`;
    await put(key, content, attachment.type, hash);
    refs.push({ ...attachment, id, key });
  }
  const verifiedSender = dmarcAlignedSender(raw, recipient, mail.from);
  const domain = verifiedSender?.split('@').at(-1);
  const senderKey = verifiedSender ? JSON.stringify([env.SUPABASE_URL, mailboxId, verifiedSender]) : null;
  const listedDomain = domain && env.WEBMAIL_SPAM_ALLOWLIST_DOMAINS?.split(',').some(entry => entry.trim() === domain);
  let bypassSpam = Boolean(listedDomain || (senderKey && (paidSenderCache.get(senderKey) ?? 0) > Date.now()));
  let classification;
  let spamFingerprint: string | undefined;
  let reuseSpam = false;
  if (!bypassSpam) {
    if (verifiedSender && !recoverySilent && completeBody && (mail.text.trim() || mail.html.trim())) {
      // Ignore delivery metadata while retaining the complete content, including link targets.
      spamFingerprint = await digest(JSON.stringify([
        'webmail-spam-v1', verifiedSender, mail.subject, mail.replyTo,
        mail.text.replace(/\r\n?/g, '\n').trim(), mail.html.replace(/\r\n?/g, '\n').trim(),
        attachments.map(({ digest, name, cid, type }) => [digest, name, cid, type]),
      ]));
    }
    const structuredLinks = matchesRecipientDomain(recipient, env.WEBMAIL_SPAM_LINK_EVIDENCE_DOMAINS);
    const state = env.AI && !recoverySilent ? excerpt(mail, structuredLinks) : undefined;
    const wantsClassification = Boolean(state?.subject || state?.body);
    if (verifiedSender || wantsClassification) {
      // Share the reservation request with the authenticated sender lookup.
      const permit = await serviceRpc<{ allowed: boolean; paidParticipant?: boolean; reuseSpam?: boolean }>(env, 'webmail_reserve_classification', {
        p_mailbox: mailboxId, p_recipient: recipient, p_digest: wantsClassification ? mail.digest : null,
        ...(verifiedSender && { p_authenticated_from: verifiedSender }),
        ...(spamFingerprint && { p_spam_fingerprint: spamFingerprint }),
      }, 2000).catch(() => null);
      if (senderKey && permit?.paidParticipant === true) {
        bypassSpam = true;
        spamFingerprint = undefined;
        if (paidSenderCache.size >= PAID_SENDER_CACHE_LIMIT) paidSenderCache.clear();
        paidSenderCache.set(senderKey, Date.now() + PAID_SENDER_CACHE_MS);
      } else if (spamFingerprint && permit?.reuseSpam === true) {
        reuseSpam = true;
      } else if (env.AI && state && permit?.allowed === true) {
        const receipt = await classifySpam(env.AI, state, undefined, structuredLinks);
        // Old databases can settle the charge and still deliver the message.
        classification = receipt.outcome === 'suspicious'
          ? { ...receipt, outcome: 'keep', verdict: 'suspicious' }
          : receipt;
      }
    }
  }
  try {
    return await serviceRpc<ReceiveResult>(env, 'webmail_receive', {
      p_data: { ...mail, classification, ...(bypassSpam && { spamAllowlisted: true }), mailboxId, rawKey, rawSize: raw.byteLength, attachments: refs,
        ...(spamFingerprint && { spamFingerprint }), ...(reuseSpam && { reuseSpam }),
        ...(envelope && { deliveryId: envelope.id, rawHash: envelope.rawHash, recoverySilent }) },
    });
  } catch (error) {
    if (envelope && error instanceof BackendError && error.status === 422) return { blocked: 'invalid_payload' };
    if (envelope && error instanceof BackendError && error.status === 413) return { blocked: 'payload_too_large' };
    throw error;
  }
}

function durable(env: Env) {
  return inbound(env, {
    resolveRecipient: async (recipient) => {
      try { return await resolveRecipient(env, recipient, 2500); }
      catch (error) {
        if (error instanceof BackendError && (error.status >= 500 || error.status === 429)) return undefined;
        throw error;
      }
    },
    receipts: (ids) => serviceRpc<Receipt[]>(env, 'webmail_inbound_receipts', { p_ids: ids }),
    deliver: (envelope, raw, silent) =>
      materialize(env, envelope.mailboxId, raw, envelope.sender, envelope.recipient, envelope, silent),
  });
}

async function inboundOperations(request: Request, env: Env, url: URL, token?: string) {
  const secret = env.WEBMAIL_INBOUND_OPERATIONS_TOKEN;
  if (!secret || secret.length < 32 || !token || !await sameSecret(token, secret)) {
    return response({ error: 'Přístup odepřen.' }, 403);
  }
  const delivery = durable(env);
  if (request.method === 'GET' && url.pathname === '/internal/inbound/status') return response(await delivery.status());
  if (request.method === 'GET' && ['/internal/inbound/compare', '/internal/inbound/inventory'].includes(url.pathname)) {
    const from = Number(url.searchParams.get('from'));
    const to = Number(url.searchParams.get('to'));
    const after = url.searchParams.get('after') ?? '';
    if (!Number.isSafeInteger(from) || from <= 0 || !Number.isSafeInteger(to) || to <= from
      || (after && !/^[a-f0-9]{64}$/.test(after))) return response({ error: 'Neplatný interval nebo kurzor.' }, 400);
    if (url.pathname === '/internal/inbound/inventory') {
      return response(await delivery.inventory(from, to, after, env.MAIL,
        ids => serviceRpc<InventoryReceipt[]>(env, 'webmail_inbound_inventory', { p_ids: ids })));
    }
    return response(await delivery.compare(from, to, after));
  }
  const retry = url.pathname.match(/^\/internal\/inbound\/retry\/([a-f0-9]{64})$/);
  if (request.method === 'POST' && retry) {
    const queued = await delivery.retry(retry[1]);
    return response({ queued }, queued ? 202 : 409);
  }
  return response({ error: 'Cesta nebyla nalezena.' }, 404);
}

async function upload(request: Request, env: Env, token: string, mailboxId: string) {
  const length = Number(request.headers.get('content-length'));
  if (!Number.isSafeInteger(length) || length < 1 || length > MAX_UPLOAD_BYTES) return response({ error: 'Příloha může mít nejvýše 7 MiB.' }, 413);
  const [scope, user] = await Promise.all([
    mailboxRpc<Scope>(env, token, 'attachment_scope', { mailboxId, write: true, size: length }),
    supabase<{ id: string }>(env, '/auth/v1/user', token),
  ]);
  if (!scope.ok || !UUID.test(user.id)) return response({ error: 'Přístup odepřen.' }, 403);
  const contents = await request.arrayBuffer();
  if (contents.byteLength !== length) return response({ error: 'Neúplný soubor.' }, 400);
  const image = imageContentType(new Uint8Array(contents, 0, Math.min(12, length)));
  const inline = new URL(request.url).searchParams.get('inline') === '1';
  if (inline && !image) return response({ error: 'Vložte obrázek ve formátu PNG, JPEG, GIF nebo WebP.' }, 415);
  const id = crypto.randomUUID();
  const name = tidyFilename(new URL(request.url).searchParams.get('name') ?? '');
  const type = image ?? 'application/octet-stream';
  const attachment: Attachment = { id, name, type, size: length, ...(inline ? { cid: `${id}@festapp.net` } : {}) };
  const key = `${FILE_ROOT}/${mailboxId}/uploads/${id}`;
  await serviceRpc(env, 'webmail_register_upload', { p_data: { ...attachment, mailboxId, userId: user.id } });
  try {
    await env.MAIL.put(key, contents, { httpMetadata: { contentType: type } });
  } catch {
    throw new BackendError('write_upload', 503);
  }
  return response(attachment, 201);
}

function fileResponse(object: Pick<R2ObjectBody, 'body' | 'size'>, scope: Pick<Scope, 'name' | 'type'>, shouldInline: boolean) {
  const safeType = inlineType(scope.type ?? '');
  const inline = shouldInline && safeType !== 'application/octet-stream';
  return new Response(object.body, { headers: {
    'content-type': inline ? safeType : 'application/octet-stream',
    'content-disposition': inline ? 'inline' : `attachment; filename*=UTF-8''${encodeURIComponent(tidyFilename(scope.name ?? '')).replace(/['()*]/g, (c) => '%' + c.charCodeAt(0).toString(16))}`,
    'content-length': String(object.size),
    'cache-control': 'private, no-store',
    'content-security-policy': "default-src 'none'; sandbox",
    'x-content-type-options': 'nosniff',
  } });
}

const ARCHIVE_MAX_BYTES = 100 * 1024 * 1024;
const ARCHIVE_FILE = /^mail\/([a-f0-9-]{36})\/incoming\/([a-f0-9]{64})\/([a-f0-9-]{36})\/(?:original\.eml|attachments\/[a-f0-9-]{36})$/i;

function matchesArchiveObject(object: R2Object | null, size: number | undefined, expected: string | undefined) {
  const sha256 = object?.checksums.sha256;
  if (!object || object.size !== size || !sha256 || !expected) return false;
  return Array.from(new Uint8Array(sha256), (byte) => byte.toString(16).padStart(2, '0')).join('') === expected;
}

async function handleWorkspace(request: Request, env: Env, url: URL, token?: string) {
  const organization = Number(env.WORKSPACE_IMPORT_ORGANIZATION);
  if (!env.WORKSPACE_IMPORT_TOKEN || !Number.isSafeInteger(organization) || organization <= 0 || !token || !await sameSecret(token, env.WORKSPACE_IMPORT_TOKEN)) {
    return response({ error: 'Import nemá oprávnění.' }, 403);
  }
  if (request.method !== 'POST') return response({ error: 'Nepodporovaný požadavek.' }, 405);
  if (url.pathname === '/internal/workspace/file') {
    const recipient = url.searchParams.get('recipient') || '';
    const key = url.searchParams.get('key') || '';
    const sha256 = url.searchParams.get('sha256') || '';
    const match = key.match(ARCHIVE_FILE);
    const size = Number(request.headers.get('content-length'));
    if (!match || !/^[0-9a-f]{64}$/.test(sha256) || !Number.isSafeInteger(size) || size < 0 || size > ARCHIVE_MAX_BYTES || (!request.body && size > 0)) return response({ error: 'Neplatný archivní soubor.' }, 400);
    const target = await serviceRpc<{ mailboxId: string } | null>(env, 'webmail_workspace_target', { p_organization: organization, p_recipient: recipient });
    if (!target || target.mailboxId !== match[1]) return response({ error: 'Cílová schránka nebyla nalezena.' }, 404);
    const bytes = await env.MAIL.put(key, request.body ?? new Uint8Array(0), { onlyIf: { etagDoesNotMatch: '*' }, sha256, httpMetadata: { contentType: key.endsWith('/original.eml') ? 'message/rfc822' : 'application/octet-stream' } });
    if (!matchesArchiveObject(bytes ?? await env.MAIL.head(key), size, sha256)) return response({ error: 'Neúplný archivní soubor.' }, 400);
    return response({ size }, 201);
  }
  const body = await request.json() as { recipient: string; sourceKeys?: string[]; digest?: string; mailboxId?: string; rawKey?: string; rawSize?: number; rawSha256?: string;
    attachments?: { id: string; key: string; size: number; sha256: string }[] };
  if (url.pathname === '/internal/workspace/target') return response(await serviceRpc(env, 'webmail_workspace_target', { p_organization: organization, p_recipient: body.recipient }));
  if (url.pathname === '/internal/workspace/receipts') return response(await serviceRpc(env, 'webmail_workspace_receipts', {
    p_organization: organization, p_recipient: body.recipient, p_source_keys: body.sourceKeys,
  }));
  if (url.pathname === '/internal/workspace/record') {
    const key = body.rawKey?.match(ARCHIVE_FILE);
    if (!key || !body.rawKey?.endsWith('/original.eml') || body.mailboxId !== key[1] || body.digest !== key[2]) return response({ error: 'Neplatná cesta k originálu.' }, 400);
    const prefix = body.rawKey.slice(0, -'original.eml'.length);
    for (const attachment of body.attachments ?? []) {
      if (!UUID.test(attachment.id) || attachment.key !== prefix + 'attachments/' + attachment.id ||
          !matchesArchiveObject(await env.MAIL.head(attachment.key), attachment.size, attachment.sha256)) return response({ error: 'Archivní příloha chybí.' }, 409);
    }
    if (!matchesArchiveObject(await env.MAIL.head(body.rawKey), body.rawSize, body.rawSha256)) return response({ error: 'Originál archivní zprávy chybí.' }, 409);
    return response(await serviceRpc(env, 'webmail_import_workspace', { p_data: { ...body, organization } }));
  }
  return response({ error: 'Cesta nebyla nalezena.' }, 404);
}

function configuredAppOrigin(appOrigin?: string) {
  if (!appOrigin || !URL.canParse(appOrigin)) return null;
  const origin = new URL(appOrigin);
  return origin.protocol === 'https:' && origin.origin === appOrigin ? origin : null;
}

async function tenantBrandImage(path: '/brand-logo-light.svg' | '/android-chrome-192x192.png',
  contentType: 'image/svg+xml' | 'image/png', appOrigin?: string, method = 'GET') {
  const origin = configuredAppOrigin(appOrigin);
  if (!origin) return new Response(null, { status: 404 });
  const image = await fetch(new URL(path, origin), {
    method, redirect: 'manual', signal: AbortSignal.timeout(5000),
  });
  const type = image.headers.get('content-type')?.split(';')[0]?.trim();
  if (!image.ok || type !== contentType) {
    await image.body?.cancel();
    return new Response(null, { status: 404 });
  }
  return new Response(image.body, { headers: {
    'content-type': contentType,
    'cache-control': 'public, max-age=300',
    'content-security-policy': "default-src 'none'; img-src data:; sandbox",
    'x-content-type-options': 'nosniff',
  } });
}

async function appVersion(appOrigin?: string) {
  const origin = configuredAppOrigin(appOrigin);
  if (!origin) return response(null, 404);
  const upstream = await fetch(new URL('/festapp-version.json', origin), {
    // Older Worker compatibility dates reject the 'error' redirect mode.
    // Inspect the status ourselves so the request never follows a redirect.
    redirect: 'manual', signal: AbortSignal.timeout(5000),
  });
  if (!upstream.ok) {
    await upstream.body?.cancel();
    return response(null, 502);
  }
  const { version } = await upstream.json() as { version?: unknown };
  return typeof version === 'string' && version.length <= 64 && /^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?\+\d+$/.test(version)
    ? response({ version }) : response(null, 502);
}

const sharedMailOrigin = 'https://mail.festapp.net';

function webmailBrand(name: unknown) {
  return typeof name === 'string' && name.length <= 80 ? name : undefined;
}

async function webmailPage(request: Request, env: Env, origin: string) {
  const organizations = JSON.parse(env.LOGIN_ORGANIZATIONS || '[]') as OrganizationConfig[];
  const dedicated = origin === sharedMailOrigin ? [] : organizations.filter(({ mailOrigin }) => mailOrigin === origin);
  const brand = dedicated.length === 1 ? webmailBrand(dedicated[0].brandName) : undefined;
  if (!['GET', 'HEAD'].includes(request.method)) return env.ASSETS.fetch(request);
  if (new URL(request.url).pathname === '/favicon.ico') {
    if (dedicated.length === 1 && dedicated[0].appOrigin) {
      const icon = await tenantBrandImage('/android-chrome-192x192.png', 'image/png',
        dedicated[0].appOrigin, request.method).catch(() => null);
      if (icon?.ok) return icon;
    }
    const fallback = new URL('/mail-icon.svg', origin);
    return env.ASSETS.fetch(new Request(fallback, { method: request.method }));
  }

  const headers = new Headers(request.headers);
  headers.delete('if-none-match');
  headers.delete('if-modified-since');
  headers.delete('range');
  const asset = await env.ASSETS.fetch(new Request(request, { headers }));
  if (asset.status !== 200 || !asset.headers.get('content-type')?.startsWith('text/html')) return asset;

  const branded = new Response(asset.body, asset);
  branded.headers.delete('etag');
  branded.headers.delete('last-modified');
  if (!asset.body) return branded;
  const rewriter = new HTMLRewriter()
    .on('link[rel~="icon"]', { element(link) { link.remove(); } })
    .on('head', { element(head) { head.append('<link rel="icon" href="/favicon.ico?mail-icon=1">', { html: true }); } });
  if (brand) {
    rewriter.on('title', {
      element(title) {
        title.setInnerContent(brand);
        title.setAttribute('data-mail-brand', brand);
      },
    });
  }
  return rewriter.transform(branded);
}

async function handle(request: Request, env: Env, context?: ExecutionContext) {
  const url = new URL(request.url);
  if (!url.pathname.startsWith('/mail-api/') && !url.pathname.startsWith('/internal/')) {
    return webmailPage(request, env, url.origin);
  }
  // The reader's srcdoc sets its own data-only image policy. After consent or
  // validation of newsletter images, render sanitized content in this frame.
  if (request.method === 'GET' && url.pathname === '/mail-api/image-frame') {
    return new Response('<!doctype html><html><head></head><body></body></html>', { headers: {
      'content-type': 'text/html; charset=utf-8',
      'content-security-policy': "default-src 'none'; img-src data: https:; style-src 'unsafe-inline'; frame-ancestors 'self'; base-uri 'none'; form-action 'none'; sandbox allow-same-origin allow-popups allow-popups-to-escape-sandbox",
      'referrer-policy': 'no-referrer',
      'x-content-type-options': 'nosniff',
    } });
  }
  if (request.method === 'GET' && ['/mail-api/config', '/mail-api/brand-logo', '/mail-api/app-version'].includes(url.pathname)) {
    const organizations = JSON.parse(env.LOGIN_ORGANIZATIONS || '[]') as OrganizationConfig[];
    const shared = url.origin === sharedMailOrigin;
    const dedicated = shared ? [] : organizations.filter(({ mailOrigin }) => mailOrigin === url.origin);
    if (dedicated.length > 1) throw new BackendError('organization_origin', 503);
    if (url.pathname === '/mail-api/brand-logo') {
      return await tenantBrandImage('/brand-logo-light.svg', 'image/svg+xml', dedicated[0]?.appOrigin);
    }
    const selected = shared ? organizations
      : dedicated.length ? dedicated : organizations.filter((organization) => !organization.mailOrigin);
    if (url.pathname === '/mail-api/app-version') {
      const organization = selected.find(({ id }) => String(id) === url.searchParams.get('organization'));
      return await appVersion(organization?.appOrigin);
    }
    return response({ url: env.SUPABASE_URL, anonKey: env.SUPABASE_ANON_KEY, shared: shared || undefined,
      organizations: selected.map(({ id, name, brandName, mailOrigin, appOrigin, newsletterOnly, prefixEmail, palette, timeZone, iosStoreUrl, androidStoreUrl, mailboxNoticeSender, mailboxNoticeWrapper, mailboxNoticeGuide }) => ({
        id, name, brandName: webmailBrand(brandName),
        mailOrigin, appOrigin, newsletterOnly: newsletterOnly === true || undefined, prefixEmail, palette: readMailPalette(palette) ?? undefined,
        iosStoreUrl, androidStoreUrl, mailboxNoticeSender, mailboxNoticeWrapper, mailboxNoticeGuide,
        timeZone: typeof timeZone === 'string' && timeZone.length <= 64 ? timeZone : undefined,
      })) });
  }
  const token = authorization(request);
  if (url.pathname.startsWith('/internal/inbound/')) return await inboundOperations(request, env, url, token);
  if (url.pathname.startsWith('/internal/workspace/')) return await handleWorkspace(request, env, url, token);
  const internal = url.pathname.match(/^\/internal\/files\/([^/]+)\/([^/]+)$/);
  if (internal && request.method === 'GET') {
    if (!token || !env.WEBMAIL_STORAGE_TOKEN || !await sameSecret(token, env.WEBMAIL_STORAGE_TOKEN)) {
      return response({ error: 'Přístup odepřen.' }, 403);
    }
    const [, mailboxId, attachmentId] = internal;
    if (!UUID.test(mailboxId) || !UUID.test(attachmentId)) return response({ error: 'Soubor nebyl nalezen.' }, 404);
    const object = await env.MAIL.get(`${FILE_ROOT}/${mailboxId}/uploads/${attachmentId}`);
    return object ? fileResponse(object, {}, false) : response({ error: 'Soubor nebyl nalezen.' }, 404);
  }
  const archive = url.pathname.match(/^\/mail-api\/exports\/([a-f0-9-]{36})$/);
  if (archive) {
    if (!token) return response({ error: 'webmail_export_denied' }, 401);
    if (!env.EXPORTS || request.method !== 'GET') return response({ error: 'webmail_export_denied' }, 404);
    const id = archive[1];
    const mailboxId = url.searchParams.get('mailbox');
    const organization = Number(url.searchParams.get('organization'));
    if (!UUID.test(id) || !mailboxId || !UUID.test(mailboxId) || !Number.isSafeInteger(organization) || organization<1) {
      return response({ error: 'webmail_export_denied' }, 404);
    }
    const { lease, downloadId } = await supabase<{ lease: string; downloadId?: string }>(env, '/rest/v1/rpc/webmail_export', token,
      { p_action: 'authorize', p_data: { mailboxId, organization, exportId: id } });
    const report = (state: ExportTransferState, bytes: number) => {
      if (!downloadId) return;
      const write = serviceRpc<{ recorded: boolean }>(env, 'webmail_export_worker', {
        p_action: 'download_result', p_data: { downloadId, state, bytes },
      }).then((result) => {
        if (!result.recorded) console.error('webmail_export_observation_unrecorded');
      }).catch(() => { console.error('webmail_export_observation_unavailable'); });
      context?.waitUntil(write);
    };
    let object: R2ObjectBody | null;
    try {
      object = await env.EXPORTS.get(exportKey(id, lease));
    } catch (error) {
      report('stream_error', 0);
      throw error;
    }
    if (!object) {
      report('object_missing', 0);
      return response({ error: 'webmail_export_missing' }, 404);
    }
    const body = downloadId ? observeExportStream(object.body, report) : object.body;
    return fileResponse({ body, size: object.size }, { name: 'festapp-mail.zip', type: 'application/zip' }, false);
  }
  const file = url.pathname.match(/^\/mail-api\/files\/([^/]+)(?:\/([^/]+)\/([^/]+))?$/);
  if (!file) return response({ error: 'Cesta nebyla nalezena.' }, 404);
  if (!token) return response({ error: 'Přihlaste se.' }, 401);
  const [, mailboxId, messageId, attachmentId] = file;
  const delivery = attachmentId === 'delivery';
  const raw = attachmentId === 'original' || delivery;
  if (![mailboxId, messageId, raw ? null : attachmentId].every((id) => !id || UUID.test(id))) return response({ error: 'Soubor nebyl nalezen.' }, 404);
  if (request.method === 'POST' && !messageId) return await upload(request, env, token, mailboxId);
  if (request.method !== 'GET' || !messageId || !attachmentId) return response({ error: 'Nepodporovaný požadavek.' }, 405);
  const scope = await mailboxRpc<Scope>(env, token, 'attachment_scope', { mailboxId, messageId, ...(raw ? { raw: true } : { attachmentId }) });
  if (!scope.ok || !scope.key?.startsWith(`${FILE_ROOT}/${mailboxId}/`)) return response({ error: 'Soubor nebyl nalezen.' }, 404);
  if (delivery) {
    const match = scope.key.match(ARCHIVE_FILE);
    if (!match || !scope.key.endsWith('/original.eml')) return response({});
    const original = await env.MAIL.get(scope.key, { range: { offset: 0, length: 64 * 1024 } });
    if (!original) return response({});
    const prefix = await original.arrayBuffer();
    const recipient = original.customMetadata?.smtpRecipient ??
      await legacyRecipient(env, mailboxId, messageId, match[3], original).catch(() => undefined);
    if (!recipient || recipient.length > 320 || !/^[^<>@,;\s]+@[^<>@,;\s]+$/.test(recipient)) return response({});
    return response({ recipient, ...authentication(prefix, recipient) });
  }
  const object = await env.MAIL.get(scope.key);
  if (!object) return response({ error: 'Soubor nebyl nalezen.' }, 404);
  const body = raw && !scope.allowRawBcc ? await originalWithoutBcc(object.body) : object.body;
  return body ? fileResponse({ body, size: object.size }, scope, url.searchParams.get('inline') === '1')
    : response({ error: 'Stažení originálu není dostupné.' }, 403);
}

async function purge(env: Env) {
  const files = await serviceRpc<{ id: string; key: string }[]>(env, 'webmail_purge_batch', { p_limit: 50 });
  const ids = [];
  for (const file of files) {
    if (!UUID.test(file.id) || !/^mail\/[a-f0-9-]{36}\/(?:uploads\/[a-f0-9-]{36}|incoming\/[a-f0-9]{64}\/[a-f0-9-]{36}\/(?:original\.eml|attachments\/[a-f0-9-]{36}))$/i.test(file.key)) {
      throw new Error('Invalid purge path');
    }
    await env.MAIL.delete(file.key);
    ids.push(file.id);
  }
  if (ids.length) await serviceRpc(env, 'webmail_purge_ack', { p_ids: ids });
}

export default {
  email: receive,
  async queue(batch, env) {
    if (batch.queue === exportQueue) {
      if (!env.EXPORTS) throw new Error('webmail_export_storage_missing');
      for (const message of batch.messages) {
        if (typeof message.body === 'string' && UUID.test(message.body)) {
          await buildExport(message.body, env.MAIL, env.EXPORTS, (action, data) =>
            serviceRpc(env, 'webmail_export_worker', { p_action: action, p_data: data }));
        }
        message.ack();
      }
      return;
    }
    const delivery = durable(env);
    for (const message of batch.messages) {
      if (batch.queue === recoveryQueue) {
        try { await delivery.objectCreated(message.body); }
        catch { throw new Error('webmail_inbound_event_failed'); }
      } else if (batch.queue === 'festapp-webmail-inbound' && typeof message.body === 'string') {
        await delivery.consume(message.body);
      }
      message.ack();
    }
  },
  async scheduled(event, env) {
    if (event.cron === '7,27,47 * * * *') {
      await purge(env);
    } else if (event.cron === '* * * * *') {
      const delivery = durable(env);
      // A failure listing R2 must not prevent existing ledger rows from progressing.
      const operations = [delivery.recover(), delivery.sweep()];
      if (env.EXPORTS && env.EXPORT_SIGNAL) operations.push(sweepExports(env.EXPORTS, env.EXPORT_SIGNAL, (action, data) =>
        serviceRpc(env, 'webmail_export_worker', { p_action: action, p_data: data })));
      const outcomes = await Promise.allSettled(operations);
      if (outcomes.some(item => item.status === 'rejected')) throw new Error('webmail_scheduled_scan_failed');
    }
  },
  async fetch(request, env, context?: ExecutionContext) {
    try {
      return await handle(request, env, context);
    } catch (error) {
      const status = error instanceof BackendError && [401, 403, 404].includes(error.status) ? error.status : 503;
      if (status === 503) {
        console.error('webmail_http_failure', error instanceof BackendError
          ? { operation: error.operation, status: error.status }
          : { operation: request.method === 'POST' ? 'write' : 'read' });
      }
      return response({ error: status === 503 ? 'Pošta je dočasně nedostupná.' : 'Přístup odepřen.' }, status);
    }
  },
} satisfies ExportedHandler<Env>;
