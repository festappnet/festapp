import assert from 'node:assert/strict';
import test from 'node:test';
import { localClock, localDay, parseClock, resolveScheduleTimeZone, scheduleDate } from './scheduleTime';

test('accepts familiar typed times without correcting out-of-range values', () => {
  for (const [input, expected] of [['9', '09:00'], ['930', '09:30'], ['9.30', '09:30'], ['9:30 PM', '21:30'], ['12 AM', '00:00']]) {
    assert.equal(parseClock(input), expected);
  }
  for (const input of ['', '24:00', '2460', '13 PM', '9:7', '9:30 PM extra']) assert.equal(parseClock(input), null);
});

test('preserves the chosen local day and time and rejects impossible dates', () => {
  const zone = 'Europe/Prague';
  const date = scheduleDate('2028-02-29', '17:30', zone);
  assert.ok(date);
  assert.equal(localDay(date, zone), '2028-02-29');
  assert.equal(localClock(date, zone), '17:30');
  assert.equal(date.toISOString(), '2028-02-29T16:30:00.000Z');
  assert.equal(scheduleDate('2027-02-29', '17:30', zone), null);
});

test('uses the organization time zone across the daylight-saving gap and overlap', () => {
  const zone = resolveScheduleTimeZone('Europe/Prague');
  assert.equal(scheduleDate('2027-03-28', '02:30', zone), null);
  assert.equal(scheduleDate('2027-03-28', '03:30', zone)?.toISOString(), '2027-03-28T01:30:00.000Z');
  assert.equal(scheduleDate('2027-10-31', '02:30', zone)?.toISOString(), '2027-10-31T00:30:00.000Z');
  assert.equal(scheduleDate('2027-06-10', '08:00', 'America/New_York')?.toISOString(), '2027-06-10T12:00:00.000Z');
});
