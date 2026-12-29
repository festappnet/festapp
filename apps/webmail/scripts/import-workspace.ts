import { createHash, randomUUID } from 'node:crypto';
import { readFile } from 'node:fs/promises';
import { dirname, resolve } from 'node:path';
import PostalMime, { decodeWords } from 'postal-mime';
import { gmailLabels, gmailState, readArchiveMessages, type ArchiveFiles } from './mbox';
import { parseInbound, UUID } from '../worker/mail';

type LarkMessageMetadata = {
  sourceId?: string;
  sourceThread?: string;
  folder: 'inbox' | 'sent' | 'archive' | 'trash' | 'drafts';
  spam: false;
  sentCopy: boolean;
  labels?: string[];
  read?: boolean;
  starred?: boolean;
  date?: string;
};

type Source = ArchiveFiles & {
  source: string;
  recipient: string;
  expectedCount?: number;
  archiveLabels?: string[];
  emlLabelsBySha256?: Record<string, string[]>;
  larkMessagesBySha256?: Record<string, LarkMessageMetadata>;
};
type Manifest = { workspaceDomain: string; relatedSources?: string[]; mailboxes: Source[] };
type Receipt = { sourceKey: string; rawSha256: string; id: string; mailboxId: string; purged?: boolean };
const digest = (data: Buffer | string) => createHash('sha256').update(data).digest('hex');

function archiveObjectId(identity: string) {
  const hash = digest(identity);
  return `${hash.slice(0, 8)}-${hash.slice(8, 12)}-8${hash.slice(13, 16)}-a${hash.slice(17, 20)}-${hash.slice(20, 32)}`;
}

class Destination {
  constructor(readonly origin: URL, readonly token: string) {}
  async send<T>(action: string, value: object | Buffer, query = new URLSearchParams()) {
    const url = new URL(`/internal/workspace/${action}`, this.origin);
    url.search = query.toString();
    const bytes = Buffer.isBuffer(value) ? new Uint8Array(value as Uint8Array) : null;
    for (let attempt = 0; ; attempt++) {
      const response = await fetch(url, { method: 'POST', redirect: 'error', signal: AbortSignal.timeout(90_000),
        headers: { authorization: `Bearer ${this.token}`, 'content-type': bytes ? 'application/octet-stream' : 'application/json' },
        body: bytes ?? JSON.stringify(value) }).catch((error) => {
          if (attempt === 4) throw error;
          return null;
        });
      if (response?.ok) return await response.json() as T;
      if (attempt === 4 || (response && response.status < 500 && response.status !== 429)) throw new Error(`Import API: ${action}, HTTP ${response?.status ?? 'timeout'}`);
      await new Promise((done) => setTimeout(done, 750 * 2 ** attempt));
    }
  }
  file(recipient: string, key: string, bytes: Buffer, sha256: string) {
    return this.send('file', bytes, new URLSearchParams({ recipient, key, sha256 }));
  }
}

type ArchiveMessage = {
  sourceKey: string;
  rawSha256: string;
  raw: Buffer;
  bytes: ArrayBuffer;
  parsed: Awaited<ReturnType<typeof PostalMime.parse>>;
  labels: string[];
  sourceThread?: string;
  sourceAccount: string;
  lark?: LarkMessageMetadata & { date: string };
};

