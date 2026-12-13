import { useLayoutEffect, useRef, useState } from 'react';
import { m } from './paraglide/messages.js';
import { getLocale } from './paraglide/runtime.js';
import { atHour, localClock, localDay, parseClock, scheduleDate } from './scheduleTime';

const suggestedHours = [8, 9, 12, 13, 16, 18];

export function ScheduleSendPanel({ id, selection, select, cancel, disabled, busy, expired }: {
  id: string;
  selection: Date | null;
  select: (date: Date | null) => void;
  cancel: () => void;
  disabled: boolean;
  busy: boolean;
  expired: boolean;
}) {
  const [openedAt] = useState(() => new Date());
  const [preset, setPreset] = useState<Date | null>(null);
  const [custom, setCustom] = useState(false);
  const [day, setDay] = useState('');
  const [clock, setClock] = useState('');
  const [month, setMonth] = useState(openedAt);
  const heading = useRef<HTMLHeadingElement>(null);
  const locale = getLocale();
  const today = localDay(new Date());
  const firstWeekday = locale === 'cs' ? 1 : 0;
  const firstOfMonth = new Date(month.getFullYear(), month.getMonth(), 1, 12);
  const daysInMonth = new Date(month.getFullYear(), month.getMonth() + 1, 0).getDate();
  const dayOffset = (firstOfMonth.getDay() - firstWeekday + 7) % 7;
  const daysUntilMonday = (8 - openedAt.getDay()) % 7 || 7;
  const options = [
    { label: m.scheduleInHour(), date: new Date(Math.floor(openedAt.getTime() / 60_000 + 60) * 60_000) },
    { label: m.scheduleTomorrowMorning(), date: atHour(openedAt, 1, 8) },
    { label: m.scheduleTomorrowAfternoon(), date: atHour(openedAt, 1, 13) },
    ...(daysUntilMonday === 1 ? [] : [{ label: m.scheduleMondayMorning(), date: atHour(openedAt, daysUntilMonday, 8) }]),
  ];
  const dateTimeLabel = new Intl.DateTimeFormat(locale, { weekday: 'short', day: 'numeric', month: 'short', hour: 'numeric', minute: '2-digit' });
  const dayLabel = new Intl.DateTimeFormat(locale, { dateStyle: 'full' });
  const monthLabel = new Intl.DateTimeFormat(locale, { month: 'long', year: 'numeric' });
  const weekdayLabel = new Intl.DateTimeFormat(locale, { weekday: 'short' });
  const timeLabel = new Intl.DateTimeFormat(locale, { timeStyle: 'short' });
  const zone = new Intl.DateTimeFormat(locale, { timeZoneName: 'short' })
    .formatToParts(selection ?? openedAt).find((part) => part.type === 'timeZoneName')?.value;
  const availableTimes = day ? suggestedHours.map((hour) => scheduleDate(day, String(hour)))
    .filter((date): date is Date => date !== null && date.getTime() > Date.now()) : [];
  const invalidTime = custom && clock.trim() && (!parseClock(clock) || (day && !selection));
  const pastSelection = selection !== null && selection.getTime() <= Date.now();

  useLayoutEffect(() => { heading.current?.focus(); }, [custom]);

  function chooseCustom() {
    const date = selection ?? options[0].date;
    setDay(localDay(date));
    setClock(localClock(date));
    setMonth(date);
    select(date);
    setCustom(true);
  }

  function chooseDay(value: string) {
    setDay(value);
    const date = scheduleDate(value, '12:00');
    if (date && value >= today) setMonth(date);
    select(scheduleDate(value, clock));
  }

  function chooseClock(value: string) {
    setClock(value);
    select(scheduleDate(day, value));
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
          <button type="button" className="quiet" aria-label={m.schedulePreviousMonth()} disabled={disabled || localDay(firstOfMonth).slice(0, 7) <= today.slice(0, 7)}
            onClick={() => setMonth(new Date(month.getFullYear(), month.getMonth() - 1, 1, 12))}>‹</button>
          <strong aria-live="polite">{monthLabel.format(month)}</strong>
          <button type="button" className="quiet" aria-label={m.scheduleNextMonth()} disabled={disabled || (month.getFullYear() >= 9999 && month.getMonth() === 11)}
            onClick={() => setMonth(new Date(month.getFullYear(), month.getMonth() + 1, 1, 12))}>›</button>
        </div>
        <div className="schedule-days" aria-hidden="true">
          {Array.from({ length: 7 }, (_, index) => <span key={index}>{weekdayLabel.format(atHour(new Date(2024, 0, 7), index + firstWeekday, 12))}</span>)}
        </div>
        <div className="schedule-days" role="radiogroup" aria-label={m.scheduleCalendar()}>
          {Array.from({ length: daysInMonth }, (_, index) => {
            const date = new Date(month.getFullYear(), month.getMonth(), index + 1, 12);
            const key = localDay(date);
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
          aria-pressed={selection?.getTime() === date.getTime()} onClick={() => chooseClock(localClock(date))}>{timeLabel.format(date)}</button>)}
      </div>}
    </>}
    <div id={`${id}-error`} className="schedule-error" aria-live="polite">
      {invalidTime ? m.scheduleInvalidTime() : pastSelection || expired ? m.scheduleFuture() : ''}
    </div>
    <div className="actions compose-schedule-actions">
      {custom && <button className="quiet schedule-back" type="button" disabled={busy} onClick={() => { setCustom(false); select(preset); }}>{m.back()}</button>}
      <button type="button" className="quiet" disabled={busy} onClick={cancel}>{m.cancel()}</button>
      <button type="submit" className="primary" disabled={disabled || !selection || pastSelection || expired}>{m.scheduleSend()}</button>
    </div>
  </div>;
}
