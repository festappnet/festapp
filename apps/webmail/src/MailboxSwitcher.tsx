import { useEffect, useId, useLayoutEffect, useRef, useState, type KeyboardEvent } from 'react';
import type { Mailbox } from './api';
import { mailboxGroup } from './mailLocation';
import { MailboxTransportInfo } from './MailboxTransportInfo';
import { m } from './paraglide/messages.js';
import { getLocale } from './paraglide/runtime.js';

import { foldMailSearch } from './mailSearch';

type CollapsibleGroup = Exclude<ReturnType<typeof mailboxGroup>, 'main'>;

export function UnreadCount({ count, unavailable }: { count?: number; unavailable?: boolean }) {
  const format = new Intl.NumberFormat(getLocale());
  const label = count === undefined
    ? unavailable ? m.unreadCountUnavailable() : m.unreadCountLoading()
    : m.unreadCount({ count: format.format(count) });
  return <>
    <span className="mail-sr-only">{label}</span>
    {count === undefined
      ? <span className="unread-count pending" aria-hidden>{unavailable ? '!' : '…'}</span>
      : count > 0 && <span className="unread-count" aria-hidden>{count > 99 ? m.unreadCountOverflow() : format.format(count)}</span>}
  </>;
}

export function MailboxSwitcher({ items, value, counts, unavailable, change }: {
  items: Mailbox[]; value: string; counts?: ReadonlyMap<string, number>; unavailable?: boolean; change: (id: string) => void;
}) {
  const [open, setOpen] = useState(false);
  const [query, setQuery] = useState('');
  const [expanded, setExpanded] = useState({ service: false, archive: false });
  const root = useRef<HTMLDivElement>(null);
  const trigger = useRef<HTMLButtonElement>(null);
  const menu = useRef<HTMLDivElement>(null);
  const search = useRef<HTMLInputElement>(null);
  const prefix = useRef({ text: '', time: 0 });
  const menuId = useId();
  const currentId = useId();
  const addressId = useId();
  const unreadId = useId();
  const otherUnreadId = useId();
  const current = items.find(({ id }) => id === value);
  const selected = current ?? items[0];
  const currentGroup = selected && mailboxGroup(selected);
  const multiple = items.length > 1;
  const filter = foldMailSearch(query.trim());
  const grouped = { main: [] as Mailbox[], service: [] as Mailbox[], archive: [] as Mailbox[] };
  for (const item of items) grouped[mailboxGroup(item)].push(item);
  const groups = [
    { key: 'service', label: m.serviceMailboxes(), options: grouped.service },
    { key: 'archive', label: m.archiveMailboxes(), options: grouped.archive },
  ] satisfies { key: CollapsibleGroup; label: string; options: Mailbox[] }[];
  const matches = filter ? [...grouped.main, ...grouped.service, ...grouped.archive].filter(({ name, address }) =>
    foldMailSearch(name + ' ' + address).includes(filter)) : [];

  function close(restore = false) {
    setOpen(false);
    setQuery('');
    setExpanded({ service: false, archive: false });
    prefix.current = { text: '', time: 0 };
    if (restore) trigger.current?.focus({ preventScroll: true });
  }

  function buttons() {
    return Array.from(menu.current?.querySelectorAll<HTMLButtonElement>('[role="menuitemradio"], [role="menuitem"]') ?? []);
  }

  useLayoutEffect(() => {
    if (!open || !multiple) return;
    const entries = buttons();
    (entries.find((element) => element.dataset.mailbox === selected?.id)
      ?? entries.find((element) => currentGroup !== 'main' && element.dataset.mailboxGroup === currentGroup)
      ?? entries[0] ?? search.current)?.focus();
  }, [open, multiple, selected?.id, currentGroup]);

  useEffect(() => {
    if (!multiple) close();
  }, [multiple]);

  useEffect(() => {
    if (!open) return;
    function outside(event: PointerEvent) {
      if (event.target instanceof Node && !root.current?.contains(event.target)) close();
    }
    document.addEventListener('pointerdown', outside);
    return () => document.removeEventListener('pointerdown', outside);
  }, [open]);

  function handleKeys(event: KeyboardEvent<HTMLDivElement>) {
    if (event.key === 'Escape') {
      event.preventDefault();
      event.stopPropagation();
      close(true);
      return;
    }
    const entries = buttons();
    if (!entries.length) return;
    const index = entries.findIndex((element) => element === document.activeElement);
    if (event.target === search.current && !['ArrowDown', 'ArrowUp'].includes(event.key)) return;
    if (['ArrowDown', 'ArrowUp', 'Home', 'End'].includes(event.key)) {
      event.preventDefault();
      const last = entries.length - 1;
      const next = event.key === 'Home' ? 0 : event.key === 'End' ? last
        : event.key === 'ArrowDown' ? (index + 1) % entries.length
        : index <= 0 ? last : index - 1;
      entries[next].focus();
    } else if (index >= 0 && event.key.length === 1 && event.key !== ' ' && !event.metaKey && !event.ctrlKey && !event.altKey) {
      const now = Date.now();
      const text = (now - prefix.current.time < 650 ? prefix.current.text : '') + foldMailSearch(event.key);
      prefix.current = { text, time: now };
      const next = [...entries.slice(index + 1), ...entries.slice(0, index + 1)].find((entry) => {
        const item = items.find(({ id }) => id === entry.dataset.mailbox);
        const labels = item ? [item.name, item.address] : [entry.querySelector('strong')?.textContent ?? ''];
        return labels.some((label) => foldMailSearch(label).startsWith(text));
      });
      if (next) {
        event.preventDefault();
        next.focus();
      }
    }
  }

  if (!selected) return null;
  const selectedId = selected.id;
  function option(item: Mailbox) {
    return <button key={item.id} className="mailbox-choice" type="button"
      role="menuitemradio" aria-checked={item.id === selectedId} tabIndex={-1}
      data-mailbox={item.id} data-transport-disabled={item.transportDisabled || undefined} onClick={() => {
        close(true);
        if (item.id !== selectedId) change(item.id);
      }}>
      <span className="mailbox-option-label">
        <strong>{item.name}</strong><small>{item.address}</small>
        {item.transportDisabled && <small className="mailbox-option-inactive">{m.mailboxTransportInactive()}</small>}
      </span>
      <UnreadCount count={counts?.get(item.id)} unavailable={unavailable} />
      <span className="mailbox-option-mark" aria-hidden>{item.id === selectedId ? '✓' : ''}</span>
    </button>;
  }
  const otherUnread = items.some(({ id }) => id !== selected.id && (counts?.get(id) ?? 0) > 0);
  const otherUnreadLabel = otherUnread ? m.otherMailboxesUnread() : undefined;
  const selection = <>
    <div className="mailbox-option-label">
      <div className="mailbox-name-with-info">
        {multiple ? <button className="mailbox-trigger" type="button" ref={trigger}
          aria-label={m.mailbox()} title={otherUnreadLabel}
          aria-describedby={[currentId, addressId, unreadId, ...(otherUnread ? [otherUnreadId] : [])].join(' ')}
          aria-haspopup="menu" aria-expanded={open} aria-controls={open ? menuId : undefined}
          onClick={() => open ? close() : setOpen(true)} onKeyDown={(event) => {
            if (!open && ['ArrowDown', 'ArrowUp'].includes(event.key)) {
              event.preventDefault();
              setOpen(true);
            }
          }}>
          <strong id={currentId}>{selected.name}</strong>
        </button> : <strong>{selected.name}</strong>}
        {selected.transportDisabled && <MailboxTransportInfo key={selected.id} />}
      </div>
      <small id={addressId}>{selected.address}</small>
    </div>
    <span id={unreadId}><UnreadCount count={counts?.get(selected.id)} unavailable={unavailable} /></span>
  </>;
  if (!multiple) return <div className="mailbox-choice" role="group" aria-label={m.mailbox()}>{selection}</div>;

  return <div className="mailbox-picker" ref={root} onBlur={(event) => {
    if (open && !event.currentTarget.contains(event.relatedTarget)) close();
  }}>
    <div className="mailbox-choice mailbox-current">
      {selection}
      {otherUnread && <>
        <span className="mailbox-other-unread" aria-hidden />
        <span className="mail-sr-only" id={otherUnreadId}>{otherUnreadLabel}</span>
      </>}
      <span className="mailbox-chevron" aria-hidden>⌄</span>
    </div>
    {open && <div className="mailbox-options" onKeyDown={handleKeys}>
      {(items.length > 7 || groups.some(({ options }) => options.length > 0)) && <input ref={search} type="search" value={query} aria-label={m.searchMailboxes()}
        placeholder={m.searchMailboxes()} onChange={(event) => setQuery(event.target.value)} />}
      <div role="menu" id={menuId} ref={menu} aria-label={m.mailbox()}>
        {filter ? matches.map(option) : <>
          {grouped.main.map(option)}
          {groups.filter(({ options }) => options.length > 0).map(({ key, label, options }) => {
            const labelId = `${menuId}-${key}-label`;
            const groupId = `${menuId}-${key}`;
            const unread = counts && options.every(({ id }) => counts.has(id))
              ? options.reduce((total, { id }) => total + (counts.get(id) ?? 0), 0) : undefined;
            return <div key={key} className="mailbox-section" role="none">
              <button className="mailbox-choice mailbox-section-toggle" type="button" role="menuitem"
                tabIndex={-1} data-mailbox-group={key} aria-expanded={expanded[key]} aria-controls={groupId}
                onClick={() => setExpanded((previous) => ({ ...previous, [key]: !previous[key] }))}>
                <span className="mailbox-option-label"><strong id={labelId}>{label}</strong></span>
                <UnreadCount count={unread} unavailable={unavailable} />
                <span className="mailbox-chevron" aria-hidden>⌄</span>
              </button>
              <div id={groupId} role="group" aria-labelledby={labelId} hidden={!expanded[key]}>
                {expanded[key] && options.map(option)}
              </div>
            </div>;
          })}
        </>}
      </div>
      {filter && matches.length === 0 && <p className="mailbox-empty" role="status">{m.noMailboxesMatch()}</p>}
    </div>}
  </div>;
}
