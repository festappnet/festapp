import { useNotice } from './notice';
import { m } from './paraglide/messages.js';
import { useEffect, useId, useState, useRef } from 'react';
import { addresses, type AdminData, type MailApi, type Mailbox, type LoginOrganization, type Organization } from './api';
import { UserMailboxes } from './UserMailboxes';
import { MailboxTransportInfo } from './MailboxTransportInfo';
import { SettingsNav } from './SettingsNav';
import { exportRpc } from './exportApi';
import { AppVersion } from './AppVersion';
import { dialogBackdrop } from './dialogBackdrop';

export function Admin({ api, organization, userId, change, noticeTenant, noticeSender }: {
  api: MailApi; organization: Organization; userId: string; change: () => Promise<void>;
  noticeTenant?: LoginOrganization; noticeSender?: Mailbox;
}) {
  const [data, setData] = useState<AdminData | null>(null);
  const [error, setError, reportError] = useNotice();
  const [busy, setBusy] = useState(false);
  const [domain, setDomain] = useState('');
  const [quota, setQuota] = useState(String((organization.mailboxQuotaBytes ?? 1073741824) / 1048576));
  const [retention, setRetention] = useState(String(organization.trashRetentionDays ?? 30));
  const [ageHours, setAgeHours] = useState(String(organization.digestAgeHours ?? ''));
  const [intervalHours, setIntervalHours] = useState(String(organization.digestIntervalHours ?? ''));
  const [historyCutoff, setHistoryCutoff] = useState(() => organization.historyCutoff
    ? new Date(organization.historyCutoff).toISOString().slice(0, 16) : '');
  type Section = 'boxes' | 'people' | 'service';
  const [section, setSection] = useState<Section>(organization.enabled ? 'boxes' : 'service');
  const [saved, setSaved] = useState(false);
  const [creating, setCreating] = useState(false);
  const [search, setSearch] = useState('');
  const [peopleOpened, setPeopleOpened] = useState(false);
  const [directoryRequest, setDirectoryRequest] = useState(0);
  const editor = useRef<HTMLHeadingElement>(null);
  const [editingId, setEditing] = useState<string>();
  const editing = data?.mailboxes.find(({ id }) => id === editingId);
  const editorTrigger = useRef<HTMLButtonElement | null>(null);
  const editorHeading = useId();
  const [name, setName] = useState('');
  const [address, setAddress] = useState('');
  const [aliases, setAliases] = useState('');

  async function refresh() { setData(await api.call<AdminData>('admin', { organization: organization.id })); }
  useEffect(() => { void refresh().catch((reason) => reportError(reason)); }, [api, organization.id]);
  async function apply(action: string, values: object) {
    setBusy(true);
    setSaved(false);
    setError();
    try {
      await api.call(action, { organization: organization.id, ...values });
      await Promise.all([change(), refresh()]);
      setSaved(true);
      return true;
    } catch (reason) { reportError(reason); return false; }
    finally { setBusy(false); }
  }

  const inactiveDomains = new Set(data?.domains.filter(({ receive, send }) => !receive && !send).map(({ domain }) => domain));

  const boxes = data?.mailboxes.filter((row) => [row.name, row.address, ...row.aliases]
    .some((value) => value.toLocaleLowerCase().includes(search.trim().toLocaleLowerCase())));
  const active = !organization.enabled && section === 'people' ? 'service' : section;
  const sections: [Section, string][] = [['boxes', m.mailBoxesNav()]];
  if (organization.enabled) sections.push(['people', m.mailPeople()]);
  sections.push(['service', m.mailOrgNav()]);
  function navigate(next: Section) {
    setSection(next);
    if (next === 'people') setPeopleOpened(true);
    setSaved(false);
    if (data) setError();
  }
  function openBox(trigger: HTMLButtonElement, row?: AdminData['mailboxes'][number]) {
    setSaved(false);
    setError();
    setCreating(!row);
    editorTrigger.current = trigger;
    setEditing(row?.id);
    setName(row?.name ?? '');
    setAddress(row?.address ?? '');
    setAliases(row?.aliases.join(', ') ?? '');
  }
  useEffect(() => { editor.current?.focus(); }, [active, editingId, creating]);
  function closeBox() {
    setEditing(undefined);
    setCreating(false);
    requestAnimationFrame(() => editorTrigger.current?.focus());
  }
  const sender = noticeTenant?.mailboxNoticeSender ?? noticeSender?.sendAs[0];

  return <section className="panel settings admin-settings" aria-label={m.organizationAdmin()}>
    <SettingsNav title={m.mailAdmin()} context={organization.name} sections={sections} value={active}
      select={navigate} disabled={busy} />
    {error && <div className="error settings-status" role="alert">{error}
      {!data && <button type="button" onClick={() => { setError(); void refresh().catch(reportError); }}>{m.reloadSettings()}</button>}
    </div>}
    {saved && <p className="settings-status" role="status">{m.settingsSaved()}</p>}
    {!data && !error && <p className="settings-content" role="status">{m.loading()}</p>}
    {active === 'service' && data && <section className="settings-content mail-service" aria-label={m.mailOrgNav()}>
    <p className="help">{m.mailOrgHelp()}</p>
    <fieldset disabled={busy}><legend>{m.availability()}</legend>
      <label className="check"><input type="checkbox" checked={organization.enabled} onChange={(event) => void apply('configure', { enabled: event.target.checked })} />{m.enableMail()}</label>
      <label className="check"><input type="checkbox" checked={organization.receive} onChange={(event) => void apply('configure', { receive: event.target.checked })} />{m.receiveMail()}</label>
      <label className="check"><input type="checkbox" checked={Boolean(organization.mobileIos)} onChange={(event) => void apply('configure', { mobileIos: event.target.checked })} />{m.enableIos()}</label>
      <label className="check"><input type="checkbox" checked={Boolean(organization.mobileAndroid)} onChange={(event) => void apply('configure', { mobileAndroid: event.target.checked })} />{m.enableAndroid()}</label>
    </fieldset>
    <fieldset disabled={busy}><legend>{m.signatureOrganization()}</legend>
      <label>{m.signatureTemplate()}
        <select value={organization.signatureTemplate ?? 'off'} onChange={(event) => {
          void apply('configure', { signatureTemplate: event.currentTarget.value });
        }}>
          <option value="off">{m.signatureTemplateOff()}</option>
          <option value="classic">{m.signatureTemplateClassic()}</option>
          <option value="portrait">{m.signatureTemplatePortrait()}</option>
        </select>
      </label>
      <p className="help">{m.signatureTemplateHelp()}</p>
    </fieldset>
    {organization.digestAgeHours != null && organization.digestIntervalHours != null &&
      <section><h2>{m.mailDigest()}</h2>
      <form className="actions" onSubmit={(event) => {
        event.preventDefault();
        void apply('configure', { digestAgeHours: Number(ageHours), digestIntervalHours: Number(intervalHours) });
      }}>
        <label>{m.digestAge()}<input type="number" min="24" max="168" step="1" value={ageHours} onChange={(event) => setAgeHours(event.target.value)} required /></label>
        <label>{m.digestInterval()}<input type="number" min="24" max="168" step="1" value={intervalHours} onChange={(event) => setIntervalHours(event.target.value)} required /></label>
        <button disabled={busy}>{m.saveDigest()}</button>
      </form></section>}
    <section><h2>{m.storageLimits()}</h2>
    <form className="actions" onSubmit={(event) => { event.preventDefault(); void apply('configure', { mailboxQuotaBytes: Number(quota) * 1048576, trashRetentionDays: Number(retention) }); }}>
      <label>{m.mailboxQuota()}<input inputMode="numeric" type="number" min="1" max="1048576" step="1" value={quota} onChange={(event) => setQuota(event.target.value)} required /></label>
      <label>{m.trashRetention()}<input inputMode="numeric" type="number" min="1" max="3650" step="1" value={retention} onChange={(event) => setRetention(event.target.value)} required /></label>
      <button disabled={busy}>{m.saveLimits()}</button>
    </form></section>
    <section><h2>{m.mailHistory()}</h2>
    <form className="actions" onSubmit={(event) => {
      event.preventDefault();
      void apply('configure', { historyCutoff: historyCutoff ? new Date(historyCutoff + 'Z').toISOString() : null });
    }}>
      <label>{m.historyCutoffUtc()}<input type="datetime-local" value={historyCutoff} onChange={(event) => setHistoryCutoff(event.target.value)} /></label>
      <button disabled={busy}>{m.saveHistoryCutoff()}</button>
    </form></section>
    {sender && <section><h2>{m.noticeFrom()}</h2><p>{sender}</p></section>}
    <section><h2>{m.domains()}</h2>
    <p className="help">{m.domainsHelp()}</p>
    <ul className="settings-list">{data?.domains.map((row) => <li key={row.domain}><strong>{row.domain}</strong><span>{row.receive ? m.receiveVerified() : m.receivePending()} · {row.send ? m.sendVerified() : m.sendPending()}</span></li>)}</ul>
    <form className="actions" onSubmit={(event) => { event.preventDefault(); void apply('domain', { domain }).then((ok) => { if (ok) setDomain(''); }); }}>
      <label>{m.mailDomain()}<input value={domain} onChange={(event) => setDomain(event.target.value)} placeholder={m.exampleDomain()} required /></label><button disabled={busy}>{m.addDomain()}</button>
    </form>
    </section></section>}
    {active === 'boxes' && data && <section className="settings-content" aria-label={m.mailboxesAndAliases()}>
    {!editing && !creating ? <>
      <div className="settings-tools">
        <label>{m.searchMailboxes()}<input type="search" value={search} onChange={(event) => setSearch(event.target.value)} /></label>
        <button className="primary" type="button" onClick={(event) => openBox(event.currentTarget)}>{m.createMailbox()}</button>
      </div>
      <p className="help">{m.mailboxSetupHelp()}</p>
      {saved && organization.enabled && <button className="next-action" type="button" onClick={() => {
        setDirectoryRequest((request) => request + 1);
        navigate('people');
      }}>{m.mailboxAccessSetup()}</button>}
      {!boxes?.length && <p>{search ? m.noMailboxesMatch() : m.addMailboxFirst()}</p>}
      <ul className="settings-list">{boxes?.map((row) => <li key={row.id}><div>
      <div className="mailbox-name-with-info"><strong>{row.name}</strong>
        {[row.address, ...row.aliases].every((address) => address && inactiveDomains.has(address.split('@')[1])) && <MailboxTransportInfo />}
      </div>
      <span>{row.address}</span>{row.aliases.length > 0 && <p className="help">{m.aliases()} · {row.aliases.join(', ')}</p>}
      <p className="help">{m.mailboxAccessCount({ count: row.members.length })}</p>
    </div><button type="button" aria-label={m.editMailboxNamed({ name: row.name })} onClick={(event) => openBox(event.currentTarget, row)}>{m.edit()}</button></li>)}</ul>
    </> : <section aria-labelledby={editorHeading}>
      <h2 id={editorHeading} ref={editor} tabIndex={-1}>{editing ? m.editMailbox() : m.createMailbox()}</h2>
      <form onSubmit={async (event) => {
        event.preventDefault();
        const fields = editing ? { id: editing.id, address: editing.address, aliases: editing.aliases }
          : { address, aliases: addresses(aliases) };
        if (await apply('mailbox', { name, ...fields })) { closeBox(); setSearch(''); }
        else if (editing) await refresh().catch(reportError);
      }}>
        <label>{m.mailboxName()}<input value={name} onChange={(event) => setName(event.target.value)} required /></label>
        {!editing && <>
          <label>{m.address()}<input type="email" value={address} onChange={(event) => setAddress(event.target.value)} required /></label>
          <label>{m.aliases()}<input value={aliases} onChange={(event) => setAliases(event.target.value)} /><span className="help">{m.aliasesHelp()}</span></label>
        </>}
        <div className="actions"><button className="primary" disabled={busy}>{editing ? m.saveMailbox() : m.createMailbox()}</button>
          <button type="button" disabled={busy} onClick={() => { closeBox(); setError(); }}>{m.cancel()}</button></div>
      </form>
      {editing && <MailboxAddresses key={editing.id} mailbox={editing} domains={data.domains} busy={busy} apply={apply}
        refresh={() => { void refresh().catch(reportError); }} />}
      {editing && editing.members.some(member => member.userId !== userId) && <MailboxExportAccess key={"export-" + editing.id}
        api={api} organization={organization.id} row={editing} actor={userId} />}
    </section>}
    </section>}
    {peopleOpened && organization.enabled && data && <div hidden={active !== 'people'}>
      <UserMailboxes api={api} organization={organization.id} userId={userId} mailboxes={data.mailboxes} directoryRequest={directoryRequest}
        noticeTenant={noticeTenant} noticeSender={noticeSender} onSaved={async () => { await Promise.all([change(), refresh()]); }} />
    </div>}
    <AppVersion organization={organization.id} />
  </section>;
}

