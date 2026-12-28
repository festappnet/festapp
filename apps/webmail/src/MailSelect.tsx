import { useEffect, useId, useLayoutEffect, useRef, useState, type KeyboardEvent } from 'react';
import { MailIcon } from './MailIcon';
import { foldMailSearch } from './mailSearch';

type Option = {
  value: string | number;
  label: string;
  disabled?: boolean;
  lang?: string;
  group?: string;
};

type Props = {
  label: string;
  value: string | number;
  options: Option[];
  onChange: (value: string) => void;
  id?: string;
  disabled?: boolean;
  describedBy?: string;
  className?: string;
  placeholder?: string;
  searchScope?: boolean;
};

export function MailSelect({ label, value, options, onChange, id, disabled, describedBy,
  className, placeholder, searchScope }: Props) {
  const listId = useId();
  const root = useRef<HTMLSpanElement>(null);
  const trigger = useRef<HTMLButtonElement>(null);
  const picker = useRef<HTMLSpanElement>(null);
  const prefix = useRef({ text: '', time: 0 });
  const [open, setOpen] = useState(false);
  const [active, setActive] = useState(-1);
  const selected = options.findIndex((option) => String(option.value) === String(value));
  const enabled = options.flatMap((option, index) => option.disabled ? [] : [index]);
  const showing = open && !disabled && enabled.length > 0;
  const optionId = (index: number) => `${listId}-${index}`;

  function close() {
    setOpen(false);
    prefix.current = { text: '', time: 0 };
  }

  function choose(index: number) {
    if (!enabled.includes(index) || trigger.current?.matches(':disabled')) return;
    close();
    if (index !== selected) onChange(String(options[index].value));
  }

  useLayoutEffect(() => {
    const button = trigger.current;
    const menu = picker.current;
    if (!showing || !button || !menu) return;

    const position = () => {
      if (!button.getClientRects().length || button.matches(':disabled')) {
        close();
        return;
      }
      const rect = button.getBoundingClientRect();
      const width = Math.min(Math.max(rect.width, 200), document.documentElement.clientWidth - 16);
      const left = getComputedStyle(button).direction === 'rtl' ? rect.right - width : rect.left;
      const below = window.innerHeight - rect.bottom - 12;
      const above = rect.top - 12;
      const upwards = below < Math.min(menu.scrollHeight, 280) && above > below;
      menu.style.inlineSize = `${width}px`;
      menu.style.left = `${Math.max(8, Math.min(left, document.documentElement.clientWidth - width - 8))}px`;
      menu.style.maxBlockSize = `${Math.max(0, Math.min(280, upwards ? above : below))}px`;
      menu.style.top = upwards ? 'auto' : `${rect.bottom + 4}px`;
      menu.style.bottom = upwards ? `${window.innerHeight - rect.top + 4}px` : 'auto';
    };

    menu.showPopover?.();
    position();
    window.addEventListener('resize', position);
    window.addEventListener('scroll', position, true);
    return () => {
      menu.hidePopover?.();
      window.removeEventListener('resize', position);
      window.removeEventListener('scroll', position, true);
    };
  }, [showing]);

  useLayoutEffect(() => {
    const menu = picker.current;
    const option = showing && active >= 0 ? document.getElementById(optionId(active)) : null;
    if (!menu || !option) return;
    const viewport = menu.getBoundingClientRect();
    const row = option.getBoundingClientRect();
    if (row.top < viewport.top) menu.scrollTop += row.top - viewport.top;
    else if (row.bottom > viewport.bottom) menu.scrollTop += row.bottom - viewport.bottom;
  }, [active, listId, showing]);

  useEffect(() => {
    if (!showing) {
      if (open) close();
      return;
    }
    function dismiss(event: Event) {
      if (event.target instanceof Node && !root.current?.contains(event.target)) close();
    }
    document.addEventListener('pointerdown', dismiss, true);
    document.addEventListener('focusin', dismiss, true);
    return () => {
      document.removeEventListener('pointerdown', dismiss, true);
      document.removeEventListener('focusin', dismiss, true);
    };
  }, [open, showing]);

  function handleKeys(event: KeyboardEvent<HTMLButtonElement>) {
    if (!enabled.length) return;
    if (showing && event.key === 'Escape') {
      event.preventDefault();
      event.stopPropagation();
      close();
      return;
    }
    if (event.key === 'Tab') {
      close();
      return;
    }
    if (['Enter', ' '].includes(event.key)) {
      event.preventDefault();
      if (showing) choose(active);
      else {
        setActive(enabled.includes(selected) ? selected : enabled[0]);
        setOpen(true);
      }
      return;
    }
    if (['ArrowDown', 'ArrowUp', 'Home', 'End'].includes(event.key)) {
      event.preventDefault();
      const index = enabled.indexOf(showing ? active : selected);
      const next = event.key === 'Home' ? enabled[0] : event.key === 'End' ? enabled.at(-1)!
        : !showing && index >= 0 ? enabled[index]
        : event.key === 'ArrowDown' ? enabled[Math.min(index + 1, enabled.length - 1)]
        : index < 0 ? enabled.at(-1)! : enabled[Math.max(0, index - 1)];
      setActive(next);
      setOpen(true);
      return;
    }
    if (event.key.length === 1 && !event.altKey && !event.ctrlKey && !event.metaKey && !event.nativeEvent.isComposing) {
      const now = Date.now();
      const key = foldMailSearch(event.key);
      const previous = now - prefix.current.time < 650 ? prefix.current.text : '';
      const query = previous === key ? key : previous + key;
      prefix.current = { text: query, time: now };
      const start = enabled.indexOf(showing ? active : selected) + (query.length === 1 ? 1 : 0);
      const match = [...enabled.slice(Math.max(start, 0)), ...enabled.slice(0, Math.max(start, 0))]
        .find((index) => foldMailSearch(options[index].label).startsWith(query));
      if (match !== undefined) {
        event.preventDefault();
        setActive(match);
        setOpen(true);
      }
    }
  }

  const groups = new Map<string | undefined, number[]>();
  options.forEach((option, index) => {
    const group = groups.get(option.group) ?? [];
    group.push(index);
    groups.set(option.group, group);
  });

  function renderOption(index: number) {
    const option = options[index];
    return <span key={index} id={optionId(index)} role="option" lang={option.lang}
      aria-disabled={option.disabled || undefined} aria-selected={index === selected}
      data-active={index === active || undefined} className="mail-select-option"
      onMouseDown={(event) => event.preventDefault()} onClick={(event) => {
        event.preventDefault();
        choose(index);
      }}>{option.label}</span>;
  }

  return <span ref={root} className={['mail-select', className].filter(Boolean).join(' ')}
    data-scope={searchScope ? value : undefined}>
    <button ref={trigger} id={id} type="button" className="mail-select-trigger" role="combobox"
      aria-label={label} title={searchScope ? `${label} - ${options[selected]?.label ?? ''}` : undefined} aria-describedby={describedBy} aria-expanded={showing} aria-controls={listId}
      aria-activedescendant={showing && active >= 0 ? optionId(active) : undefined}
      disabled={disabled || !enabled.length} onKeyDown={handleKeys} onClick={(event) => {
        event.currentTarget.focus({ preventScroll: true });
        if (showing) close();
        else {
          setActive(enabled.includes(selected) ? selected : enabled[0]);
          setOpen(true);
        }
      }}>
      {searchScope && <MailIcon name="sliders" />}
      <span className="mail-select-value" lang={options[selected]?.lang}>{options[selected]?.label ?? placeholder ?? label}</span>
      <MailIcon name="chevron" />
    </button>
    <span ref={picker} id={listId} className="mail-select-picker" role="listbox" aria-label={label}
      hidden={!showing} popover="manual">
      {showing && Array.from(groups, ([group, indices]) => group === undefined
        ? indices.map(renderOption)
        : <span key={group} className="mail-select-group" role="group" aria-label={group}>
          <span className="mail-select-group-label" aria-hidden="true">{group}</span>
          {indices.map(renderOption)}
        </span>)}
    </span>
  </span>;
}
