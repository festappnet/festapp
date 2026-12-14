import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import { applyLocale, initialMailLocale } from './LanguagePicker';
import { m } from './paraglide/messages.js';
import { baseLocale, locales } from './paraglide/runtime.js';
import { MailError } from './notice';

test('both ICU catalogs supply every message and the same placeholders', () => {
  const catalog = (locale: string): Record<string, string> =>
    JSON.parse(readFileSync(`messages/${locale}.json`, 'utf8'));
  const cs = catalog('cs');
  const en = catalog('en');
  assert.deepEqual(Object.keys(cs).sort(), Object.keys(en).sort());
  const placeholders = (value: string) => value.match(/{\w+}/g)?.sort() ?? [];
  for (const key of Object.keys(cs)) {
    assert.ok(cs[key].trim() && en[key].trim(), key);
    assert.deepEqual(placeholders(cs[key]), placeholders(en[key]), key);
  }
});

test('embedded mail uses the app language while the browser keeps its own preference', () => {
  const browserLocale = () => 'en';
  assert.equal(initialMailLocale('?language=cs', true, browserLocale), 'cs');
  assert.equal(initialMailLocale('?language=en', true, browserLocale), 'en');
  assert.equal(initialMailLocale('?language=invalid', true, browserLocale), 'cs');
  assert.equal(initialMailLocale('?language=cs', false, browserLocale), 'en');
});

test('the active language controls messages, interpolation and existing errors', () => {
  assert.deepEqual(locales, ['cs', 'en']);
  assert.equal(baseLocale, 'cs');
  assert.equal(applyLocale(null), 'cs');
  const error = new MailError(m.passkeyFailed);
  assert.equal(m.folderInbox(), 'Doručené');
  assert.equal(m.selectMessage({ subject: 'Test' }), 'Vybrat zprávu Test');
  assert.equal(applyLocale('en'), 'en');
  assert.equal(m.folderInbox(), 'Inbox');
  assert.equal(m.selectMessage({ subject: 'Test' }), 'Select message Test');
  assert.equal(m.replyAttribution({ sender: 'Pat' }), 'Pat wrote:');
  assert.equal(error.translate(), 'Could not sign in with a passkey.');
  assert.equal(applyLocale('unsupported'), 'cs');
  assert.equal(error.translate(), 'Přihlášení pomocí přístupového klíče se nezdařilo.');
});
