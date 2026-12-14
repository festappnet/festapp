import assert from 'node:assert/strict';
import { test } from 'node:test';
import { mailboxNotice } from './mailboxNotice';
import { overwriteGetLocale } from './paraglide/runtime.js';

const mailOrigin = 'https://mail.example.org';
const guide = {
  login: mailOrigin + '/mailbox-guide/av-cs-login.png',
  mailbox: mailOrigin + '/mailbox-guide/av-cs-mailbox.png',
};
const tenant = { id: 8, name: 'Velehrad', mailOrigin, mailboxNoticeGuide: guide,
  mailboxNoticeWrapper: '<main>{{content}}</main>', appOrigin: 'https://app.example.org',
  iosStoreUrl: 'https://apps.apple.com/example', androidStoreUrl: 'https://play.google.com/example' };
const row = { address: 'registrace@example.org', name: 'Registrace <A> $$' };

test('Czech notice inserts escaped instructions once in the default wrapper with plain and illustrated steps', () => {
  overwriteGetLocale(() => 'cs');
  const { html, text } = mailboxNotice(tenant, [row, row]);
  assert.match(html, /^<main><h1>.*<\/main>$/);
  assert.ok(html.includes('Registrace &lt;A&gt; $$'));
  assert.equal(html.split(row.address).length, 2);
  assert.equal(html.split('<img ').length, 3);
  assert.match(text, /1\. .*Google/);
  assert.match(text, /2\. .*vlevo nahoře/);
  for (const url of [guide.login, guide.mailbox, mailOrigin, tenant.appOrigin, tenant.iosStoreUrl, tenant.androidStoreUrl]) {
    assert.ok(html.includes('"' + url + '"') && text.includes(url));
  }
});

test('untrusted image links and duplicate wrapper slots are omitted, English keeps localized text', () => {
  overwriteGetLocale(() => 'cs');
  for (const login of [guide.login + '?recipient=1', guide.login.replace(mailOrigin, 'https://other.example.org')]) {
    const { html, text } = mailboxNotice({ ...tenant, mailboxNoticeGuide: { ...guide, login },
      mailboxNoticeWrapper: '{{content}}{{content}}', appOrigin: 'javascript:alert(1)' }, [row]);
    assert.doesNotMatch(html + text, /<img|\.png|\{\{content\}\}|javascript:/);
  }
  overwriteGetLocale(() => 'en');
  const notice = mailboxNotice(tenant, [row], true);
  assert.match(notice.subject, /^\[Test\]/);
  assert.match(notice.text, /Open webmail/);
  assert.doesNotMatch(notice.html, /<img/);
});
