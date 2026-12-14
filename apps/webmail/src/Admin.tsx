import { useNotice } from './notice';
import { m } from './paraglide/messages.js';
import { useEffect, useState, type FormEvent } from 'react';
import { addresses, type AdminData, type MailApi, type Mailbox, type LoginOrganization, type Organization, type Rule } from './api';
import { UserMailboxes } from './UserMailboxes';
import { MailboxTransportInfo } from './MailboxTransportInfo';
import { AppVersion } from './AppVersion';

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
  const [editing, setEditing] = useState<AdminData['mailboxes'][number] | null>(null);
  const [name, setName] = useState('');
  const [address, setAddress] = useState('');
  const [aliases, setAliases] = useState('');

  async function refresh() { setData(await api.call<AdminData>('admin', { organization: organization.id })); }
  useEffect(() => { void refresh().catch((reason) => reportError(reason)); }, [api, organization.id]);
  async function apply(action: string, values: object) {
    setBusy(true);
    setError();
    try {
      await api.call(action, { organization: organization.id, ...values });
      await Promise.all([change(), refresh()]);
      return true;
    } catch (reason) { reportError(reason); return false; }
    finally { setBusy(false); }
  }

  const inactiveDomains = new Set(data?.domains.filter(({ receive, send }) => !receive && !send).map(({ domain }) => domain));

  return <section className="panel settings" aria-label={m.organizationAdmin()}>
    <h2>{m.mailAdmin()}</h2><p>{organization.name}</p>
    <fieldset disabled={busy}><legend>{m.availability()}</legend>
      <label className="check"><input type="checkbox" checked={organization.enabled} onChange={(event) => void apply('configure', { enabled: event.target.checked })} />{m.enableMail()}</label>
      <label className="check"><input type="checkbox" checked={organization.receive} onChange={(event) => void apply('configure', { receive: event.target.checked })} />{m.receiveMail()}</label>
      <label className="check"><input type="checkbox" checked={Boolean(organization.mobileIos)} onChange={(event) => void apply('configure', { mobileIos: event.target.checked })} />{m.enableIos()}</label>
      <label className="check"><input type="checkbox" checked={Boolean(organization.mobileAndroid)} onChange={(event) => void apply('configure', { mobileAndroid: event.target.checked })} />{m.enableAndroid()}</label>
    </fieldset>
    {organization.digestAgeHours != null && organization.digestIntervalHours != null &&
      <form className="actions" onSubmit={(event) => {
        event.preventDefault();
        void apply('configure', { digestAgeHours: Number(ageHours), digestIntervalHours: Number(intervalHours) });
      }}>
        <label>{m.digestAge()}<input type="number" min="24" max="168" step="1" value={ageHours} onChange={(event) => setAgeHours(event.target.value)} required /></label>
        <label>{m.digestInterval()}<input type="number" min="24" max="168" step="1" value={intervalHours} onChange={(event) => setIntervalHours(event.target.value)} required /></label>
        <button disabled={busy}>{m.saveLimits()}</button>
      </form>}
    <form className="actions" onSubmit={(event) => { event.preventDefault(); void apply('configure', { mailboxQuotaBytes: Number(quota) * 1048576, trashRetentionDays: Number(retention) }); }}>
      <label>{m.mailboxQuota()}<input inputMode="numeric" type="number" min="1" max="1048576" step="1" value={quota} onChange={(event) => setQuota(event.target.value)} required /></label>
      <label>{m.trashRetention()}<input inputMode="numeric" type="number" min="1" max="3650" step="1" value={retention} onChange={(event) => setRetention(event.target.value)} required /></label>
      <button disabled={busy}>{m.saveLimits()}</button>
    </form>
    <form className="actions" onSubmit={(event) => {
      event.preventDefault();
      void apply('configure', { historyCutoff: historyCutoff ? new Date(historyCutoff + 'Z').toISOString() : null });
    }}>
      <label>{m.historyCutoffUtc()}<input type="datetime-local" value={historyCutoff} onChange={(event) => setHistoryCutoff(event.target.value)} /></label>
      <button disabled={busy}>{m.saveHistoryCutoff()}</button>
    </form>
    {error && <p className="error" role="alert">{error}</p>}
    <h3>{m.domains()}</h3>
    <p>{m.domainsHelp()}</p>
    <ul className="settings-list">{data?.domains.map((row) => <li key={row.domain}><strong>{row.domain}</strong><span>{row.receive ? m.receiveVerified() : m.receivePending()} · {row.send ? m.sendVerified() : m.sendPending()}</span></li>)}</ul>
    <form className="actions" onSubmit={(event) => { event.preventDefault(); void apply('domain', { domain }).then((ok) => { if (ok) setDomain(''); }); }}>
      <label>{m.mailDomain()}<input value={domain} onChange={(event) => setDomain(event.target.value)} placeholder={m.exampleDomain()} required /></label><button disabled={busy}>{m.addDomain()}</button>
    </form>
    <h3>{m.mailboxesAndAliases()}</h3>
    <p className="help">{m.mailboxSetupHelp()}</p>
    <ul className="settings-list">{data?.mailboxes.map((row) => <li key={row.id}><div>
      <div className="mailbox-name-with-info"><strong>{row.name}</strong>
        {[row.address, ...row.aliases].every((address) => address && inactiveDomains.has(address.split('@')[1])) && <MailboxTransportInfo />}
      </div>
      {row.address}{row.aliases.length > 0 && <><br />{row.aliases.join(', ')}</>}
    </div><button onClick={() => { setEditing(row); setName(row.name); setAddress(row.address); setAliases(row.aliases.join(', ')); }}>{m.edit()}</button></li>)}</ul>
    <form onSubmit={async (event) => {
      event.preventDefault();
      if (await apply('mailbox', { id: editing?.id, name, address, aliases: addresses(aliases) })) { setEditing(null); setName(''); setAddress(''); setAliases(''); }
    }}>
      <label>{m.mailboxName()}<input value={name} onChange={(event) => setName(event.target.value)} required /></label>
      <label>{m.address()}<input type="email" value={address} onChange={(event) => setAddress(event.target.value)} required /></label>
      <label>{m.aliases()}<input value={aliases} onChange={(event) => setAliases(event.target.value)} /><span className="help">{m.aliasesHelp()}</span></label>
      <div className="actions"><button className="primary" disabled={busy}>{editing ? m.saveMailbox() : m.createMailbox()}</button>
        {editing && <button type="button" disabled={busy} onClick={() => { setEditing(null); setName(''); setAddress(''); setAliases(''); }}>{m.cancel()}</button>}</div>
    </form>
    {organization.enabled && <UserMailboxes api={api} organization={organization.id} userId={userId} mailboxes={data?.mailboxes ?? []}
      noticeTenant={noticeTenant} noticeSender={noticeSender} onSaved={async () => { await Promise.all([change(), refresh()]); }} />}
    <AppVersion organization={organization.id} />
  </section>;
}