function MailboxAddresses({ mailbox, domains, busy, apply, refresh }: {
  mailbox: AdminData['mailboxes'][number]; domains: AdminData['domains']; busy: boolean;
  apply: (action: string, values: object) => Promise<boolean>; refresh: () => void;
}) {
  const title = useId();
  const confirmTitle = useId();
  const confirmDetails = useId();
  const [local, setLocal] = useState('');
  const [selectedDomain, setDomain] = useState('');
  const [removing, setRemoving] = useState<string>();
  const sectionHeading = useRef<HTMLHeadingElement>(null);
  const localInput = useRef<HTMLInputElement>(null);
  const available = domains.filter(({ receive }) => receive);
  const domain = available.some((row) => row.domain === selectedDomain) ? selectedDomain : available[0]?.domain;
  const preview = local.trim() && domain ? `${local.trim().toLowerCase()}@${domain}` : '';
  const rows = mailbox.addresses ?? [mailbox.address, ...mailbox.aliases].map((address, index) => {
    const settings = domains.find((row) => row.domain === address.split('@')[1]);
    return { address, primary: index === 0, receive: Boolean(settings?.receive), send: Boolean(settings?.send) };
  });
  return <section className="mailbox-addresses" aria-labelledby={title} aria-busy={busy}>
    <h3 id={title} tabIndex={-1} ref={sectionHeading}>{m.mailboxesAndAliases()}</h3>
    <p className="help">{m.aliasAccessHelp()}</p>
    <ul className="settings-list">{rows.map((row) => <li key={row.address}>
      <div className="mail-address">
        <strong>{row.address}</strong>
        <span>{row.primary ? m.primaryMailboxAddress() : m.mailboxAlias()}</span>
        <span>{row.receive ? m.addressReceiveOn() : m.addressReceiveOff()} · {row.send ? m.addressSendOn() : m.addressSendOff()}</span>
      </div>
      {!row.primary && <button type="button" disabled={busy} aria-label={m.removeAliasNamed({ address: row.address })}
        onClick={() => setRemoving(row.address)}>{m.removeAlias()}</button>}
    </li>)}</ul>
    {domain ? <form onSubmit={async (event) => {
      event.preventDefault();
      if (preview && await apply('alias_add', { mailboxId: mailbox.id, address: preview })) {
        setLocal('');
        requestAnimationFrame(() => localInput.current?.focus());
      }
    }}>
      <fieldset disabled={busy}><legend>{m.addAlias()}</legend>
        <div className="actions">
          <label>{m.aliasLocalPart()}<input ref={localInput} value={local} onChange={(event) => setLocal(event.currentTarget.value)}
            autoCapitalize="none" spellCheck={false} maxLength={64} required /></label>
          <label>{m.mailDomain()}<select value={domain} onChange={(event) => setDomain(event.currentTarget.value)}>
            {available.map((row) => <option key={row.domain}>{row.domain}</option>)}
          </select></label>
        </div>
        {preview && <p className="mail-address">{m.aliasPreview({ address: preview })}</p>}
        <button type="submit">{m.addAlias()}</button>
      </fieldset>
    </form> : <p>{m.noAliasDomains()}</p>}
    {removing && <dialog {...dialogBackdrop} className="panel mail-confirmation"
      aria-labelledby={confirmTitle} aria-describedby={confirmDetails}
      ref={(dialog) => { if (dialog && !dialog.open) dialog.showModal(); }}
      onClose={async (event) => {
        setRemoving(undefined);
        if (event.currentTarget.returnValue === 'remove') {
          if (!await apply('alias_remove', { mailboxId: mailbox.id, address: removing })) refresh();
          requestAnimationFrame(() => sectionHeading.current?.focus());
        }
      }}>
      <form method="dialog">
        <h3 id={confirmTitle}>{m.removeAliasNamed({ address: removing })}</h3>
        <p id={confirmDetails}>{m.removeAliasHelp()}</p>
        <div className="actions">
          <button autoFocus type="submit">{m.cancel()}</button>
          <button type="submit" value="remove">{m.removeAlias()}</button>
        </div>
      </form>
    </dialog>}
  </section>;
}

