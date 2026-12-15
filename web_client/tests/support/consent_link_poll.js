import assert from 'node:assert/strict';
import {setTimeout as nextTurn} from 'node:timers/promises';

// Each JSDOM window owns its provider poll or opener watcher. Leave the
// handshake, lease expiry and 20-second heartbeat on their original timers.
export function controlConsentPoll(win) {
 const interval = win.setInterval.bind(win), clear = win.clearInterval.bind(win);
 const polls = new Map();
 let id = -1; // JSDOM allocates positive timer IDs.
 win.setInterval = (fn, ms, ...args) => {
  if (ms !== 1000) return interval(fn, ms, ...args);
  const handle = id--;
  polls.set(handle, () => fn.apply(win, args));
  return handle;
 };
 win.clearInterval = handle => {
  if (!polls.delete(handle)) clear(handle);
 };
 return async () => {
  // Let provider hooks finish their microtasks before the next poll.
  await Promise.resolve();
  assert.ok(polls.size, 'expected a live one-second consent poll');
  for (const handle of [...polls.keys()]) polls.get(handle)?.();
  await flushConsentMessages();
 };
}

// The fixture delivers postMessage asynchronously in both directions.
export async function flushConsentMessages() {
 await nextTurn(0);
 await nextTurn(0);
}
