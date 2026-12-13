import { createReadStream } from 'node:fs';

const MAX_RECORD = 100 * 1024 * 1024;
const envelope = /^From \S+ (?:Mon|Tue|Wed|Thu|Fri|Sat|Sun)[ \t]+(?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)[ \t]+\d{1,2} \d\d:\d\d:\d\d[ \t]+(?:\S+[ \t]+)*\d{4}(?:[ \t][^\r\n]*)?\r?\n?$/;

export async function* readMbox(file: string): AsyncGenerator<Buffer> {
  let remainder = Buffer.alloc(0);
  let parts: Buffer[] = [];
  let length = 0;
  let started = false;
  function readLine(line: Buffer) {
    const prefix = line.subarray(0, 300).toString('latin1');
    if (prefix.startsWith('From ') && envelope.test(prefix)) {
      const message = started && length ? Buffer.concat(parts, length) : null;
      if (started && !message) throw new Error('Empty MBOX record');
      started = true;
      parts = [];
      length = 0;
      return message;
    }
    if (!started && /^\s*$/.test(prefix)) return null;
    if (!started) throw new Error('Missing MBOX envelope');
    const unescaped = /^>+From /.test(prefix) ? line.subarray(1) : line;
    length += unescaped.length;
    if (length > MAX_RECORD) throw new Error('Message exceeds the import limit');
    parts.push(unescaped);
    return null;
  }
  for await (const chunk of createReadStream(file)) {
    const data = Buffer.concat([remainder, chunk as Buffer]);
    let position = 0;
    let next: number;
    while ((next = data.indexOf(10, position)) !== -1) {
      const record = readLine(data.subarray(position, next + 1));
      if (record) yield record;
      position = next + 1;
    }
    remainder = data.subarray(position);
    if (remainder.length + length > MAX_RECORD) throw new Error('Message exceeds the import limit');
  }
  if (remainder.length) {
    const record = readLine(remainder);
    if (record) yield record;
  }
  if (started && length) yield Buffer.concat(parts, length);
}

export function gmailLabels(rawLabels: string) {
  const values: string[] = [];
  let label = '';
  let quoted = false;
  for (let i = 0; i < rawLabels.length; i++) {
    const char = rawLabels[i];
    if (char === '"' && quoted && rawLabels[i + 1] === '"') { label += '"'; i++; }
    else if (char === '"') quoted = !quoted;
    else if (char === ',' && !quoted) { if (label.trim()) values.push(label.trim()); label = ''; }
    else label += char;
  }
  if (label.trim()) values.push(label.trim());
  return [...new Set(values)];
}

export function gmailState(labels: string[]) {
  const normalized = new Set(labels.map((label) => label.toLowerCase()));
  const contains = (...names: string[]) => names.some((name) => normalized.has(name));
  const folder = contains('trash', 'koš') ? 'trash' : contains('spam') ? 'spam' :
    contains('draft', 'drafts', 'koncept', 'koncepty') ? 'drafts' : contains('sent', 'odeslané', 'odeslané zprávy') ? 'sent' :
      contains('inbox', 'doručená pošta', 'doručené') ? 'inbox' : 'archive';
  return { folder, read: !contains('unread', 'nepřečtené'), starred: contains('starred', 's hvězdičkou') };
}
