import assert from 'node:assert/strict';
import test from 'node:test';
import { localClock, localDay, parseClock, scheduleDate } from './scheduleTime';

test('accepts familiar typed times without correcting out-of-range values', () => {
  for (const [input, expected] of [['9', '09:00'], ['930', '09:30'], ['9.30', '09:30'], ['9:30 PM', '21:30'], ['12 AM', '00:00']]) {
    assert.equal(parseClock(input), expected);
  }
  for (const input of ['', '24:00', '2460', '13 PM', '9:7', '9:30 PM extra']) assert.equal(parseClock(input), null);
});

test('preserves the chosen local day and time and rejects impossible dates', () => {
  const date = scheduleDate('2028-02-29', '17:30');
  assert.ok(date);
  assert.equal(localDay(date), '2028-02-29');
  assert.equal(localClock(date), '17:30');
  assert.equal(scheduleDate('2027-02-29', '17:30'), null);
});
