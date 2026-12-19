import assert from 'node:assert/strict';
import test from 'node:test';
import { absenceDraft, absenceFields, absenceState, mailboxAbsence } from './absence';
import { MailError } from './notice';

const vacation = 'Back on Monday';
const ongoing = { enabled: true, startsAt: null, endsAt: null, autoReply: true };

test('only legacy mailboxes infer absence and automatic replies from saved text', () => {
  assert.deepEqual(mailboxAbsence({ vacation }), ongoing);
  assert.deepEqual(mailboxAbsence({ vacation, absence: null }), ongoing);
  assert.equal(mailboxAbsence({ vacation: '' }).enabled, false);
  const mailbox = { vacation, absence: { ...ongoing, enabled: false } };
  assert.equal(absenceDraft(mailbox).enabled, false);
  assert.equal(absenceDraft(mailbox).vacation, vacation);
  assert.deepEqual(absenceFields(absenceDraft(mailbox), mailbox), { absence: mailbox.absence });
});

test('absence starts inclusively, ends exclusively and can run without replies', () => {
  const startsAt = '2025-03-01T10:00:00Z';
  const endsAt = '2025-03-02T10:00:00Z';
  const absence = { ...ongoing, startsAt, endsAt, autoReply: false };
  assert.equal(absenceState(absence, Date.parse(startsAt) - 1), 'upcoming');
  assert.equal(absenceState(absence, Date.parse(startsAt)), 'active');
  assert.equal(absenceState(absence, Date.parse(endsAt)), 'off');
  assert.equal(absenceDraft({ vacation, absence }).enabled, false);
  assert.equal(absenceState(ongoing, Date.now()), 'active');
});

test('save sends the local window in UTC and includes reply text only when edited', () => {
  const mailbox = { vacation: '' };
  const draft = { ...absenceDraft(mailbox), enabled: true, zone: 'Europe/Prague', startsAt: '2099-01-03T10:30' };
  const absence = { ...ongoing, startsAt: '2099-01-03T09:30:00.000Z', autoReply: false };
  assert.deepEqual(absenceFields(draft, mailbox), { absence });
  assert.deepEqual(absenceFields({ ...draft, autoReply: true, vacation }, mailbox),
    { absence: { ...absence, autoReply: true }, vacation });
  assert.throws(() => absenceFields({ ...draft, autoReply: true, vacation: '   ' }, mailbox), MailError);
  assert.throws(() => absenceFields({ ...draft, endsAt: draft.startsAt }, mailbox), MailError);
  assert.throws(() => absenceFields({ ...draft, startsAt: '2027-03-28T02:30' }, mailbox), MailError);
});

test('saving an unchanged wall time preserves the exact stored instant', () => {
  const absence = { ...ongoing, startsAt: '2026-10-25T01:30:45.123456Z' };
  const mailbox = { vacation, absence };
  const draft = { ...absenceDraft(mailbox), zone: 'Europe/Prague', startsAt: '2026-10-25T02:30' };
  assert.deepEqual(absenceFields(draft, mailbox), { absence });
});
