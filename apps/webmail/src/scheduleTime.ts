function twoDigits(value: number) {
  return String(value).padStart(2, '0');
}

export function localDay(date: Date) {
  return `${String(date.getFullYear()).padStart(4, '0')}-${twoDigits(date.getMonth() + 1)}-${twoDigits(date.getDate())}`;
}

export function localClock(date: Date) {
  return `${twoDigits(date.getHours())}:${twoDigits(date.getMinutes())}`;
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

export function scheduleDate(day: string, value: string) {
  const time = parseClock(value);
  if (!time || !/^\d{4}-\d{2}-\d{2}$/.test(day)) return null;
  const date = new Date(`${day}T${time}`);
  // Date can normalize a nonexistent local time during a daylight-saving change.
  return Number.isFinite(date.getTime()) && localDay(date) === day && localClock(date) === time ? date : null;
}

export function atHour(now: Date, dayOffset: number, hour: number) {
  return new Date(now.getFullYear(), now.getMonth(), now.getDate() + dayOffset, hour);
}
