import { useEffect, useId, useRef, useState, type KeyboardEvent } from 'react';
import { addresses, type MailApi, type RecipientSuggestion } from './api';
import { m } from './paraglide/messages.js';

function tokenAt(value: string, caret: number) {
  const start = value.slice(0, caret).match(/[^\s,;]*$/)?.index ?? caret;
  const end = caret + (value.slice(caret).match(/^[^\s,;]*/)?.[0].length ?? 0);
  return { start, end, query: value.slice(start, end).toLowerCase() };
}

export function RecipientInput({ label, value, change, api, mailboxId, recipients }: {
  label: string; value: string; change: (value: string) => void; api: MailApi; mailboxId: string; recipients: string[];
}) {
  const id = useId();
  const input = useRef<HTMLInputElement>(null);
  const restoreCaret = useRef<number | null>(null);
  const [caret, setCaret] = useState(value.length);
  const [active, setActive] = useState(false);
  const [highlight, setHighlight] = useState(-1);
  const [result, setResult] = useState<{ api: MailApi; mailboxId: string; query: string; options: RecipientSuggestion[] }>();
  const token = tokenAt(value, Math.min(value.length, caret));
  const query = active ? token.query : '';
  const selected = new Set([...recipients, ...addresses(value.slice(0, token.start) + ' ' + value.slice(token.end))]
    .map((address) => address.toLowerCase()));
  const options = query && result?.query === query && result.mailboxId === mailboxId && result.api === api
    ? result.options.filter((option) => !selected.has(option.email)) : [];
  const open = options.length > 0;

  useEffect(() => {
    if (query.length < 2 || query.length > 80) return;
    const controller = new AbortController();
    const timer = window.setTimeout(() => {
      void api.call<RecipientSuggestion[]>('recipient_suggestions', { mailboxId, query }, controller.signal)
        .then((options) => { if (!controller.signal.aborted) setResult({ api, mailboxId, query, options }); })
        .catch(() => undefined);
    }, 200);
    return () => { controller.abort(); window.clearTimeout(timer); };
  }, [api, mailboxId, query]);

  useEffect(() => {
    if (restoreCaret.current === null) return;
    input.current?.setSelectionRange(restoreCaret.current, restoreCaret.current);
    restoreCaret.current = null;
  }, [value]);

  useEffect(() => {
    if (open && highlight >= 0) document.getElementById(`${id}-${highlight}`)?.scrollIntoView({ block: 'nearest' });
  }, [open, highlight, id]);

  function choose(option: RecipientSuggestion) {
    const suffix = value.slice(token.end);
    const trailingSeparator = !suffix || !/^[,;\s]/.test(suffix) ? ', ' : '';
    const next = value.slice(0, token.start) + option.email + trailingSeparator + suffix;
    const nextCaret = token.start + option.email.length + trailingSeparator.length;
    restoreCaret.current = nextCaret;
    setCaret(nextCaret);
    setHighlight(-1);
    setActive(false);
    change(next);
  }

  function keyDown(event: KeyboardEvent<HTMLInputElement>) {
    if (event.nativeEvent.isComposing) return;
    if (event.key === 'Escape' && open) {
      event.preventDefault();
      event.stopPropagation();
      setActive(false);
    }
    if (open && (event.key === 'ArrowDown' || event.key === 'ArrowUp')) {
      event.preventDefault();
      const direction = event.key === 'ArrowDown' ? 1 : -1;
      setHighlight(highlight < 0 && direction < 0 ? options.length - 1 : (highlight + direction + options.length) % options.length);
    }
    if (event.key === 'Enter') {
      event.preventDefault();
      if (open && options[highlight]) choose(options[highlight]);
    }
  }

  return <div className="recipient-field">
    <label htmlFor={id}>{label}<input ref={input} id={id} role="combobox" inputMode="email" autoComplete="off"
      aria-autocomplete="list" aria-expanded={open} aria-controls={open ? `${id}-suggestions` : undefined}
      aria-activedescendant={open && options[highlight] ? `${id}-${highlight}` : undefined} value={value}
      onFocus={(event) => { setCaret(event.currentTarget.selectionStart ?? value.length); setActive(true); }}
      onBlur={() => { setActive(false); setHighlight(-1); setResult(undefined); }}
      onSelect={(event) => setCaret(event.currentTarget.selectionStart ?? value.length)}
      onChange={(event) => {
        setCaret(event.currentTarget.selectionStart ?? event.currentTarget.value.length);
        setHighlight(-1); setActive(true); change(event.currentTarget.value);
      }} onKeyDown={keyDown} /></label>
    {open && <ul id={`${id}-suggestions`} className="recipient-suggestions" role="listbox" aria-label={m.recipientSuggestions()}>
      {options.map((option, index) => <li key={option.email} id={`${id}-${index}`} role="option"
        aria-selected={highlight === index} onPointerDown={(event) => event.preventDefault()} onClick={() => choose(option)}>
        <span><strong>{option.name || option.email}</strong>{option.name && <small>{option.email}</small>}</span>
        <small>{option.source === 'participant' ? m.recipientFromParticipants() : m.recipientFromHistory()}</small>
      </li>)}
    </ul>}
  </div>;
}
