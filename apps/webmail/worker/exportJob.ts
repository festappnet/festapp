import { prepareWebmailMime, webmailMimeBytes, type WebmailContext } from '../../../supabase/functions/_shared/webmailMime.ts';
import { UUID } from './mail';
import { originalWithoutBcc } from './original';
import { archiveFolders, writeExportArchive, type ExportRecord, type ExportSource } from './exportArchive';

type Rpc = <T>(action: string, args: object) => Promise<T>;
type Scope = { folders: string[]; from: string | null; to: string | null };
type Claim = { id: string; lease: string; mailboxId: string; scope: Scope; total: number };
type Row = ExportRecord & { source: null | { rawKey: string | null; allowRawBcc?: boolean } | { context: WebmailContext; bcc?: string[] } };
type Garbage = { key: string; uploadId?: string };
const PART_SIZE = 8 * 1024 * 1024;
const MAX_ARCHIVE = 2_000_000_000;
const ownObject = /^mail-exports\/v1\/[a-f0-9-]{36}\/[a-f0-9-]{36}\.zip$/;
const exportType = 'application/zip';

export const exportQueue = 'festapp-webmail-export';

export function exportKey(id: string, lease: string) {
  if (!UUID.test(id) || !UUID.test(lease)) throw new Error('invalid_export_object');
  return `mail-exports/v1/${id}/${lease}.zip`;
}

async function* streamBytes(body: ReadableStream<Uint8Array>) {
  const reader = body.getReader();
  try {
    for (;;) {
      const result = await reader.read();
      if (result.done) return;
      yield result.value;
    }
  } finally { await reader.cancel().catch(() => undefined); }
}

class ArchiveLimit extends Error {}

async function exportSource(mail: R2Bucket, mailbox: string, row: Row): Promise<ExportSource> {
  const { source } = row;
  if (!source) return { kind: 'unavailable', reason: 'message_unavailable' };
  if ('rawKey' in source) {
    const prefix = `mail/${mailbox}/incoming/`;
    const key = source.rawKey;
    if (!key?.startsWith(prefix) || !/^[a-f0-9]{64}\/[a-f0-9-]{36}\/original\.eml$/.test(key.slice(prefix.length))) {
      return { kind: 'unavailable', reason: 'original_unavailable' };
    }
    const original = await mail.get(key);
    if (!original || !original.size) return { kind: 'unavailable', reason: 'original_unavailable' };
    const body = source.allowRawBcc ? original.body : await originalWithoutBcc(original.body);
    return body ? { kind: 'original', bytes: streamBytes(body) }
      : { kind: 'unavailable', reason: 'original_unavailable' };
  }
  let missingAttachments = 0;
  try {
    const message = await prepareWebmailMime(source.context, source.context.from, async (id, file, size) => {
      if (id !== mailbox || !UUID.test(file)) { missingAttachments++; return null; }
      const object = await mail.get(`mail/${mailbox}/uploads/${file}`);
      if (!object || object.size !== size) {
        await object?.body.cancel();
        missingAttachments++;
        return null;
      }
      return new Uint8Array(await object.arrayBuffer());
    });
    const data = webmailMimeBytes(message, 40_000_000, source.bcc ?? []);
    const bytes = async function* () {
      yield new TextEncoder().encode(`Date: ${new Date(row.date).toUTCString()}\r\n`);
      yield data;
    };
    return { kind: 'reconstructed', bytes: bytes(), missingAttachments };
  } catch (error) {
    if (!(error instanceof Error) || !/^invalid_webmail_|^webmail_(?:size_limit|attachment_size_mismatch)/.test(error.message)) throw error;
    return { kind: 'unavailable', reason: 'reconstruction_unavailable' };
  }
}

export async function buildExport(id: string, mail: R2Bucket, objects: R2Bucket, rpc: Rpc) {
  const job = await rpc<Claim | null>('claim', { id });
  if (!job) return;
  const { lease, mailboxId, scope, total } = job;
  const key = exportKey(id, lease);
  const credentials = { id, lease };
  let upload: R2MultipartUpload | undefined;
  let stored = false;
  try {
    upload = await objects.createMultipartUpload(key, { httpMetadata: { contentType: exportType } });
    if (!await rpc('multipart', { ...credentials, uploadId: upload.uploadId })) throw new Error('export_lease_lost');
    const parts: R2UploadedPart[] = [];
    const buffer = new Uint8Array(PART_SIZE);
    let used = 0;
    let length = 0;
    const write = async (chunk: Uint8Array) => {
      length += chunk.length;
      if (length > MAX_ARCHIVE) throw new ArchiveLimit();
      for (let offset = 0; offset < chunk.length;) {
        const size = Math.min(buffer.length - used, chunk.length - offset);
        buffer.set(chunk.subarray(offset, offset + size), used);
        offset += size;
        used += size;
        if (used === buffer.length) {
          parts.push(await upload!.uploadPart(parts.length + 1, buffer));
          used = 0;
        }
      }
    };
    const records = async function* (folder: string) {
      let after: string | undefined;
      for (;;) {
        const batch = await rpc<Row[] | null>('page', { ...credentials, folder, after });
        if (!batch) throw new Error('export_lease_lost');
        if (!batch.length) return;
        yield* batch;
        after = batch.at(-1)!.id;
        if (batch.length < 12) return;
      }
    };
    const counts = await writeExportArchive(archiveFolders(scope.folders), scope, records,
      record => exportSource(mail, mailboxId, record), write);
    if (counts.selected !== total) throw new Error('export_selection_changed');
    if (used) parts.push(await upload.uploadPart(parts.length + 1, buffer.subarray(0, used)));
    const object = await upload.complete(parts);
    if (object.size !== length || object.key !== key) throw new Error('export_size_mismatch');
    const result = await rpc<{ stored: boolean } | null>('finish', { ...credentials, counts: { ...counts, originalHeadersChecked: true } });
    stored = result?.stored === true;
    // A lost finish response may already have published the object. SQL owns
    // cleanup in all cases, including interrupted requests and expired leases.
  } catch (error) {
    await rpc('fail', { ...credentials, reason: error instanceof ArchiveLimit ? 'too_large' : 'processing' });
  } finally {
    if (!stored) await upload?.abort().catch(() => undefined);
  }
}

export async function sweepExports(objects: R2Bucket, queue: Queue<string>, rpc: Rpc) {
  const { queued, delete: garbage } = await rpc<{ queued: string[]; delete: Garbage[] }>('sweep', {});
  if (queued.length) await queue.sendBatch(queued.map(body => ({ body })));
  for (const { key, uploadId } of garbage) {
    if (!ownObject.test(key)) throw new Error('invalid_export_cleanup_key');
    if (uploadId) {
      try { await objects.resumeMultipartUpload(key, uploadId).abort(); }
      catch (error) {
        if (!(error instanceof Error) || !/\b10024\b/.test(error.message)) throw error;
      }
    }
    await objects.delete(key);
    await rpc('deleted', { key });
  }
}
