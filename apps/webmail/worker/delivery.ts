import type { Check, Delivery } from '../src/delivery';

function unquotedResults(field: string): string | null {
  let visible = '';
  let commentDepth = 0;
  let quoted = false;
  let escaped = false;
  for (const character of field) {
    if (escaped) {
      escaped = false;
    } else if (commentDepth > 0) {
      if (character === '\\') escaped = true;
      if (character === '(') commentDepth++;
      if (character === ')') commentDepth--;
    } else if (quoted) {
      if (character === '\\') escaped = true;
      if (character === '"') quoted = false;
    } else if (character === '(') {
      visible += ' ';
      commentDepth = 1;
    } else if (character === '"') {
      // Keep the value opaque without introducing a property or result delimiter.
      visible += '""';
      quoted = true;
    } else if (character === ')' || character === '\\') {
      return null;
    } else {
      visible += character;
    }
  }
  return quoted || commentDepth > 0 ? null : visible;
}

export function dmarcAlignedSender(raw: ArrayBuffer, recipient: string, from: string) {
  const email = from.trim().toLowerCase();
  const at = email.lastIndexOf('@');
  if (at < 1 || email.length > 254) return null;
  const { dmarc } = authentication(raw.slice(0, 64 * 1024), recipient);
  return dmarc?.status === 'pass' && dmarc.domain === email.slice(at + 1) ? email : null;
}

// Only called for an original with a server-side SMTP receipt. Keep physical
// field order: Cloudflare prepends its result. Later fields can be sender input.
// https://developers.cloudflare.com/workers/runtime-apis/handlers/email/#authentication-results
export function authentication(prefix: ArrayBuffer, recipient: string): Delivery {
  const bytes = new TextDecoder().decode(prefix);
  const end = bytes.search(/\r?\n\r?\n/);
  if (end < 0) return {};
  const lines = bytes.slice(0, end).replace(/\r?\n[ \t]+/g, ' ').split(/\r?\n/);
  const received = lines[0].toLowerCase();
  if (!received.startsWith('received:') || !/\sby cloudflare-email\.net\s/.test(received)
    || !received.includes(` for <${recipient}>`)) return {};
  const first = lines.find(line => /^authentication-results\s*:/i.test(line));
  if (!first || !/^authentication-results:\s*mx\.cloudflare\.net\s*;/i.test(first)) return {};
  const details: Delivery = {};
  const value = unquotedResults(first.toLowerCase());
  if (value === null) return {};
  for (const part of value.split(';').slice(1)) {
    const match = /^\s*(spf|dkim|dmarc)=(pass|fail|softfail|neutral|none|temperror|permerror|policy)(?:\s|$)/.exec(part);
    if (!match) continue;
    const method = match[1] as 'spf' | 'dkim' | 'dmarc';
    const identity = method === 'spf' ? /\ssmtp\.mailfrom=(\S+)/ : method === 'dmarc' ? /\sheader\.from=(\S+)/
      : /\sheader\.d=(\S+)/;
    const address = identity.exec(part)?.[1];
    if (method === 'spf' && !address) continue; // HELO is not MAIL FROM.
    const domain = address?.split('@').pop();
    const status = match[2] as Check['status'];
    const check: Check = { status };
    if (status === 'pass' && domain && domain.length <= 253 &&
      /^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9-]{2,63}$/.test(domain)) check.domain = domain;
    if (!details[method] || (method === 'dkim' && status === 'pass')) details[method] = check;
  }
  return details;
}
