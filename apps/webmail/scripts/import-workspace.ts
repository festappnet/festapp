import { createHash, randomUUID } from 'node:crypto';
import { readFile } from 'node:fs/promises';
import { dirname, resolve } from 'node:path';
import PostalMime, { decodeWords } from 'postal-mime';
import { gmailLabels, gmailState, readArchiveMessages, type ArchiveFiles } from './mbox';
import { parseInbound, UUID } from '../worker/mail';

type Source = ArchiveFiles & { source: string; recipient: string; expectedCount?: number };
type Manifest = { workspaceDomain: string; relatedSources?: string[]; mailboxes: Source[] };
type Receipt = { sourceKey: string; rawSha256: string; id: string; purged?: boolean };
const digest = (data: Buffer | string) => createHash('sha256').update(data).digest('hex');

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
    const files = [source.mbox ?? [], source.eml ?? []];
    if (files.some((paths) => !Array.isArray(paths) || paths.some((path) => typeof path !== 'string' || !path.trim()))
      || files.every((paths) => paths.length === 0)) throw new Error('Schránka vyžaduje seznam souborů MBOX nebo EML.');
    if (sourceAddress.split('@').length !== 2 || (sourceAddress.split('@')[1] !== workspaceDomain && !additional.has(sourceAddress)) ||
      !recipient.includes('@') || sourceNames.has(sourceAddress) || recipients.has(recipient)) throw new Error('Neplatné nebo duplicitní mapování schránek.');
    sourceNames.add(sourceAddress);
    recipients.add(recipient);
  }
  let errors = 0;
  for (const [index, source] of manifest.mailboxes.entries()) {
    const mailbox = index + 1;
    const recipient = source.recipient.trim().toLowerCase();
    const sourceAddress = source.source.trim().toLowerCase();
    const target = await destination?.send<{ mailboxId: string; mailboxQuotaBytes?: number; usedBytes?: number } | null>('target', { recipient });
    if (destination && (!target || !UUID.test(target.mailboxId))) throw new Error(`Cíl schránky ${mailbox} nebyl nalezen.`);
    const keys = new Map<string, string>();
    const counts: Record<string, number> = {};
    let rawBytes = 0;
    let attachmentBytes = 0;
    let imported = 0;
    let verified = 0;
    for await (const raw of readArchiveMessages(base, source)) {
      const rawSha256 = digest(raw);
      const bytes = Uint8Array.from(raw).buffer;
      const parsed = await PostalMime.parse(bytes, { maxHeadersSize: 128 * 1024, maxNestingDepth: 20 });
      const header = (name: string) => parsed.headers.find((item) => item.key === name)?.value;
      const labels = gmailLabels(decodeWords(header('x-gmail-labels') || ''));
      const metadataId = header('x-gm-msgid') || header('x-gmail-message-id');
      const sourceKey = digest(`${sourceAddress}\n${metadataId || rawSha256}`);
      if (keys.has(sourceKey)) {
        if (keys.get(sourceKey) !== rawSha256) throw new Error(`Dvě různé verze zprávy v exportu schránky ${mailbox}.`);
        continue;
      }
      keys.set(sourceKey, rawSha256);
      const state = gmailState(labels);
      counts[state.folder] = (counts[state.folder] || 0) + 1;
      rawBytes += raw.length;
      attachmentBytes += parsed.attachments.reduce((sum, item) => sum + (item.content as ArrayBuffer).byteLength, 0);
      if (mode !== '--apply' || !destination || !target) continue;
      const existing = await destination.send<Receipt[]>('receipts', { recipient, sourceKeys: [sourceKey] });
      if (existing.length) {
        if (existing[0].rawSha256 !== rawSha256 || existing[0].purged) throw new Error(`Neshoda s dřívějším importem schránky ${mailbox}.`);
        continue;
      }
      const { attachments, digest: _digest, autoReplyAllowed: _auto, ...mail } = await parseInbound(bytes, parsed.from?.address || '', recipient);
      const transportDigest = digest(`workspace:${sourceKey}`);
      const prefix = `mail/${target.mailboxId}/incoming/${transportDigest}/${randomUUID()}`;
      const rawKey = `${prefix}/original.eml`;
      await destination.file(recipient, rawKey, raw, rawSha256);
      const files = [];
      for (const attachment of attachments) {
        const { content, digest: sha256, ...fields } = attachment;
        const id = randomUUID();
        const key = `${prefix}/attachments/${id}`;
        await destination.file(recipient, key, Buffer.from(content), sha256);
        files.push({ ...fields, id, key, sha256 });
      }
      const result = await destination.send<{ id?: string; quotaExceeded?: boolean }>('record', { ...mail, ...state, mailboxId: target.mailboxId,
        bcc: parsed.bcc?.flatMap((address) => address.address ? [address.address] : []) ?? [],
        recipient, rawKey, rawSize: raw.length, rawSha256, digest: transportDigest, sourceKey,
        sourceThread: header('x-gm-thrid') || header('x-gmail-thread-id'), gmailLabels: labels, attachments: files });
      if (!result.id || result.quotaExceeded) throw new Error(`Zprávu ve schránce ${mailbox} nelze uložit. Prověřte kvótu a audit importu.`);
      imported++;
    }
    if (destination) {
      const all = [...keys.keys()];
      for (let offset = 0; offset < all.length; offset += 400) {
        const batch = all.slice(offset, offset + 400);
        const receipts = await destination.send<Receipt[]>('receipts', { recipient, sourceKeys: batch });
        const matches = new Map(receipts.map((receipt) => [receipt.sourceKey, receipt]));
        verified += batch.filter((key) => {
          const receipt = matches.get(key);
          return receipt && receipt.rawSha256 === keys.get(key) && !receipt.purged;
        }).length;
      }
      if (verified !== keys.size) errors++;
    }
    if (source.expectedCount !== undefined && source.expectedCount !== keys.size) errors++;
    console.log(JSON.stringify({ mailbox, messages: keys.size, expected: source.expectedCount, folders: counts, rawBytes, attachmentBytes, imported, verified }));
  }
  if (errors) throw new Error(`Při porovnání exportu a importu zůstalo ${errors} neshod.`);
}

run().catch((error: unknown) => {
  console.error(error instanceof Error ? error.message.replace(/https?:\/\/[^\s]+/g, '[URL]') : 'Import skončil chybou.');
  process.exitCode = 1;
});
