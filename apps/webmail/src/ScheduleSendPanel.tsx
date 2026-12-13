import { useLayoutEffect, useRef, useState } from 'react';
import { m } from './paraglide/messages.js';
import { getLocale } from './paraglide/runtime.js';
import { atHour, localClock, localDay, parseClock, resolveScheduleTimeZone, scheduleDate } from './scheduleTime';

const suggestedHours = [8, 9, 12, 13, 16, 18];

export function ScheduleSendPanel({
  id, open, selection, select, cancel, confirm, disabled, confirmDisabled, needsRecipient, expired, configuredTimeZone,
}: {
  id: string;
  open: boolean;
  selection: Date | null;
  select: (date: Date | null) => void;
  cancel: () => void;
  confirm: (date: Date) => void;
  disabled: boolean;
  confirmDisabled: boolean;
  needsRecipient: boolean;
  expired: boolean;
  configuredTimeZone?: string;
}) {
  const timeZone = resolveScheduleTimeZone(configuredTimeZone);
  const [openedAt] = useState(() => new Date());
  const openedDay = new Date(`${localDay(openedAt, timeZone)}T12:00Z`);
  const [preset, setPreset] = useState<Date | null>(null);
  const [custom, setCustom] = useState(false);
  const [day, setDay] = useState('');
  const [clock, setClock] = useState('');
  const [month, setMonth] = useState(() => openedDay);
  const heading = useRef<HTMLHeadingElement>(null);
  const locale = getLocale();
  const today = localDay(new Date(), timeZone);
  const firstWeekday = locale === 'cs' ? 1 : 0;
  const year = month.getUTCFullYear();
  const monthIndex = month.getUTCMonth();
  const firstOfMonth = new Date(Date.UTC(year, monthIndex, 1, 12));
  const daysInMonth = new Date(Date.UTC(year, monthIndex + 1, 0)).getUTCDate();
  const dayOffset = (firstOfMonth.getUTCDay() - firstWeekday + 7) % 7;
  const daysUntilMonday = (8 - openedDay.getUTCDay()) % 7 || 7;
  const options = [
    { label: m.scheduleInHour(), date: new Date(Math.floor(openedAt.getTime() / 60_000 + 60) * 60_000) },
    { label: m.scheduleTomorrowMorning(), date: atHour(openedDay, 1, 8, timeZone) },
    { label: m.scheduleTomorrowAfternoon(), date: atHour(openedDay, 1, 13, timeZone) },
    ...(daysUntilMonday === 1 ? [] : [{ label: m.scheduleMondayMorning(), date: atHour(openedDay, daysUntilMonday, 8, timeZone) }]),
  ].flatMap(({ label, date }) => date ? [{ label, date }] : []);
  const dateTimeLabel = new Intl.DateTimeFormat(locale, { timeZone, weekday: 'short', day: 'numeric', month: 'short', hour: 'numeric', minute: '2-digit' });
  const dayLabel = new Intl.DateTimeFormat(locale, { timeZone: 'UTC', dateStyle: 'full' });
  const monthLabel = new Intl.DateTimeFormat(locale, { timeZone: 'UTC', month: 'long', year: 'numeric' });
  const weekdayLabel = new Intl.DateTimeFormat(locale, { timeZone: 'UTC', weekday: 'short' });
  const timeLabel = new Intl.DateTimeFormat(locale, { timeZone, timeStyle: 'short' });
  const zone = new Intl.DateTimeFormat(locale, { timeZone, timeZoneName: 'short' })
    .formatToParts(selection ?? openedAt).find((part) => part.type === 'timeZoneName')?.value;
  const availableTimes = day ? suggestedHours.map((hour) => scheduleDate(day, String(hour), timeZone))
    .filter((date): date is Date => date !== null && date.getTime() > Date.now()) : [];
  const invalidTime = custom && clock.trim() && (!parseClock(clock) || (day && !selection));
  const pastSelection = selection !== null && selection.getTime() <= Date.now();

  useLayoutEffect(() => {
    if (open) heading.current?.focus({ preventScroll: true });
  }, [custom, open]);

  function chooseCustom() {
    const date = selection ?? options[0].date;
    const value = localDay(date, timeZone);
    setDay(value);
    setClock(localClock(date, timeZone));
    setMonth(new Date(`${value}T12:00Z`));
    select(date);
    setCustom(true);
  }

  function chooseDay(value: string) {
    setDay(value);
    const date = scheduleDate(value, '12:00', 'UTC');
    if (date && value >= today) setMonth(date);
    select(scheduleDate(value, clock, timeZone));
  }

  function chooseClock(value: string) {
    setClock(value);
    select(scheduleDate(day, value, timeZone));
  }

  return <div className="compose-schedule" id={id} role="group" aria-labelledby={`${id}-title`}>
    <div className="schedule-heading">
      <h3 id={`${id}-title`} ref={heading} tabIndex={-1}>{m.sendLater()}</h3>
      {zone && <span>{m.scheduleTimeZone({ zone })}</span>}
    </div>
    {!custom ? <>
      <div className="schedule-presets">
        {options.map(({ label, date }) => <button key={label} type="button" disabled={disabled || date.getTime() <= Date.now()}
          aria-pressed={preset?.getTime() === date.getTime()} onClick={() => { setPreset(date); select(date); }}>
          <strong>{label}</strong><time dateTime={date.toISOString()}>{dateTimeLabel.format(date)}</time>
        </button>)}
      </div>
      <button className="quiet schedule-custom" type="button" disabled={disabled} onClick={chooseCustom}>
        <svg aria-hidden="true" focusable="false" width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.75" strokeLinecap="round" strokeLinejoin="round">
          <rect x="4" y="6" width="16" height="14" rx="2" /><path d="M8 4v4m8-4v4M4 10h16" />
        </svg>
        {m.scheduleCustom()}
      </button>
    </> : <>
      <div className="schedule-calendar" role="group" aria-label={m.scheduleCalendar()}>
        <div className="schedule-month">
          <button type="button" className="quiet" aria-label={m.schedulePreviousMonth()} disabled={disabled || firstOfMonth.toISOString().slice(0, 7) <= today.slice(0, 7)}
            onClick={() => setMonth(new Date(Date.UTC(year, monthIndex - 1, 1, 12)))}>‹</button>
          <strong aria-live="polite">{monthLabel.format(month)}</strong>
          <button type="button" className="quiet" aria-label={m.scheduleNextMonth()} disabled={disabled || (year >= 9999 && monthIndex === 11)}
            onClick={() => setMonth(new Date(Date.UTC(year, monthIndex + 1, 1, 12)))}>›</button>
        </div>
        <div className="schedule-days" aria-hidden="true">
          {Array.from({ length: 7 }, (_, index) => <span key={index}>{weekdayLabel.format(new Date(Date.UTC(2024, 0, 7 + index + firstWeekday, 12)))}</span>)}
        </div>
        <div className="schedule-days" role="radiogroup" aria-label={m.scheduleCalendar()}>
          {Array.from({ length: daysInMonth }, (_, index) => {
            const date = new Date(Date.UTC(year, monthIndex, index + 1, 12));
            const key = date.toISOString().slice(0, 10);
            return <label className="schedule-day" key={key} style={index === 0 ? { gridColumnStart: dayOffset + 1 } : undefined}>
              <input className="mail-sr-only" type="radio" name={`${id}-day`} aria-label={dayLabel.format(date)} checked={key === day}
                disabled={disabled || key < today} onChange={() => chooseDay(key)} />
              <span aria-hidden="true">{index + 1}</span>
            </label>;
          })}
        </div>
      </div>
      <div className="schedule-fields">
        <label>{m.scheduleDate()}<input type="date" min={today} max="9999-12-31" value={day} disabled={disabled}
          onChange={(event) => chooseDay(event.target.value)} /></label>
        <label>{m.scheduleTime()}<input type="text" inputMode="numeric" placeholder="9:30" value={clock} disabled={disabled}
          aria-invalid={Boolean(invalidTime)} aria-describedby={invalidTime ? `${id}-error` : undefined}
          onChange={(event) => chooseClock(event.target.value)} onBlur={(event) => {
            const time = parseClock(event.target.value);
            if (time) setClock(time);
          }} /></label>
      </div>
      {availableTimes.length > 0 && <div className="schedule-times" role="group" aria-label={m.scheduleQuickTimes()}>
        {availableTimes.map((date) => <button key={date.getTime()} type="button" disabled={disabled}
          aria-pressed={selection?.getTime() === date.getTime()} onClick={() => chooseClock(localClock(date, timeZone))}>{timeLabel.format(date)}</button>)}
      </div>}
    </>}
    <div id={`${id}-error`} className="schedule-error" aria-live="polite">
      {invalidTime ? m.scheduleInvalidTime() : pastSelection || expired ? m.scheduleFuture() : ''}
    </div>
    <div className="actions compose-schedule-actions">
      {custom && <button className="quiet schedule-back" type="button" disabled={disabled} onClick={() => { setCustom(false); select(preset); }}>{m.back()}</button>}
      <button type="button" className="quiet" disabled={disabled} onClick={cancel}>{m.cancel()}</button>
      <button type="button" className="primary" disabled={confirmDisabled || !selection || pastSelection || expired}
        onClick={() => { if (selection) confirm(selection); }}>{needsRecipient ? m.scheduleAddRecipient() : m.scheduleSend()}</button>
    </div>
  </div>;
}
