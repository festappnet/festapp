import assert from 'node:assert/strict';
import { test } from 'node:test';
import { MAX_RECIPIENTS, parseRecipients, recipientIssue } from './recipients';

test('parses addresses and pasted display names without committing an unfinished search', () => {
  assert.deepEqual(parseRecipients('"Nováková, Jana" <JANA@example.org>; petr@example.org\nEva <eva@example.org>'),
    ['jana@example.org', 'petr@example.org', 'eva@example.org']);
  assert.deepEqual(parseRecipients('one@example.org two@example.org'), ['one@example.org', 'two@example.org']);
  assert.equal(parseRecipients('Nováková Jana'), null);
  assert.equal(parseRecipients('petr@example.org; Eva'), null);
  assert.equal(parseRecipients('"petr@example.org'), null);
  assert.equal(parseRecipients('petr@example.org Jana <jana@example.org>'), null);
  assert.deepEqual(parseRecipients('"Jana @ tým" <jana@example.org>'), ['jana@example.org']);
});

test('rejects case-insensitive duplicates and applies the shared destination limit', () => {
  assert.equal(recipientIssue(['Karel@example.org'], ['karel@example.org']), 'duplicate');
  const full = Array.from({ length: MAX_RECIPIENTS }, (_, index) => `participant-${index}@example.org`);
  assert.equal(recipientIssue(full), undefined);
  assert.equal(recipientIssue(full, ['further@example.org']), 'limit');
});
