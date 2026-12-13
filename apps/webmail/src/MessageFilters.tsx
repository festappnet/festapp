import { useRef } from 'react';
import { getLocale } from './paraglide/runtime.js';
import { m } from './paraglide/messages.js';

export const clearMessageFilters = { unread: false, hasAttachments: false, after: '', before: '' };
export type MessageFilterState = typeof clearMessageFilters;

export function MessageFilters({ filters, change }: { filters: MessageFilterState; change: (filters: MessageFilterState) => void }) {
  const periodMenu = useRef<HTMLDetailsElement>(null);
  const periodToggle = useRef<HTMLElement>(null);
  const dateActive = Boolean(filters.after || filters.before);
  const active = filters.unread || filters.hasAttachments || dateActive;
  const formatDate = (value: string) => new Intl.DateTimeFormat(getLocale(), { dateStyle: 'medium' }).format(new Date(`${value}T00:00:00`));
  const period = filters.after && filters.before ? m.filterBetween({ from: formatDate(filters.after), to: formatDate(filters.before) }) :
    filters.after ? m.filterSince({ date: formatDate(filters.after) }) : filters.before ? m.filterUntil({ date: formatDate(filters.before) }) : m.filterPeriod();
  function closePeriod() {
    if (periodMenu.current) periodMenu.current.open = false;
    periodToggle.current?.focus();
  }

  return <div className="message-filters" role="group" aria-label={m.filters()}>
    <button type="button" aria-pressed={filters.unread} onClick={() => change({ ...filters, unread: !filters.unread })}>{m.unread()}</button>
    <button type="button" aria-pressed={filters.hasAttachments} onClick={() => change({ ...filters, hasAttachments: !filters.hasAttachments })}>{m.hasAttachments()}</button>
    <details ref={periodMenu} className="filter-period" data-active={dateActive || undefined} onKeyDown={(event) => {
      if (event.key === 'Escape' && periodMenu.current?.open) { event.stopPropagation(); closePeriod(); }
    }}>
      <summary ref={periodToggle}>{period}</summary>
      <div className="filter-dates">
        <label>{m.afterDate()}<input type="date" value={filters.after} max={filters.before || undefined} onChange={(event) => {
          if (event.currentTarget.validity.valid) change({ ...filters, after: event.currentTarget.value });
        }} /></label>
        <label>{m.beforeDate()}<input type="date" value={filters.before} min={filters.after || undefined} onChange={(event) => {
          if (event.currentTarget.validity.valid) change({ ...filters, before: event.currentTarget.value });
        }} /></label>
        <button type="button" className="quiet" onClick={closePeriod}>{m.close()}</button>
      </div>
    </details>
    {active && <button type="button" className="quiet" onClick={() => { closePeriod(); change(clearMessageFilters); }}>{m.clearFilters()}</button>}
  </div>;
}