export function MailboxSettings({ api, mailbox, change }: { api: MailApi; mailbox: Mailbox; change: () => Promise<void> }) {
  const [signature, setSignature] = useState(mailbox.signature ?? '');
  const [vacation, setVacation] = useState(mailbox.vacation ?? '');
  const [notify, setNotify] = useState(mailbox.notify);
  const [unreadDigest, setUnreadDigest] = useState(mailbox.unreadDigest);
  const supportsExtendedPreview = typeof mailbox.extendedPreview === 'boolean';
  const [extendedPreview, setExtendedPreview] = useState(mailbox.extendedPreview ?? false);
  const [folders, setFolders] = useState((mailbox.folders ?? []).join(', '));
  const [labels, setLabels] = useState((mailbox.labels ?? []).join(', '));
  const [rules, setRules] = useState<Rule[]>(mailbox.rules ?? []);
  const [status, setStatus, reportStatus] = useNotice();
  const [busy, setBusy] = useState(false);
  async function submit(event: FormEvent) {
    event.preventDefault();
    setBusy(true);
    setStatus();
    try {
      const names = (value: string) => value.split(',').map((item) => item.trim()).filter(Boolean);
      await api.call('settings', { mailboxId: mailbox.id, signature, notify,
        ...(typeof unreadDigest === 'boolean' && unreadDigest !== mailbox.unreadDigest ? { unreadDigest } : {}),
        ...(supportsExtendedPreview ? { extendedPreview } : {}),
        ...(mailbox.manage ? { folders: names(folders), labels: names(labels), rules: rules.filter((rule) => rule.contains.trim() && (rule.folder || rule.label)), vacation } : {}) });
      await change();
      setStatus(m.settingsSaved);
    } catch (reason) { reportStatus(reason); }
    finally { setBusy(false); }
  }
  return <form className="panel settings mailbox-settings" aria-labelledby="mailbox-settings-title" onSubmit={submit}>
    <header>
      <h2 id="mailbox-settings-title">{m.mailboxSettings()}</h2>
      <p>{mailbox.address}</p>
    </header>
    <section aria-labelledby="personal-mailbox-settings">
      <h3 id="personal-mailbox-settings">{m.personalMailboxSettings()}</h3>
      <label>{m.signature()}<textarea value={signature} onChange={(event) => setSignature(event.target.value)} /></label>
      <label className="check"><input type="checkbox" checked={notify} onChange={(event) => setNotify(event.target.checked)} />{m.notifications()}</label>
      {supportsExtendedPreview && <label className="check"><input type="checkbox" checked={extendedPreview} disabled={!notify}
        onChange={(event) => setExtendedPreview(event.target.checked)} />{m.extendedNotificationPreview()}</label>}
      {typeof unreadDigest === 'boolean' && <label className="check"><input type="checkbox" checked={unreadDigest}
        onChange={(event) => setUnreadDigest(event.target.checked)} />{m.unreadDigest()}</label>}
    </section>
    {mailbox.manage && <section aria-labelledby="shared-mailbox-settings">
      <h3 id="shared-mailbox-settings">{m.sharedMailboxSettings()}</h3>
      <div className="mailbox-folders">
        <label>{m.customFolders()}<input value={folders} onChange={(event) => setFolders(event.target.value)} /></label>
        <label>{m.labels()}<input value={labels} onChange={(event) => setLabels(event.target.value)} /></label>
      </div>
      <fieldset><legend>{m.rules()}</legend>{rules.map((rule, index) => {
        const changeRule = (replacement: Partial<Rule>) => setRules(rules.map((item, at) => at === index ? { ...item, ...replacement } : item));
        return <div key={index} className="rule"><label>{m.field()}<select value={rule.field} onChange={(event) => changeRule({ field: event.target.value as Rule['field'] })}><option value="from">{m.from()}</option><option value="subject">{m.subject()}</option></select></label>
          <label>{m.contains()}<input value={rule.contains} onChange={(event) => changeRule({ contains: event.target.value })} /></label>
          <label>{m.moveTo()}<input value={rule.folder ?? ''} onChange={(event) => changeRule({ folder: event.target.value })} /></label>
          <label>{m.addLabel()}<input value={rule.label ?? ''} onChange={(event) => changeRule({ label: event.target.value })} /></label>
          <button type="button" onClick={() => setRules(rules.filter((_, at) => at !== index))}>{m.removeRule()}</button></div>;
      })}<button type="button" onClick={() => setRules([...rules, { field: 'from', contains: '' }])}>{m.addRule()}</button></fieldset>
      <label>{m.autoReply()}<textarea value={vacation} onChange={(event) => setVacation(event.target.value)} /></label>
    </section>}
    <AppVersion organization={mailbox.organization} />
    <footer>
      <output aria-live="polite">{status}</output>
      <button type="submit" className="primary" disabled={busy}>{busy ? m.saving() : m.saveSettings()}</button>
    </footer>
  </form>;
}
