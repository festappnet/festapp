import { useEffect, useState, type FormEvent } from 'react';
import { addresses, type AdminData, type MailApi, type Mailbox, type Organization, type Rule } from './api';

export function Admin({ api, organization, change }: { api: MailApi; organization: Organization; change: () => Promise<void> }) {
  const [data, setData] = useState<AdminData | null>(null);
  const [error, setError] = useState('');
  const [busy, setBusy] = useState(false);
  const [domain, setDomain] = useState('');
  const [quota, setQuota] = useState(String((organization.mailboxQuotaBytes ?? 1073741824) / 1048576));
  const [retention, setRetention] = useState(String(organization.trashRetentionDays ?? 30));
  const [editing, setEditing] = useState<AdminData['mailboxes'][number] | null>(null);
  const [name, setName] = useState('');
  const [address, setAddress] = useState('');
  const [aliases, setAliases] = useState('');
  const [memberMailbox, setMemberMailbox] = useState('');
  const [member, setMember] = useState('');
  const [sendAs, setSendAs] = useState('');
  const [manage, setManage] = useState(false);

  async function refresh() { setData(await api.call<AdminData>('admin', { organization: organization.id })); }
  useEffect(() => { void refresh().catch((reason) => setError(reason.message)); }, [api, organization.id]);
  async function apply(action: string, values: object) {
    setBusy(true);
    setError('');
    try {
      await api.call(action, { organization: organization.id, ...values });
      await Promise.all([change(), refresh()]);
      return true;
    } catch (reason) { setError(reason instanceof Error ? reason.message : String(reason)); return false; }
    finally { setBusy(false); }
  }

  return <section className="panel settings" aria-label="Správa organizace">
    <h2>Správa pošty</h2><p>{organization.name}</p>
    <fieldset disabled={busy}><legend>Dostupnost</legend>
      <label className="check"><input type="checkbox" checked={organization.enabled} onChange={(event) => void apply('configure', { enabled: event.target.checked })} />Zapnout Poštu</label>
      <label className="check"><input type="checkbox" checked={organization.receive} onChange={(event) => void apply('configure', { receive: event.target.checked })} />Přijímat příchozí poštu</label>
      <label className="check"><input type="checkbox" checked={Boolean(organization.mobileIos)} onChange={(event) => void apply('configure', { mobileIos: event.target.checked })} />Zpřístupnit integraci v iOS</label>
      <label className="check"><input type="checkbox" checked={Boolean(organization.mobileAndroid)} onChange={(event) => void apply('configure', { mobileAndroid: event.target.checked })} />Zpřístupnit integraci v Androidu</label>
    </fieldset>
    <form className="actions" onSubmit={(event) => { event.preventDefault(); void apply('configure', { mailboxQuotaBytes: Number(quota) * 1048576, trashRetentionDays: Number(retention) }); }}>
      <label>Limit schránky v MiB<input inputMode="numeric" type="number" min="1" max="1048576" step="1" value={quota} onChange={(event) => setQuota(event.target.value)} required /></label>
      <label>Uchování v koši ve dnech<input inputMode="numeric" type="number" min="1" max="3650" step="1" value={retention} onChange={(event) => setRetention(event.target.value)} required /></label>
      <button disabled={busy}>Uložit limity</button>
    </form>
    {error && <p className="error" role="alert">{error}</p>}
    <h3>Domény</h3>
    <ul className="settings-list">{data?.domains.map((row) => <li key={row.domain}><strong>{row.domain}</strong><span>Příjem {row.receive ? 'ověřen' : 'čeká na ověření'} · Odesílání {row.send ? 'ověřeno' : 'čeká na ověření'}</span></li>)}</ul>
    <form className="actions" onSubmit={(event) => { event.preventDefault(); void apply('domain', { domain }).then((ok) => { if (ok) setDomain(''); }); }}>
      <label>Poštovní doména<input value={domain} onChange={(event) => setDomain(event.target.value)} placeholder="firma.cz" required /></label><button disabled={busy}>Přidat doménu</button>
    </form>
    <h3>Schránky a aliasy</h3>
    <ul className="settings-list">{data?.mailboxes.map((row) => <li key={row.id}><div><strong>{row.name}</strong> · {row.address}<br />{row.aliases.join(', ')}</div><button onClick={() => { setEditing(row); setName(row.name); setAddress(row.address); setAliases(row.aliases.join(', ')); }}>Upravit</button></li>)}</ul>
    <form onSubmit={async (event) => {
      event.preventDefault();
      if (await apply('mailbox', { id: editing?.id, name, address, aliases: addresses(aliases) })) { setEditing(null); setName(''); setAddress(''); setAliases(''); }
    }}>
      <label>Název<input value={name} onChange={(event) => setName(event.target.value)} required /></label>
      <label>Adresa<input type="email" value={address} onChange={(event) => setAddress(event.target.value)} required /></label>
      <label>Aliasy<input value={aliases} onChange={(event) => setAliases(event.target.value)} /></label>
      <button disabled={busy}>{editing ? 'Uložit schránku' : 'Založit schránku'}</button>
    </form>
    <h3>Přístup ke schránce</h3>
    <form onSubmit={(event) => { event.preventDefault(); void apply('member', { mailboxId: memberMailbox, ...(member.includes('@') ? { email: member } : { userId: member }), manage, sendAs: addresses(sendAs) }); }}>
      <label>Schránka<select value={memberMailbox} onChange={(event) => setMemberMailbox(event.target.value)} required><option value="">Vyberte schránku</option>{data?.mailboxes.map((row) => <option key={row.id} value={row.id}>{row.address}</option>)}</select></label>
      <label>Přihlašovací e-mail nebo ID uživatele<input value={member} onChange={(event) => setMember(event.target.value)} required /></label>
      <label>Oprávnění odesílat z adres<input value={sendAs} onChange={(event) => setSendAs(event.target.value)} /></label>
      <label className="check"><input type="checkbox" checked={manage} onChange={(event) => setManage(event.target.checked)} />Spravovat schránku</label>
      <button disabled={busy}>Uložit oprávnění</button>
    </form>
    <ul className="settings-list">{data?.mailboxes.find(({ id }) => id === memberMailbox)?.members.map((entry) => <li key={entry.userId}><span>{entry.email ?? entry.userId}</span><button disabled={busy} onClick={() => { if (confirm('Odebrat uživateli přístup?')) void apply('member', { mailboxId: memberMailbox, userId: entry.userId, remove: true }); }}>Odebrat</button></li>)}</ul>
  </section>;
}

