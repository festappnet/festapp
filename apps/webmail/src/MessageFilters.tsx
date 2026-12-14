import { useEffect, useId, useRef, useState } from 'react';
import { MailIcon } from './MailIcon';
import { getLocale } from './paraglide/runtime.js';
import { m } from './paraglide/messages.js';
import { localDay } from './scheduleTime';

export const clearMessageFilters = { unread: false, hasAttachments: false, after: '', before: '' };
export type MessageFilterState = typeof clearMessageFilters;
type Period = Pick<MessageFilterState, 'after' | 'before'>;

function PeriodPanel({ id, initial, apply, cancel }: {
  id: string; initial: Period; apply: (period: Period) => void; cancel: () => void;
}) {
  const [after, setAfter] = useState(initial.after);
  const [before, setBefore] = useState(initial.before);
  const [opened] = useState(() => new Date());
  // Match the list query's browser-local day boundaries, including across DST.
  const zone = Intl.DateTimeFormat().resolvedOptions().timeZone;
  const today = localDay(opened, zone);
  const presets = [[1, m.filterToday()], [7, m.filterWeek()], [30, m.filterMonth()]] as const;

  return <form id={id} role="dialog" aria-label={m.filterPeriod()} className="filter-dates" onSubmit={(event) => {
    event.preventDefault();
    apply({ after, before });
  }}>
    <strong>{m.filterPeriod()}</strong>
    <div className="filter-presets">
      {presets.map(([days, label]) => {
        const first = new Date(opened);
        first.setDate(first.getDate() - days + 1);
        const start = localDay(first, zone);
        return <button key={days} type="button" autoFocus={days === 1} aria-pressed={after === start && before === today}
          onClick={() => { setAfter(start); setBefore(today); }}>{label}</button>;
      })}
    </div>
    <div className="filter-bounds">
      <label>{m.afterDate()}<input type="date" value={after} max={before || '9999-12-31'}
        onChange={(event) => setAfter(event.currentTarget.value)} /></label>
      <label>{m.beforeDate()}<input type="date" value={before} min={after || undefined} max="9999-12-31"
        onChange={(event) => setBefore(event.currentTarget.value)} /></label>
    </div>
    <div className="filter-actions">
      {(initial.after || initial.before) && <button type="button" className="quiet"
        onClick={() => apply({ after: '', before: '' })}>{m.clearPeriod()}</button>}
      <button type="button" className="quiet" onClick={cancel}>{m.cancel()}</button>
      <button type="submit" className="primary" disabled={!after && !before}>{m.applyPeriod()}</button>
    </div>
  </form>;
}

export function MessageFilters({ filters, change }: { filters: MessageFilterState; change: (filters: MessageFilterState) => void }) {
  const [open, setOpen] = useState(false);
  const panelId = useId();
  const periodMenu = useRef<HTMLDivElement>(null);
  const periodToggle = useRef<HTMLButtonElement>(null);
  const dateActive = Boolean(filters.after || filters.before);
  const active = filters.unread || filters.hasAttachments || dateActive;
  const formatDate = (value: string) => new Intl.DateTimeFormat(getLocale(), { dateStyle: 'medium' }).format(new Date(`${value}T00:00:00`));
  const period = filters.after && filters.before ? m.filterBetween({ from: formatDate(filters.after), to: formatDate(filters.before) }) :
    filters.after ? m.filterSince({ date: formatDate(filters.after) }) : filters.before ? m.filterUntil({ date: formatDate(filters.before) }) : m.filterPeriod();
  function closePeriod() {
    setOpen(false);
    periodToggle.current?.focus();
  }

  useEffect(() => {
    if (!open) return;
    function outside(event: Event) {
      if (event.target instanceof Node && !periodMenu.current?.contains(event.target)) setOpen(false);
    }
    document.addEventListener('pointerdown', outside);
    document.addEventListener('focusin', outside);
    return () => {
      document.removeEventListener('pointerdown', outside);
      document.removeEventListener('focusin', outside);
    };
  }, [open]);

  return <div className="message-filters" role="group" aria-label={m.filters()}>
    <button type="button" aria-pressed={filters.unread} onClick={() => change({ ...filters, unread: !filters.unread })}>
      <MailIcon name="unread" />{m.unread()}
    </button>
    <button type="button" aria-pressed={filters.hasAttachments} onClick={() => change({ ...filters, hasAttachments: !filters.hasAttachments })}>
      <MailIcon name="attachment" />{m.hasAttachments()}
    </button>
    <div ref={periodMenu} className="filter-period" onKeyDown={(event) => {
      if (event.key === 'Escape' && open) { event.stopPropagation(); closePeriod(); }
    }}>
      <button type="button" ref={periodToggle} data-active={dateActive || undefined} aria-haspopup="dialog"
        aria-expanded={open} aria-controls={open ? panelId : undefined} onClick={() => setOpen(!open)}>
        <MailIcon name="calendar" />{period}<MailIcon name="chevron" />
      </button>
      {open && <PeriodPanel id={panelId} initial={filters} cancel={closePeriod}
        apply={(range) => { change({ ...filters, ...range }); closePeriod(); }} />}
    </div>
    {active && <button type="button" className="quiet" onClick={() => { closePeriod(); change(clearMessageFilters); }}>{m.clearFilters()}</button>}
  </div>;
}
