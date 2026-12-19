import { useEffect, useState } from 'react';
import { absenceState, mailboxAbsence, type absenceDraft } from './absence';
import type { Mailbox } from './api';
import { MailIcon } from './MailIcon';
import { m } from './paraglide/messages.js';
import { getLocale } from './paraglide/runtime.js';

function replyAvailable(mailbox: Mailbox) {
  return mailbox.absenceReplyAvailable ?? !mailbox.transportDisabled;
}

export function AbsenceBanner({ mailbox, edit }: { mailbox: Mailbox; edit: () => void }) {
  const absence = mailboxAbsence(mailbox);
  const [tick, refresh] = useState(0);
  const state = absenceState(absence, Date.now());
  const boundary = state === 'upcoming' ? absence.startsAt : state === 'active' ? absence.endsAt : null;
  useEffect(() => {
    if (!boundary) return;
    const update = () => refresh((previous) => previous + 1);
    // Long absences can exceed the browser's maximum timeout.
    const timer = window.setTimeout(update, Math.min(Date.parse(boundary) - Date.now(), 2_000_000_000));
    document.addEventListener('visibilitychange', update);
    return () => {
      window.clearTimeout(timer);
      document.removeEventListener('visibilitychange', update);
    };
  }, [boundary, tick]);
  if (state === 'off') return null;
  const format = new Intl.DateTimeFormat(getLocale(), { dateStyle: 'medium', timeStyle: 'short' });
  return <div className="absence-banner" data-state={state}>
    <MailIcon name="calendar" />
    <div role="status">
      <strong>{state === 'upcoming' && absence.startsAt
        ? m.absenceUpcoming({ start: format.format(Date.parse(absence.startsAt)) }) : m.absenceActive()}</strong>
      {' '}{absence.endsAt ? m.absenceUntil({ end: format.format(Date.parse(absence.endsAt)) }) : m.absenceOpenEnded()}
      <div>{!absence.autoReply ? m.absenceReplyOff() : replyAvailable(mailbox) ? m.absenceReplyOn() : m.absenceReplyUnavailable()}</div>
    </div>
    {mailbox.manage && <button type="button" className="quiet" aria-label={m.editAbsence()} onClick={edit}>{m.edit()}</button>}
  </div>;
}

type Draft = ReturnType<typeof absenceDraft>;

export function AbsenceSettings({ mailbox, draft, change }: {
  mailbox: Mailbox; draft: Draft; change: (value: Draft) => void;
}) {
  return <section className="settings-content" aria-label={m.absenceTitle()}>
    <p className="help">{m.absenceShared()}</p>
    <fieldset>
      <legend>{m.absenceTitle()}</legend>
      <label className="check"><input type="checkbox" checked={draft.enabled}
        onChange={(event) => change({ ...draft, enabled: event.target.checked })} />{m.absenceEnable()}</label>
      {draft.enabled && <>
        <div className="absence-dates">
          <label>{m.absenceStart()}<input type="datetime-local" value={draft.startsAt}
            onChange={(event) => change({ ...draft, startsAt: event.target.value })} /></label>
          <label>{m.absenceEnd()}<input type="datetime-local" value={draft.endsAt}
            onChange={(event) => change({ ...draft, endsAt: event.target.value })} /></label>
        </div>
        <p className="help">{m.absenceTimeHelp()} {m.scheduleTimeZone({ zone: draft.zone })}</p>
      </>}
    </fieldset>
    {draft.enabled && <fieldset>
      <legend>{m.autoReply()}</legend>
      <label className="check"><input type="checkbox" checked={draft.autoReply}
        onChange={(event) => change({ ...draft, autoReply: event.target.checked })} />{m.absenceSendReply()}</label>
      {draft.autoReply && <>
        {(mailbox.transportDisabled || (mailboxAbsence(mailbox).autoReply && !replyAvailable(mailbox))) && <p role="status" className="help">{m.absenceReplyUnavailable()}</p>}
        <label>{m.absenceReplyText()}<textarea required rows={5} maxLength={16000} value={draft.vacation}
          onChange={(event) => change({ ...draft, vacation: event.target.value })} /></label>
      </>}
    </fieldset>}
  </section>;
}
