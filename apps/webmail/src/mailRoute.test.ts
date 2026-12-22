import assert from 'node:assert/strict';
import test from 'node:test';
import { mailHash, parseMailHash, readMailRoute, writeMailRoute, type MailRoute } from './mailRoute';

const mailboxId = 'c0d0e162-e061-473c-95c3-4f7711532fcd';
const owner = '146bf891-cc32-467b-a6f3-746c9d70e395';
const message = '9171b929-3fe0-440d-a4b3-e556c6f3e650';
const inbox: MailRoute = { organization: 8, mailboxId, folder: 'inbox', view: 'mail', page: 0,
  query: '', scope: 'all', filters: { after: '', before: '', hasAttachments: false, unread: false } };

test('mail links preserve folders, filters, selected message and settings without changing Worker paths', () => {
  assert.equal(mailHash(inbox), `#mail/8/${mailboxId}/inbox`);
  const route = { ...inbox, folder: 'Letní / tým?#', message, page: 3, edition: 'previous' as const,
    filters: { unread: true, hasAttachments: true, after: '2026-03-01', before: '2026-10-25' } };
  assert.deepEqual(parseMailHash(mailHash(route), 8), route);
  assert.equal(parseMailHash(mailHash({ ...inbox, view: 'settings' }))?.view, 'settings');
  assert.equal(parseMailHash(mailHash({ ...inbox, view: 'admin' }))?.view, 'admin');
  const exportLink = mailHash({ ...inbox, view: 'settings', settingsSection: 'export' });
  assert.equal(exportLink, `#mail/8/${mailboxId}/inbox?view=settings&section=export`);
  assert.equal(parseMailHash(exportLink, 8)?.settingsSection, 'export');
  const aliasesLink = mailHash({ ...inbox, view: 'settings', settingsSection: 'aliases' });
  assert.equal(aliasesLink, `#mail/8/${mailboxId}/inbox?view=settings&section=aliases`);
  assert.equal(parseMailHash(aliasesLink, 8)?.settingsSection, 'aliases');
  assert.equal(parseMailHash(mailHash(inbox) + '?section=export')?.settingsSection, undefined);
});

test('reject foreign tenants and malformed paths and discard invalid message, date or offset values', () => {
  const hash = mailHash(inbox);
  assert.equal(parseMailHash(hash, 9), null);
  for (const bad of ['', '#access_token=secret', '#mail/8/invalid/inbox', hash + '%00', hash + '%E0']) {
    assert.equal(parseMailHash(bad), null);
  }
  const route = parseMailHash(hash + '?message=bad&after=2026-02-31&before=invalid&page=Infinity');
  assert.equal(route?.message, undefined);
  assert.equal(route?.page, 0);
  assert.deepEqual(route?.filters, inbox.filters);
});

test('share the owning mailbox, keep private search state bound to the same user and preserve the relay', () => {
  const location = new URL('https://mail.example.org/?festapp=1&mobile=ios&organization=8&action=reply&message=old&theme=dark');
  const calls: string[] = [];
  const history = {
    state: { router: 1 } as Record<string, unknown>,
    replaceState(state: Record<string, unknown>, _: string, url: URL) { calls.push('replace'); this.state = state; location.href = url.href; },
    pushState(state: Record<string, unknown>, _: string, url: URL) { calls.push('push'); this.state = state; location.href = url.href; },
  };
  Object.assign(globalThis, { location, history });
  try {
    const search = { ...inbox, query: 'private@example.org', page: 2 };
    writeMailRoute(search, 'account', true);
    writeMailRoute({ ...search, owner, message }, 'account', false);
    writeMailRoute({ ...search, owner, message }, 'account', false);
    assert.deepEqual(calls, ['replace', 'push']);
    writeMailRoute({ ...search, owner, message, conversation: true }, 'account', true);
    assert.equal(readMailRoute('account', 8)?.conversation, true);
    assert.equal(readMailRoute('other', 8)?.conversation, undefined);
    assert.equal((history.state.festappMail as { fromList?: boolean }).fromList, true);
    assert.equal(history.state.router, 1);
    assert.equal(location.search, '?festapp=1&mobile=ios&organization=8&theme=dark');
    assert.equal(location.hash, `#mail/8/${owner}/inbox?message=${message}`);
    assert.equal(readMailRoute('account', 8)?.query, search.query);
    assert.equal(readMailRoute('account', 8)?.mailboxId, mailboxId);
    assert.equal(readMailRoute('account', 8)?.owner, owner);
    assert.equal(readMailRoute('other', 8)?.query, '');
    assert.equal(readMailRoute('other', 8)?.mailboxId, owner);
    assert.equal(readMailRoute('account', 9), null);
  } finally {
    Reflect.deleteProperty(globalThis, 'location');
    Reflect.deleteProperty(globalThis, 'history');
  }
});
