function twoDigits(value: number) {
  return String(value).padStart(2, '0');
}

const clockFormatters = new Map<string, Intl.DateTimeFormat>();

export function resolveScheduleTimeZone(configured?: string) {
  try {
    return new Intl.DateTimeFormat('en', { timeZone: configured }).resolvedOptions().timeZone;
  } catch (error) {
    if (!(error instanceof RangeError)) throw error;
    return new Intl.DateTimeFormat('en').resolvedOptions().timeZone;
  }
}

function wallMinute(date: Date, timeZone: string) {
  let formatter = clockFormatters.get(timeZone);
  if (!formatter) {
    formatter = new Intl.DateTimeFormat('en-CA', {
      timeZone, year: 'numeric', month: '2-digit', day: '2-digit',
      hour: '2-digit', minute: '2-digit', hourCycle: 'h23',
    });
    clockFormatters.set(timeZone, formatter);
  }
  const parts = Object.fromEntries(formatter.formatToParts(date).map(({ type, value }) => [type, value]));
  return `${parts.year.padStart(4, '0')}-${parts.month}-${parts.day}T${parts.hour}:${parts.minute}`;
}

export function localDay(date: Date, timeZone: string) {
  return wallMinute(date, timeZone).slice(0, 10);
}

export function localClock(date: Date, timeZone: string) {
  return wallMinute(date, timeZone).slice(11);
}

export function parseClock(value: string) {
  const match = /^(\d{1,2})(?:\s*[:.,]\s*(\d{2})|(\d{2}))?\s*(am|pm)?$/i.exec(value.trim());
  if (!match) return null;
  const hour = Number(match[1]);
  const minute = Number(match[2] ?? match[3] ?? 0);
  const period = match[4]?.toLowerCase();
  if (minute > 59 || (period ? hour < 1 || hour > 12 : hour > 23)) return null;
  return `${twoDigits(period ? hour % 12 + (period === 'pm' ? 12 : 0) : hour)}:${twoDigits(minute)}`;
}

export function scheduleDate(day: string, value: string, timeZone: string) {
  const time = parseClock(value);
  if (!time || !/^\d{4}-\d{2}-\d{2}$/.test(day)) return null;
  const requested = `${day}T${time}`;
  const wall = new Date(`${requested}:00Z`);
  if (!Number.isFinite(wall.getTime()) || wall.toISOString().slice(0, 16) !== requested) return null;

  // Sample both sides of daylight-saving changes. A gap has no matching
  // instant, and an overlap uses the first occurrence of that wall time.
  let earliest: Date | null = null;
  for (const days of [-1, 0, 1]) {
    const probe = new Date(wall.getTime() + days * 86_400_000);
    const probeWall = new Date(`${wallMinute(probe, timeZone)}:00Z`);
    const candidate = new Date(wall.getTime() + probe.getTime() - probeWall.getTime());
    if (Number.isFinite(candidate.getTime()) && wallMinute(candidate, timeZone) === requested && (!earliest || candidate < earliest)) {
      earliest = candidate;
    }
  }
  return earliest;
}

export function atHour(day: Date, dayOffset: number, hour: number, timeZone: string) {
  const shiftedDay = new Date(day.getTime() + dayOffset * 86_400_000);
  return scheduleDate(shiftedDay.toISOString().slice(0, 10), String(hour), timeZone);
}
