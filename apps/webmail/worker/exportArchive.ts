import { Zip, ZipPassThrough } from 'fflate';

const encode = (value: string) => new TextEncoder().encode(value);
const from = encode('From ');
const escape = encode('>');
const newline = encode('\n');

export type ExportRecord = {
  id: string;
  revision: number;
  folder: string;
  date: string;
  labels: string[];
};
export type ExportSource =
  | { kind: 'original' | 'reconstructed'; bytes: AsyncIterable<Uint8Array>; missingAttachments?: number }
  | { kind: 'unavailable'; reason: 'message_unavailable' | 'original_unavailable' | 'reconstruction_unavailable' };

// Preserve all source octets. On extraction, unescape one '>' from ^>+From
// and keep exactly sourceBytes octets, dropping archive-only line endings.
export async function* mboxRecord(bytes: AsyncIterable<Uint8Array>, date: string) {
  const utc = new Date(date).toUTCString();
  const match = /^(\w{3}), (\d{2}) (\w{3}) (\d{4}) (\d\d:\d\d:\d\d) GMT$/.exec(utc);
  if (!match) throw new Error('invalid_export_date');
  const [, weekday, day, month, year, time] = match;
  yield encode(`From MAILER-DAEMON ${weekday} ${month} ${day.replace(/^0/, ' ')} ${time} ${year}\n`);
  let prefix = true;
  let matched = 0;
  let last = 0;
  for await (const chunk of bytes) {
    if (!chunk.length) continue;
    last = chunk[chunk.length - 1];
    let cursor = 0;
    let emit = 0;
    while (cursor < chunk.length) {
      if (prefix) {
        if (!matched) while (chunk[cursor] === 62) cursor++;
        if (cursor === chunk.length) break;
        const start = cursor;
        const previous = matched;
        while (cursor < chunk.length && chunk[cursor] === from[matched]) {
          cursor++;
          matched++;
        }
        if (matched === from.length) {
          if (start > emit) yield chunk.subarray(emit, start);
          yield escape;
          if (previous) yield from.subarray(0, previous);
          emit = start;
        } else if (cursor === chunk.length) {
          // A possible 'From ' continues in the next chunk.
          if (start > emit) yield chunk.subarray(emit, start);
          emit = cursor;
          break;
        } else if (previous) {
          yield from.subarray(0, previous);
        }
        matched = 0;
        prefix = false;
      }
      const end = chunk.indexOf(10, cursor);
      if (end < 0) break;
      cursor = end + 1;
      prefix = true;
    }
    if (emit < chunk.length) yield chunk.subarray(emit);
  }
  if (matched) yield from.subarray(0, matched);
  if (last !== 10) yield newline;
  yield newline;
}

export type ExportFolder = { folder: string; file: string };
export function archiveFolders(folders: string[]): ExportFolder[] {
  return folders.map((folder, index) => {
    const slug = folder.normalize('NFKD').replace(/\p{M}/gu, '').replace(/[^a-z0-9_-]+/gi, '-').slice(0, 60);
    return { folder, file: `folders/${index + 1}-${slug || 'folder'}.mbox` };
  });
}

// ZipPassThrough streams uncompressed entries. Await the sink after each
// push so an R2 multipart upload applies backpressure to the source reads.
export async function writeExportArchive<T extends ExportRecord>(
  folders: ExportFolder[],
  scope: unknown,
  records: (folder: string) => AsyncIterable<T>,
  source: (record: T) => Promise<ExportSource>,
  write: (chunk: Uint8Array) => Promise<void>,
) {
  const pending: Uint8Array[] = [];
  const zip = new Zip((error, chunk) => {
    if (error) throw error;
    if (chunk.length) pending.push(chunk);
  });
  const flush = async () => {
    for (const chunk of pending) await write(chunk);
    pending.length = 0;
  };
  const manifest: unknown[] = [];
  const counts = { selected: 0, original: 0, reconstructed: 0, skipped: 0, missingAttachments: 0 };
  for (const { folder, file } of folders) {
    const entry = new ZipPassThrough(file);
    zip.add(entry);
    let position = 0;
    for await (const record of records(folder)) {
      counts.selected++;
      const message = await source(record);
      if (message.kind === 'unavailable') {
        counts.skipped++;
        manifest.push({ ...record, source: message.kind, reason: message.reason });
        continue;
      }
      const { bytes, kind, missingAttachments = 0 } = message;
      let sourceBytes = 0;
      const measured = async function* () {
        for await (const chunk of bytes) {
          sourceBytes += chunk.length;
          yield chunk;
        }
      };
      for await (const chunk of mboxRecord(measured(), record.date)) {
        entry.push(chunk);
        await flush();
      }
      counts[kind]++;
      counts.missingAttachments += missingAttachments;
      manifest.push({ ...record, file, position: ++position, source: kind, sourceBytes, missingAttachments });
    }
    entry.push(new Uint8Array(), true);
    await flush();
  }
  const index = new ZipPassThrough('manifest.json');
  zip.add(index);
  const metadata = { version: 1, mbox: 'mboxrd', scope, folders, counts };
  index.push(encode(JSON.stringify(metadata).slice(0, -1) + ',"messages":[\n'));
  await flush();
  for (const [position, message] of manifest.entries()) {
    index.push(encode((position ? ',\n' : '') + JSON.stringify(message)));
    await flush();
  }
  index.push(encode('\n]}\n'), true);
  zip.end();
  await flush();
  return counts;
}