async function* readSourceMessages(base: string, source: Source, mailbox: number): AsyncGenerator<ArchiveMessage> {
  const keys = new Map<string, string>();
  const unmatchedEmlLabels = new Set(Object.keys(source.emlLabelsBySha256 ?? {}));
  const unmatchedLarkMessages = new Set(Object.keys(source.larkMessagesBySha256 ?? {}));
  const sourceAddress = source.source.trim().toLowerCase();
  for await (const raw of readArchiveMessages(base, source, source.larkMessagesBySha256 ? 'lark' : 'workspace')) {
    const rawSha256 = digest(raw);
    const bytes = Uint8Array.from(raw).buffer;
    const parsed = await PostalMime.parse(bytes, { maxHeadersSize: 128 * 1024, maxNestingDepth: 20 });
    const header = (name: string) => parsed.headers.find((item) => item.key === name)?.value;
    let lark: ArchiveMessage['lark'];
    if (source.larkMessagesBySha256) {
      const metadata = source.larkMessagesBySha256[rawSha256];
      if (!metadata) throw new Error(`Export Larku schránky ${mailbox} nemá ověřená metadata každé zprávy.`);
      const timestamp = Date.parse(metadata.date ?? parsed.date ?? '');
      if (!Number.isFinite(timestamp)) throw new Error(`Zpráva Larku ve schránce ${mailbox} nemá ověřené datum.`);
      lark = { ...metadata, date: new Date(timestamp).toISOString() };
      unmatchedLarkMessages.delete(rawSha256);
    }
    const metadataId = lark ? `lark\n${lark.sourceId ?? rawSha256}` : header('x-gm-msgid') || header('x-gmail-message-id');
    const exportedLabels = header('x-gmail-labels');
    const verifiedEmlLabels = source.emlLabelsBySha256?.[rawSha256];
    if (verifiedEmlLabels) {
      if (exportedLabels !== undefined) throw new Error(`EML schránky ${mailbox} už obsahuje zdrojové štítky.`);
      unmatchedEmlLabels.delete(rawSha256);
    }
    const sourceKey = digest(`${sourceAddress}\n${metadataId || rawSha256}`);
    const previous = keys.get(sourceKey);
    if (previous !== undefined) {
      if (previous !== rawSha256) throw new Error(`Dvě různé verze zprávy v exportu schránky ${mailbox}.`);
      continue;
    }
    keys.set(sourceKey, rawSha256);
    yield {
      raw,
      bytes,
      parsed,
      sourceKey,
      sourceAccount: digest(lark ? `lark\n${sourceAddress}` : sourceAddress),
      rawSha256,
      labels: lark ? [] : verifiedEmlLabels ?? gmailLabels(decodeWords(exportedLabels ?? '')),
      sourceThread: lark ? lark.sourceThread : header('x-gm-thrid') || header('x-gmail-thread-id'),
      lark,
    };
  }
  if (unmatchedLarkMessages.size) throw new Error(`Metadata Larku schránky ${mailbox} nemají odpovídající originály.`);
  if (unmatchedEmlLabels.size) throw new Error(`Zdrojové štítky schránky ${mailbox} nemají odpovídající EML.`);
}

async function readReceipts(destination: Destination, recipient: string, mailboxId: string, keys: Map<string, string>) {
  const verified = new Set<string>();
  let conflicts = 0;
  const all = [...keys.keys()];
  for (let offset = 0; offset < all.length; offset += 400) {
    const sourceKeys = all.slice(offset, offset + 400);
    const receipts = await destination.send<Receipt[]>('receipts', { recipient, sourceKeys });
    const matches = new Map(receipts.map((receipt) => [receipt.sourceKey, receipt]));
    for (const key of sourceKeys) {
      const receipt = matches.get(key);
      if (!receipt) continue;
      if (receipt.mailboxId === mailboxId && receipt.rawSha256 === keys.get(key) && !receipt.purged) verified.add(key);
      else conflicts++;
    }
  }
  return { verified, conflicts };
}

// Imported Sent and Draft labels also affect recipient history. Keep annotations display-only.
function validLabel(value: unknown): value is string {
  return typeof value === 'string' && value.length > 0 && value === value.trim() && value.length <= 120 && !/[\p{Cc}\p{Zl}\p{Zp}]/u.test(value);
}

function isArchiveLabel(value: unknown) {
  if (!validLabel(value)) return false;
  const state = gmailState([value]);
  return state.folder === 'archive' && state.read && !state.starred;
}

const larkFolders = new Set(['inbox', 'sent', 'archive', 'trash', 'drafts']);

function validLarkMetadata(value: LarkMessageMetadata) {
  function validId(id: string | undefined) {
    return id === undefined || (typeof id === 'string' && id.trim() === id && id.length > 0 && id.length <= 512
      && !/[\p{Cc}\p{Zl}\p{Zp}]/u.test(id));
  }
  return value && typeof value === 'object' && larkFolders.has(value.folder) && value.spam === false
    && typeof value.sentCopy === 'boolean' && (value.folder !== 'sent' || value.sentCopy)
    && (value.folder !== 'drafts' || !value.sentCopy)
    && (value.read === undefined || typeof value.read === 'boolean')
    && (value.starred === undefined || typeof value.starred === 'boolean')
    && (value.date === undefined || (typeof value.date === 'string' && Number.isFinite(Date.parse(value.date))))
    && validId(value.sourceId) && validId(value.sourceThread)
    && (value.labels === undefined || (Array.isArray(value.labels) && value.labels.length <= 100
      && value.labels.every((label) => validLabel(label) && label.startsWith('Lark/'))));
}

