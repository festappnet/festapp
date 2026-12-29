import { NewsletterError } from './newsletterApi';

export type NewsletterContactInput = {
  email: string;
  source: string;
  consentedAt: string;
  firstName: string | null;
  lastName: string | null;
};

const columns = {
  email: ['email', 'e_mail', 'e_mailová_adresa', 'email_address'],
  firstName: ['first_name', 'firstname', 'given_name', 'name', 'jméno', 'meno'],
  lastName: ['last_name', 'lastname', 'surname', 'family_name', 'příjmení', 'priezvisko'],
  source: ['consent_source', 'source', 'zdroj_souhlasu', 'zdroj_súhlasu'],
  consentedAt: ['consented_at', 'consentedat', 'consent_date', 'datum_souhlasu', 'dátum_súhlasu'],
};
const formulaPrefix = /^[=+@\-\s\x00-\x1f\x7f-\x9f\uFEFF＝＋－＠]/u;

function invalid(): never { throw new NewsletterError('newsletter_invalid_contacts'); }

function readSheet(input: string, separator: string) {
  const rows: string[][] = [];
  let row: string[] = [];
  let value = '';
  let quoted = false;
  let closed = false;
  for (let index = 0; index <= input.length; index++) {
    const char = input[index];
    if (quoted) {
      if (char === undefined) invalid();
      if (char === '"' && input[index + 1] === '"') { value += '"'; index++; }
      else if (char === '"') { quoted = false; closed = true; }
      else value += char;
    } else if (char === separator || char === '\n' || char === '\r' || char === undefined) {
      row.push(value.trim());
      value = '';
      closed = false;
      if (char !== separator) {
        if (row.some(Boolean)) rows.push(row);
        row = [];
        if (char === '\r' && input[index + 1] === '\n') index++;
      }
    } else if (char === '"' && !value && !closed) {
      quoted = true;
    } else {
      if (closed || char === '"') invalid();
      value += char;
    }
  }
  return rows;
}

export function importNewsletterContacts(raw: string, source: string, localDate: string): NewsletterContactInput[] {
  const input = raw.replace(/^\uFEFF/, '').trim();
  if (!input || input.length > 120000) invalid();
  const header = input.split(/[\r\n]/, 1)[0].toLowerCase();
  const separator = ['\t', ';', ','].find((candidate) =>
    header.includes(candidate) && header.split(candidate).some((cell) => columns.email.includes(cell.trim().replace(/^"|"$/g, '').replaceAll(/[ -]/g, '_'))));
  const plain = input.split(/[\s,;]+/).filter(Boolean);
  if (!separator && columns.email.includes(header.replace(/^"|"$/g, '').replaceAll(/[ -]/g, '_'))) plain.shift();
  const rows = separator ? readSheet(input, separator) : [...new Set(plain)].map((email) => [email]);
  const headers = separator ? rows.shift()!.map((cell) => cell.toLowerCase().replaceAll(/[ -]/g, '_')) : ['email'];
  if (!rows.length || rows.length > 100) invalid();
  const positions = Object.entries(columns).map(([field, aliases]) => [field, headers.findIndex((column) => aliases.includes(column))] as const);
  return rows.map((row) => {
    const fields = Object.fromEntries(positions.map(([key, index]) => {
      const field = row[index] ?? '';
      return [key, field.startsWith("'") && formulaPrefix.test(field.slice(1)) ? field.slice(1) : field];
    }));
    const address = fields.email;
    const evidence = fields.source || source.trim();
    const recorded = fields.consentedAt;
    const consent = new Date(recorded || localDate);
    const datePart = (recorded || localDate).slice(0, 10);
    const validDay = new Date(datePart + 'T00:00:00Z').toJSON()?.startsWith(datePart);
    if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(address) || address.length > 254 || !evidence || [...evidence].length > 200 ||
      consent.valueOf() > Date.now() || Number.isNaN(consent.valueOf()) || !validDay ||
      (recorded && !/^\d{4}-\d{2}-\d{2}(?:T\d{2}:\d{2}(?::\d{2}(?:\.\d+)?)?(?:Z|[+-]\d{2}:\d{2}))?$/.test(recorded))) invalid();
    return { email: address, source: evidence, consentedAt: consent.toISOString(), firstName: fields.firstName || null, lastName: fields.lastName || null };
  });
}

export function newsletterContactCsv(contacts: NewsletterContactInput[]) {
  const cell = (text: string) => '"' + (formulaPrefix.test(text) ? "'" : '') + text.replaceAll('"', '""') + '"';
  return ['email,first_name,last_name,consented_at,consent_source', ...contacts.map((row) =>
    [row.email, row.firstName, row.lastName, row.consentedAt, row.source].map((value) => cell(value ?? '')).join(','))].join('\r\n');
}