function MailboxExportAccess({ api, organization, row, actor }: {
  api: MailApi; organization: number; row: AdminData['mailboxes'][number]; actor: string;
}) {
  const [members, setMembers] = useState<string[]>();
  const [busy, setBusy] = useState(false);
  const [error, clearError, report] = useNotice();
  useEffect(() => {
    const controller = new AbortController();
    void exportRpc<string[]>(api, 'access_list', { organization, mailboxId: row.id }, controller.signal)
      .then(setMembers).catch(reason => { if (!controller.signal.aborted) report(reason); });
    return () => controller.abort();
  }, [api, organization, row.id]);
  return <fieldset disabled={busy || !members}><legend>{m.mailExportAccess()}</legend>
    <p className="help">{m.mailExportAccessHelp()}</p>
    {row.members.filter(member => member.userId !== actor).map(member => <label key={member.userId} className="check">
      <input type="checkbox" checked={members?.includes(member.userId) ?? false} onChange={async event => {
        const allowed = event.target.checked;
        setBusy(true);
        clearError();
        try {
          await exportRpc(api, 'access_set', { organization, mailboxId: row.id, userId: member.userId, allowed });
          setMembers(previous => allowed ? [...(previous ?? []), member.userId] : previous?.filter(id => id !== member.userId));
        } catch (reason) { report(reason); }
        finally { setBusy(false); }
      }} />{member.email ?? member.userId}
    </label>)}
    {error && <p role="alert">{error}</p>}
  </fieldset>;
}
