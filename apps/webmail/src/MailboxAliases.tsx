import { MailSelect } from './MailSelect';
import { useId, useRef, useState } from 'react';
import { type MailApi, type Mailbox } from './api';
import { dialogBackdrop } from './dialogBackdrop';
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
            <label>{m.mailDomain()}<MailSelect label={m.mailDomain()} value={domain} onChange={setDomain}
              options={domains.map((name) => ({ value: name, label: name }))} /></label>
          </div>
          {preview && <p className="mail-address">{m.aliasPreview({ address: preview })}</p>}
          <button type="submit">{m.addAlias()}</button>
        </fieldset>
      </form>}
  </>;
}

export function RemoveMailboxAlias({ address, busy, remove, onRemoved }: {
  address: string; busy: boolean;
  remove: (address: string) => Promise<boolean>; onRemoved: () => void;
}) {
  const title = useId();
  const details = useId();
  const [confirm, setConfirm] = useState(false);
  return <>
    <button type="button" disabled={busy} aria-label={m.removeAliasNamed({ address })}
      onClick={() => setConfirm(true)}>{m.removeAlias()}</button>
    {confirm && <dialog {...dialogBackdrop} className="panel mail-confirmation"
      aria-labelledby={title} aria-describedby={details}
      ref={(dialog) => { if (dialog && !dialog.open) dialog.showModal(); }}
      onClose={async (event) => {
        const removeConfirmed = event.currentTarget.returnValue === 'remove';
        setConfirm(false);
        if (removeConfirmed && await remove(address)) requestAnimationFrame(onRemoved);
      }}>
      <form method="dialog">
        <h3 id={title}>{m.removeAliasNamed({ address })}</h3>
        <p id={details}>{m.removeAliasHelp()}</p>
        <div className="actions">
          <button autoFocus type="submit">{m.cancel()}</button>
          <button type="submit" value="remove">{m.removeAlias()}</button>
        </div>
      </form>
    </dialog>}
  </>;
}

export function MailboxAliases({ api, mailbox, change }: {
  api: MailApi; mailbox: Mailbox; change: () => Promise<void>;
}) {
  const title = useId();
  const [busy, setBusy] = useState(false);
  const [error, clearError, reportError] = useNotice();
  const [saved, setSaved] = useState(false);
  const sectionHeading = useRef<HTMLHeadingElement>(null);

  async function apply(action: 'alias_add' | 'alias_remove', address: string) {
    setBusy(true);
    clearError();
    setSaved(false);
    try {
      await api.call(action, { mailboxId: mailbox.id, address });
      await change();
      setSaved(true);
      return true;
    } catch (reason) {
      reportError(reason);
      if (action === 'alias_remove') await change().catch(() => undefined);
      return false;
    } finally { setBusy(false); }
  }

  return <section className="settings-content mailbox-addresses" aria-labelledby={title} aria-busy={busy}>
    <h2 id={title} tabIndex={-1} ref={sectionHeading}>{m.mailboxesAndAliases()}</h2>
    <p className="help">{m.memberAliasHelp()}</p>
    <ul className="settings-list">
      <li><div className="mail-address"><strong>{mailbox.address}</strong><span>{m.primaryMailboxAddress()}</span></div></li>
      {mailbox.aliases.map((address) => <li key={address}><div className="mail-address">
        <strong>{address}</strong><span>{m.mailboxAlias()}</span>
      </div>
        <RemoveMailboxAlias address={address} busy={busy} remove={(email) => apply('alias_remove', email)}
          onRemoved={() => sectionHeading.current?.focus()} />
      </li>)}
    </ul>
    {error && <p className="error" role="alert">{error}</p>}
    {saved && <p role="status">{m.settingsSaved()}</p>}
    <AddMailboxAlias domains={mailbox.aliasDomains ?? []} count={mailbox.aliases.length}
      limit={mailbox.aliasLimit} busy={busy} add={(address) => apply('alias_add', address)} />
  </section>;
}
