import { useId, useRef, useState } from 'react';
import { type MailApi, type Mailbox } from './api';
import { useNotice } from './notice';
import { m } from './paraglide/messages.js';

export function AddMailboxAlias({ domains, count, limit, busy, add }: {
  domains: string[]; count: number; limit?: number; busy: boolean;
  add: (address: string) => Promise<boolean>;
}) {
  const [local, setLocal] = useState('');
  const [selectedDomain, setDomain] = useState('');
  const input = useRef<HTMLInputElement>(null);
  const limitNotice = useRef<HTMLParagraphElement>(null);
  const domain = domains.includes(selectedDomain) ? selectedDomain : domains[0];
  const preview = local.trim() && domain ? `${local.trim().toLowerCase()}@${domain}` : '';
  const limited = limit !== undefined && count >= limit;

  return <>
    {limit !== undefined && <p className="help">{m.mailboxAliasCount({ count, limit })}</p>}
    {limited ? <p ref={limitNotice} tabIndex={-1}>{m.mailboxAliasLimitReached()}</p>
      : !domain ? <p>{m.noAliasDomains()}</p>
      : <form onSubmit={async (event) => {
        event.preventDefault();
        if (preview && await add(preview)) {
          setLocal('');
          requestAnimationFrame(() => (input.current ?? limitNotice.current)?.focus());
        }
      }}>
        <fieldset disabled={busy}><legend>{m.addAlias()}</legend>
          <div className="actions">
            <label>{m.aliasLocalPart()}<input ref={input} value={local} onChange={(event) => setLocal(event.currentTarget.value)}
              autoCapitalize="none" spellCheck={false} maxLength={64} required /></label>
            <label>{m.mailDomain()}<select value={domain} onChange={(event) => setDomain(event.currentTarget.value)}>
              {domains.map((name) => <option key={name}>{name}</option>)}
            </select></label>
          </div>
          {preview && <p className="mail-address">{m.aliasPreview({ address: preview })}</p>}
          <button type="submit">{m.addAlias()}</button>
        </fieldset>
      </form>}
  </>;
}

export function MailboxAliases({ api, mailbox, change }: {
  api: MailApi; mailbox: Mailbox; change: () => Promise<void>;
}) {
  const title = useId();
  const [busy, setBusy] = useState(false);
  const [error, clearError, reportError] = useNotice();
  const [saved, setSaved] = useState(false);

  async function add(address: string) {
    setBusy(true);
    clearError();
    setSaved(false);
    try {
      await api.call('alias_add', { mailboxId: mailbox.id, address });
      await change();
      setSaved(true);
      return true;
    } catch (reason) {
      reportError(reason);
      return false;
    } finally { setBusy(false); }
  }

  return <section className="settings-content mailbox-addresses" aria-labelledby={title} aria-busy={busy}>
    <h2 id={title}>{m.mailboxesAndAliases()}</h2>
    <p className="help">{m.memberAliasHelp()}</p>
    <ul className="settings-list">
      <li><div className="mail-address"><strong>{mailbox.address}</strong><span>{m.primaryMailboxAddress()}</span></div></li>
      {mailbox.aliases.map((address) => <li key={address}><div className="mail-address">
        <strong>{address}</strong><span>{m.mailboxAlias()}</span>
      </div></li>)}
    </ul>
    {error && <p className="error" role="alert">{error}</p>}
    {saved && <p role="status">{m.settingsSaved()}</p>}
    <AddMailboxAlias domains={mailbox.aliasDomains ?? []} count={mailbox.aliases.length}
      limit={mailbox.aliasLimit} busy={busy} add={add} />
  </section>;
}