async function writeMessage(destination: Destination, recipient: string, mailboxId: string, message: ArchiveMessage, archiveLabels: string[] = []) {
  const { raw, bytes, parsed, labels, sourceKey, rawSha256, sourceThread, sourceAccount } = message;
  const lark = message.lark;
  const state = lark ? { folder: lark.folder, read: lark.read ?? true, starred: lark.starred ?? false } : gmailState(labels);
  const { attachments, digest: _digest, autoReplyAllowed: _auto, ...mail } = await parseInbound(bytes, parsed.from?.address || '', recipient);
  const transportDigest = digest(`workspace:${sourceKey}`);
  // Retry a Lark receipt against the same immutable objects if the process
  // stopped after uploading but before recording. Include the verified raw
  // hash so different originals cannot share a partial upload.
  const prefix = `mail/${mailboxId}/incoming/${transportDigest}/${lark ? archiveObjectId(rawSha256) : randomUUID()}`;
  const rawKey = `${prefix}/original.eml`;
  await destination.file(recipient, rawKey, raw, rawSha256);
  const files = [];
  for (const [index, attachment] of attachments.entries()) {
    const { content, digest: sha256, ...fields } = attachment;
    const id = lark ? archiveObjectId(`${prefix}/${index}/${sha256}`) : randomUUID();
    const key = `${prefix}/attachments/${id}`;
    await destination.file(recipient, key, Buffer.from(content), sha256);
    files.push({ ...fields, id, key, sha256 });
  }
  return destination.send<{ id?: string; duplicate?: boolean; quotaExceeded?: boolean }>('record', { ...mail, ...state, mailboxId,
    bcc: parsed.bcc?.flatMap((address) => address.address ? [address.address] : []) ?? [],
    recipient, rawKey, rawSize: raw.length, rawSha256, digest: transportDigest, sourceKey,
    sourceThread, sourceAccount, gmailLabels: [...new Set([...labels, ...archiveLabels])], attachments: files,
    ...(lark && { date: lark.date, archiveProvider: 'lark', archiveSpam: false, archiveSentCopy: lark.sentCopy, archiveLabels: lark.labels ?? [] }),
  });
}

