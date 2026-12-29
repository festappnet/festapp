import assert from 'node:assert/strict';
import { test } from 'node:test';
import { submissionReceipt, watchSubmission, type SendReceipt } from './sendConfirmation';

const message = { id: 'm', mailboxId: 'box', revision: 3, status: 'queued' };

test('only a complete send confirms success, independently of the reader', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const pending = submissionReceipt(message)!;
  assert.equal(pending.status, 'pending');
  const results: (SendReceipt | undefined)[] = [];
  let reads = 0;
  watchSubmission({ async call<T>(action: string, data?: object) {
    reads++;
    assert.equal(action, 'get');
    assert.deepEqual(data, { id: 'm', mailboxId: 'box' });
    return { ...message, status: reads === 1 ? 'queued' : 'sent' } as T;
  } }, pending, new AbortController().signal, (receipt) => results.push(receipt));
  t.mock.timers.tick(1000);
  await Promise.resolve();
  assert.deepEqual(results, []);
  t.mock.timers.tick(2000);
  await Promise.resolve();
  t.mock.timers.tick(60_000);
  await Promise.resolve();
  assert.equal(reads, 2);
  assert.deepEqual(results, [{ ...message, status: 'sent' }]);
});

test('scheduling, incomplete delivery and later revisions cannot confirm the original send', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  assert.equal(submissionReceipt({ ...message, status: 'scheduled' })?.status, 'scheduled');
  assert.equal(submissionReceipt({ ...message, status: 'delivered' })?.status, 'sent');
  for (const status of ['partial', 'unknown', 'failed', 'bounced', 'paused', 'suppressed']) {
    assert.equal(submissionReceipt({ ...message, status }), undefined);
  }
  const results: (SendReceipt | undefined)[] = [];
  const controller = new AbortController();
  const api = { async call<T>() { return { ...message, revision: 4, status: 'delivered' } as T; } };
  watchSubmission(api, submissionReceipt(message)!, controller.signal, (receipt) => results.push(receipt));
  watchSubmission(api, submissionReceipt(message)!, new AbortController().signal, (receipt) => results.push(receipt));
  controller.abort();
  t.mock.timers.tick(1000);
  await Promise.resolve();
  assert.deepEqual(results, [undefined]);
});