export function MailboxSettings({ api, mailbox, change }: { api: MailApi; mailbox: Mailbox; change: () => Promise<void> }) {
  const [signature, setSignature] = useState(mailbox.signature ?? '');
  const [vacation, setVacation] = useState(mailbox.vacation ?? '');
  const [notify, setNotify] = useState(mailbox.notify);
  const [folders, setFolders] = useState((mailbox.folders ?? []).join(', '));
  const [labels, setLabels] = useState((mailbox.labels ?? []).join(', '));
  const [rules, setRules] = useState<Rule[]>(mailbox.rules ?? []);
  const [status, setStatus] = useState('');
  const [busy, setBusy] = useState(false);
  async function submit(event: FormEvent) {
    event.preventDefault();
    setBusy(true);
    setStatus('');
    try {
      const names = (value: string) => value.split(',').map((item) => item.trim()).filter(Boolean);
      await api.call('settings', { mailboxId: mailbox.id, signature, notify,
        ...(mailbox.manage ? { folders: names(folders), labels: names(labels), rules: rules.filter((rule) => rule.contains.trim() && (rule.folder || rule.label)), vacation } : {}) });
      await change();
      setStatus('Nastavení je uložené.');
    } catch (reason) { setStatus(reason instanceof Error ? reason.message : String(reason)); }
    finally { setBusy(false); }
  }
  return <form className="panel settings" onSubmit={submit}><h2>Nastavení schránky</h2>
    <label>Podpis<textarea value={signature} onChange={(event) => setSignature(event.target.value)} /></label>
    <label className="check"><input type="checkbox" checked={notify} onChange={(event) => setNotify(event.target.checked)} />Upozornění na nové zprávy</label>
    {mailbox.manage && <>
      <label>Vlastní složky oddělené čárkou<input value={folders} onChange={(event) => setFolders(event.target.value)} /></label>
      <label>Štítky oddělené čárkou<input value={labels} onChange={(event) => setLabels(event.target.value)} /></label>
      <label>Automatická odpověď v nepřítomnosti<textarea value={vacation} onChange={(event) => setVacation(event.target.value)} /></label>
      <fieldset><legend>Pravidla pro příchozí zprávy</legend>{rules.map((rule, index) => {
        const changeRule = (replacement: Partial<Rule>) => setRules(rules.map((item, at) => at === index ? { ...item, ...replacement } : item));
        return <div key={index} className="rule"><label>Pole<select value={rule.field} onChange={(event) => changeRule({ field: event.target.value as Rule['field'] })}><option value="from">Od</option><option value="subject">Předmět</option></select></label>
          <label>Obsahuje<input value={rule.contains} onChange={(event) => changeRule({ contains: event.target.value })} /></label>
          <label>Přesunout do<input value={rule.folder ?? ''} onChange={(event) => changeRule({ folder: event.target.value })} /></label>
          <label>Přidat štítek<input value={rule.label ?? ''} onChange={(event) => changeRule({ label: event.target.value })} /></label>
          <button type="button" onClick={() => setRules(rules.filter((_, at) => at !== index))}>Odebrat pravidlo</button></div>;
      })}<button type="button" onClick={() => setRules([...rules, { field: 'from', contains: '' }])}>Přidat pravidlo</button></fieldset>
    </>}
    <button className="primary" disabled={busy}>Uložit nastavení</button><output aria-live="polite">{status}</output>
  </form>;
}