async function run() {
  const [filename, mode] = process.argv.slice(2);
  if (!filename || !['--inventory', '--apply', '--check'].includes(mode)) throw new Error('Použití: import:workspace manifest.json --inventory|--apply|--check');
  const manifest = JSON.parse(await readFile(filename, 'utf8')) as Manifest;
  const workspaceDomain = manifest.workspaceDomain.trim().toLowerCase();
  if (!/^[a-z0-9.-]+$/.test(workspaceDomain) || !manifest.mailboxes.length) throw new Error('Neplatný rozsah exportu.');
  const origin = process.env.WEBMAIL_IMPORT_URL;
  const token = process.env.WEBMAIL_IMPORT_TOKEN;
  if (mode !== '--inventory' && (!origin || !token || !origin.startsWith('https://'))) throw new Error('Nastavte HTTPS cíl a chráněný importní token.');
  const destination = origin && token && mode !== '--inventory' ? new Destination(new URL(origin), token) : null;
  const base = dirname(resolve(filename));
  const additional = new Set((manifest.relatedSources ?? []).map((source) => source.trim().toLowerCase()));
  const sourceNames = new Set<string>();
  const recipients = new Set<string>();
  for (const source of manifest.mailboxes) {
    const sourceAddress = source.source.trim().toLowerCase();
    const recipient = source.recipient.trim().toLowerCase();
    if (source.archiveLabels !== undefined && (!Array.isArray(source.archiveLabels) ||
        source.archiveLabels.length > 20 || !source.archiveLabels.every(isArchiveLabel))) {
      throw new Error('Neplatné doplňkové štítky archivu.');
    }
    const files = [source.mbox ?? [], source.eml ?? []];
    if (files.some((paths) => !Array.isArray(paths) || paths.some((path) => typeof path !== 'string' || !path.trim()))
      || files.every((paths) => paths.length === 0)) throw new Error('Schránka vyžaduje seznam souborů MBOX nebo EML.');
    const emlLabels = source.emlLabelsBySha256;
    const lark = source.larkMessagesBySha256;
    if (lark !== undefined && (!lark || typeof lark !== 'object' || Array.isArray(lark)
      || emlLabels !== undefined || source.archiveLabels !== undefined
      || Object.entries(lark).some(([hash, metadata]) => !/^[0-9a-f]{64}$/.test(hash) || !validLarkMetadata(metadata)))) {
      throw new Error('Neplatná nebo smíšená metadata exportu Lark.');
    }
    if (emlLabels !== undefined && (!emlLabels || typeof emlLabels !== 'object' || Array.isArray(emlLabels) || files[0].length > 0 ||
      Object.entries(emlLabels).some(([hash, labels]) => !/^[0-9a-f]{64}$/.test(hash) || !Array.isArray(labels) ||
        labels.length > 100 || !labels.every(validLabel)))) throw new Error('Neplatné zdrojové štítky EML.');
    if (sourceAddress.split('@').length !== 2 || (sourceAddress.split('@')[1] !== workspaceDomain && !additional.has(sourceAddress)) ||
      !recipient.includes('@') || sourceNames.has(sourceAddress) || recipients.has(recipient)) throw new Error('Neplatné nebo duplicitní mapování schránek.');
    sourceNames.add(sourceAddress);
    recipients.add(recipient);
  }

  const inventories = [];
  for (const [index, source] of manifest.mailboxes.entries()) {
    const mailbox = index + 1;
    const recipient = source.recipient.trim().toLowerCase();
    const keys = new Map<string, string>();
    const folders: Record<string, number> = {};
    let rawBytes = 0;
    let attachmentBytes = 0;
    for await (const item of readSourceMessages(base, source, mailbox)) {
      keys.set(item.sourceKey, item.rawSha256);
      const folder = item.lark?.folder ?? gmailState(item.labels).folder;
      folders[folder] = (folders[folder] || 0) + 1;
      rawBytes += item.raw.length;
      attachmentBytes += item.parsed.attachments.reduce((sum, attachment) => sum + (attachment.content as ArrayBuffer).byteLength, 0);
    }
    const expected = source.expectedCount;
    const summary = { mailbox, messages: keys.size, expected, folders, rawBytes, attachmentBytes, imported: 0, verified: 0 };
    if (mode === '--apply' && expected !== undefined && expected !== keys.size) {
      throw new Error(`Neshoda počtu zpráv ve schránce ${mailbox}: očekáváno ${expected}, v exportu ${keys.size}.`);
    }
    inventories.push({ source, recipient, keys, summary });
  }

  let errors = 0;
  const targets = new Map<number, { mailboxId: string; verified: Set<string> }>();
  if (destination) {
    for (const { recipient, keys, summary } of inventories) {
      const target = await destination.send<{ mailboxId: string } | null>('target', { recipient });
      if (!target || !UUID.test(target.mailboxId)) throw new Error(`Cíl schránky ${summary.mailbox} nebyl nalezen.`);
      const { verified, conflicts } = await readReceipts(destination, recipient, target.mailboxId, keys);
      if (mode === '--apply' && conflicts) {
        throw new Error(`Neshoda s dřívějším importem schránky ${summary.mailbox}.`);
      }
      targets.set(summary.mailbox, { mailboxId: target.mailboxId, verified });
    }
  }

  for (const { source, recipient, keys, summary } of inventories) {
    const target = targets.get(summary.mailbox);
    if (mode === '--apply' && destination && target) {
      const alreadyImported = target.verified;
      let seen = 0;
      for await (const item of readSourceMessages(base, source, summary.mailbox)) {
        if (keys.get(item.sourceKey) !== item.rawSha256) throw new Error(`Export schránky ${summary.mailbox} se od kontroly změnil.`);
        seen++;
        if (alreadyImported.has(item.sourceKey)) continue;
        const result = await writeMessage(destination, recipient, target.mailboxId, item, source.archiveLabels);
        if (!result.id || result.quotaExceeded) {
          throw new Error(`Zprávu ve schránce ${summary.mailbox} nelze uložit. Prověřte kvótu a audit importu.`);
        }
        if (!result.duplicate) summary.imported++;
      }
      if (seen !== keys.size) throw new Error(`Export schránky ${summary.mailbox} se od kontroly změnil.`);
      summary.verified = (await readReceipts(destination, recipient, target.mailboxId, keys)).verified.size;
    } else if (target) summary.verified = target.verified.size;

    if (destination && summary.verified !== keys.size) errors++;
    if (summary.expected !== undefined && summary.expected !== keys.size) errors++;
    console.log(JSON.stringify(summary));
  }
  if (errors) throw new Error(`Při porovnání exportu a importu zůstalo ${errors} neshod.`);
}

run().catch((error: unknown) => {
  console.error(error instanceof Error ? error.message.replace(/https?:\/\/[^\s]+/g, '[URL]') : 'Import skončil chybou.');
  process.exitCode = 1;
});
