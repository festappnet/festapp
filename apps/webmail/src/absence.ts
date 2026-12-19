import type { Mailbox } from './api';
import { MailError } from './notice';
import { m } from './paraglide/messages.js';
import { localClock, localDay, resolveScheduleTimeZone, scheduleDate } from './scheduleTime';

export type Absence = { enabled: boolean; startsAt: string | null; endsAt: string | null; autoReply: boolean };
type Source = Pick<Mailbox, 'absence' | 'vacation'>;

export function mailboxAbsence(mailbox: Source): Absence {
  const legacy = Boolean(mailbox.vacation);
  return mailbox.absence ?? { enabled: legacy, startsAt: null, endsAt: null, autoReply: legacy };
}

export function absenceState({ enabled, startsAt, endsAt }: Absence, now: number) {
  if (!enabled || (endsAt && Date.parse(endsAt) <= now)) return 'off';
  return startsAt && Date.parse(startsAt) > now ? 'upcoming' : 'active';
}

function localDateTime(iso: string | null, zone: string) {
  if (!iso) return '';
  const date = new Date(iso);
  return localDay(date, zone) + 'T' + localClock(date, zone);
}

export function absenceDraft(mailbox: Source) {
  const zone = resolveScheduleTimeZone();
  const absence = mailboxAbsence(mailbox);
  const enabled = absenceState(absence, Date.now()) !== 'off';
  return { enabled, startsAt: enabled ? localDateTime(absence.startsAt, zone) : '', endsAt: enabled ? localDateTime(absence.endsAt, zone) : '',
    zone, autoReply: absence.autoReply, vacation: mailbox.vacation ?? '' };
}

export function absenceFields({ enabled, startsAt, endsAt, autoReply, zone, vacation }: ReturnType<typeof absenceDraft>, mailbox: Source) {
  const saved = mailboxAbsence(mailbox);
  function instant(value: string, previous: string | null) {
    if (!enabled || !value) return null;
    if (previous && value === localDateTime(previous, zone)) return previous;
    const [day, time] = value.split('T');
    const date = scheduleDate(day, time, zone);
    if (!date) throw new MailError(m.absenceInvalidTime);
    return date.toISOString();
  }
  const absence = { enabled, startsAt: instant(startsAt, saved.startsAt), endsAt: instant(endsAt, saved.endsAt), autoReply };
  if (absence.endsAt && Date.parse(absence.endsAt) <= Math.max(Date.now(), absence.startsAt ? Date.parse(absence.startsAt) : 0)) {
    throw new MailError(m.absenceInvalidEnd);
  }
  if (enabled && autoReply && !vacation.trim()) throw new MailError(m.absenceReplyRequired);
  return { absence, ...(vacation !== (mailbox.vacation ?? '') ? { vacation } : {}) };
}
