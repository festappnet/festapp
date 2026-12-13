import { useEffect, useId, useRef, useState, type KeyboardEvent, type ReactNode } from 'react';
import type { MailApi, RecipientSuggestion, RecipientUnitRole } from './api';
import { m } from './paraglide/messages.js';
import { parseRecipients, validRecipient, type RecipientIssue } from './recipients';

const messages = { invalid: m.recipientInvalid, duplicate: m.recipientDuplicate, limit: m.recipientLimit };
const unitRoles: Record<RecipientUnitRole, () => string> = {
  manager: m.recipientUnitManager, editor: m.recipientUnitEditor, viewer: m.recipientUnitViewer, member: m.recipientUnitMember,
};

export function RecipientInput({ label, labelAction, value, query, changeQuery, commit, remove, issue, api, mailboxId, recipients, bindInput }: {
  label: string; labelAction?: ReactNode; value: string[]; query: string; changeQuery: (value: string) => void;
  commit: (value: string) => boolean; remove: (index: number) => void; issue?: RecipientIssue;
  api: MailApi; mailboxId: string; recipients: string[]; bindInput: (element: HTMLInputElement | null) => void;
}) {
  const id = useId();
  const input = useRef<HTMLInputElement>(null);
  const lastChip = useRef<HTMLButtonElement>(null);
  const [names, setNames] = useState<Record<string, string>>({});
  const [active, setActive] = useState(false);
  const [highlight, setHighlight] = useState(-1);
  const [result, setResult] = useState<{ api: MailApi; mailboxId: string; query: string; options: RecipientSuggestion[] }>();
  const search = active ? query.trim().toLowerCase() : '';
  const selected = new Set(recipients.map((address) => address.toLowerCase()));
  const options = search && result?.query === search && result.mailboxId === mailboxId && result.api === api
    ? result.options.filter((option) => validRecipient(option.email) && !selected.has(option.email.toLowerCase())) : [];
  const open = options.length > 0;

  useEffect(() => {
    if (search.length < 2 || search.length > 80) return;
    const controller = new AbortController();
    const timer = window.setTimeout(() => {
      void api.call<RecipientSuggestion[]>('recipient_suggestions', { mailboxId, query: search }, controller.signal)
        .then((options) => { if (!controller.signal.aborted) setResult({ api, mailboxId, query: search, options }); })
        .catch(() => undefined);
    }, 200);
    return () => { controller.abort(); window.clearTimeout(timer); };
  }, [api, mailboxId, search]);

  useEffect(() => {
    if (open && highlight >= 0) document.getElementById(`${id}-${highlight}`)?.scrollIntoView({ block: 'nearest' });
  }, [open, highlight, id]);

  function choose(option: RecipientSuggestion) {
    if (!commit(option.email)) return;
    if (option.name) setNames((current) => ({ ...current, [option.email]: option.name! }));
    setHighlight(-1);
    input.current?.focus();
  }

  function removeChip(index: number) {
    remove(index);
    input.current?.focus();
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
      else if (query.trim()) commit(query);
    }
    if ((event.key === ',' || event.key === ';' || event.key === ' ') && parseRecipients(query)) {
      event.preventDefault();
      commit(query);
    }
    if (event.key === 'Backspace' && !query && value.length) {
      event.preventDefault();
      lastChip.current?.focus();
    }
  }

  return <div className="recipient-field">
    <div className="recipient-label"><label htmlFor={id}>{label}</label>{labelAction}</div>
    <div className="recipient-control">
      {value.map((email, index) => {
        const name = names[email.toLowerCase()];
        return <span className="recipient-chip" key={`${email}-${index}`}>
          <span>{name && <strong>{name}</strong>}<small>{email}</small></span>
          <button type="button" ref={index === value.length - 1 ? lastChip : undefined}
            aria-label={m.removeRecipient({ email })} onClick={() => removeChip(index)}
            onKeyDown={(event) => {
              if (event.key === 'Backspace' || event.key === 'Delete') { event.preventDefault(); removeChip(index); }
            }}>×</button>
        </span>;
      })}
      <input ref={(element) => { input.current = element; bindInput(element); }} id={id} role="combobox" inputMode="email" autoComplete="off"
        aria-autocomplete="list" aria-expanded={open} aria-controls={open ? `${id}-suggestions` : undefined}
        aria-activedescendant={open && options[highlight] ? `${id}-${highlight}` : undefined}
        aria-invalid={Boolean(issue)} aria-describedby={issue ? `${id}-issue` : undefined} value={query}
        onFocus={() => setActive(true)}
        onBlur={() => {
          setActive(false); setHighlight(-1); setResult(undefined);
          if (query.trim()) commit(query);
        }}
        onPaste={(event) => {
          const pasted = event.clipboardData.getData('text');
          if (!parseRecipients(pasted)) return;
          const field = event.currentTarget;
          const before = query.slice(0, field.selectionStart ?? query.length);
          const after = query.slice(field.selectionEnd ?? query.length);
          const next = before + pasted + after;
          if ((before && !/[,;\s]$/.test(before)) || (after && !/^[,;\s]/.test(after)) || !parseRecipients(next)) return;
          event.preventDefault();
          changeQuery(next);
          commit(next);
        }}
        onChange={(event) => {
          const text = event.currentTarget.value;
          setHighlight(-1); setActive(true);
          changeQuery(text);
          if (!('isComposing' in event.nativeEvent && event.nativeEvent.isComposing) && /[,;\s]$/.test(text) && parseRecipients(text)) commit(text);
        }} onKeyDown={keyDown} />
      {query && <button className="quiet clear-recipient" type="button" aria-label={m.clearRecipientInput({ field: label })}
        onPointerDown={(event) => event.preventDefault()} onClick={() => { changeQuery(''); setHighlight(-1); input.current?.focus(); }}>×</button>}
    </div>
    {issue && <small id={`${id}-issue`} className="recipient-issue" role="alert">{messages[issue]()}</small>}
    {open && <ul id={`${id}-suggestions`} className="recipient-suggestions" role="listbox" aria-label={m.recipientSuggestions()}>
      {options.map((option, index) => <li key={option.email} id={`${id}-${index}`} role="option"
        aria-selected={highlight === index} onPointerDown={(event) => event.preventDefault()} onClick={() => choose(option)}>
        <span><strong>{option.name || option.email}</strong>{option.name && <small>{option.email}</small>}
          {(option.organizationAdmin || option.units?.length) ? <span className="recipient-roles">
            {option.organizationAdmin && <small className="recipient-admin-role">{m.recipientOrganizationAdmin()}</small>}
            {option.units?.map(({ title, role }, position) => <small key={`${title}-${role}-${position}`}>
              {m.recipientUnitRole({ unit: title, role: unitRoles[role]() })}
            </small>)}
          </span> : null}
        </span>
        <small>{option.source === 'participant' ? m.recipientFromParticipants() : m.recipientFromHistory()}</small>
      </li>)}
    </ul>}
  </div>;
}
