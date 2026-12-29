import assert from 'node:assert/strict';
import test from 'node:test';
import { importNewsletterContacts, newsletterContactCsv } from './newsletterContactsCsv';
import { newsletterExclusionMask } from './newsletterApi';

test('contact CSV preserves organizer consent evidence and escapes spreadsheet formulas', () => {
  const rows = importNewsletterContacts(
    '\ufeffE-mail;Jméno;Příjmení;datum souhlasu;zdroj_souhlasu\r\n"jana@example.test";"Jana";"Nová";2024-10-12;"=2+2; \"\"Přihláška\"\""',
    '', '',
  );
  assert.equal(rows[0].source, '=2+2; "Přihláška"');
  assert.equal(rows[0].consentedAt, '2024-10-12T00:00:00.000Z');
  assert.match(newsletterContactCsv(rows), /"'=2\+2/);
  assert.deepEqual(importNewsletterContacts(newsletterContactCsv(rows), '', ''), rows);
});

test('missing or invalid consent evidence rejects the import before writing', () => {
  assert.throws(() => importNewsletterContacts('jana@example.test', '', '2024-01-10T12:00'));
  assert.throws(() => importNewsletterContacts('email,consented_at,source\njana@example.test,2024-02-31,Form', '', ''));
});

test('recipient review binds exclusions to server positions across byte boundaries', () => {
  assert.equal(newsletterExclusionMask(17, new Set([0, 7, 8, 16])), '810101');
  assert.equal(newsletterExclusionMask(17, new Set()), undefined);
});
