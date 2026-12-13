import { useEffect, useMemo, useState, type FormEvent } from 'react';
import type { Session } from '@supabase/supabase-js';
import { Admin, MailboxSettings } from './Admin';
import { blankDraft, connect, importedDraft, MailApi, replyDraft, type Attachment, type Connection, type Context, type Mailbox, type Message } from './api';
import { clearRecoveries, Composer, recoveries } from './Composer';
import { Login, PasskeyVerification, Verification } from './Login';
import { asDataUrl, mailMarkup, textMarkup } from './markup';

const FOLDERS = [['inbox', 'Doručené'], ['sent', 'Odeslané'], ['drafts', 'Koncepty'], ['outbox', 'K odeslání'],
  ['archive', 'Archiv'], ['spam', 'Spam'], ['trash', 'Koš']] as const;
const PAGE_SIZE = 50;
const DELIVERY: Record<string, string> = {
  queued: 'Čeká na odeslání', paused: 'Pozastaveno', sent: 'Přijato službou SES', delivered: 'Doručeno',
  retry: 'Odeslání se zopakuje', unknown: 'Výsledek se ověřuje', failed: 'Odeslání selhalo',
  bounced: 'Nedoručeno', partial: 'Částečně doručeno', scheduled: 'Naplánováno', suppressed: 'Zablokováno',
};

function date(value?: string) {
  if (!value) return '';
  const timestamp = new Date(value);
  return Number.isNaN(timestamp.valueOf()) ? '' : new Intl.DateTimeFormat('cs', { dateStyle: 'medium', timeStyle: 'short' }).format(timestamp);
}

function errorText(reason: unknown) { return reason instanceof Error ? reason.message : String(reason); }

function MessageBody({ api, mail }: { api: MailApi; mail: Message }) {
  const [images, setImages] = useState(new Map<string, string>());
  useEffect(() => {
    let live = true;
    Promise.all(mail.attachments.filter((item) => item.cid && item.type.startsWith('image/')).map(async (item) => {
      try {
        return [item.cid!, await asDataUrl(await api.attachment(mail.mailboxId, mail.id, item.id, true))] as const;
      } catch { return null; }
    })).then((entries) => { if (live) setImages(new Map(entries.filter((entry) => entry !== null))); });
    return () => { live = false; };
  }, [api, mail]);
  const safe = mail.html ? mailMarkup(mail.html, images, true) : textMarkup(mail.text);
  const [height, setHeight] = useState(160);
  function showHeight(event: React.SyntheticEvent<HTMLIFrameElement>) {
    const body = event.currentTarget.contentDocument?.body;
    if (body) setHeight(Math.min(1600, Math.max(100, body.scrollHeight + 20)));
  }
  return <iframe className="mail-body" title="Obsah zprávy" sandbox="allow-same-origin allow-popups allow-popups-to-escape-sandbox" height={height} onLoad={showHeight}
    srcDoc={`<!doctype html><meta charset="utf-8"><meta name="referrer" content="no-referrer"><meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'; form-action 'none'; base-uri 'none'"><style>body{font:15px/1.5 system-ui;color:#17283b;overflow-wrap:anywhere;margin:8px}img{max-width:100%;height:auto}pre{white-space:pre-wrap}a{color:#145dcc}</style>${safe}`} />;
}

async function download(api: MailApi, mail: Message, attachment: Attachment) {
  const url = URL.createObjectURL(await api.attachment(mail.mailboxId, mail.id, attachment.id));
  const link = document.createElement('a');
  link.href = url;
  link.download = attachment.name;
  link.click();
  setTimeout(() => URL.revokeObjectURL(url), 30_000);
}

function Desk({ api, userId, signOut }: { api: MailApi; userId: string; signOut: () => void }) {
  const link = useMemo(() => new URLSearchParams(location.search), []);
  const [context, setContext] = useState<Context | null>(null);
  const requestedOrganization = Number(link.get('organization')) || null;
  const [organizationId, setOrganizationId] = useState<number | null>(requestedOrganization);
  const [mailboxId, setMailboxId] = useState(link.get('mailbox') || '');
  const [folder, setFolder] = useState<string>('inbox');
  const [search, setSearch] = useState('');
  const [query, setQuery] = useState('');
  const [filters, setFilters] = useState({ unread: false, hasAttachments: false, after: '', before: '' });
  const [page, setPage] = useState(0);
  const [rows, setRows] = useState<Message[]>([]);
  const [thread, setThread] = useState<Message[]>([]);
  const [draft, setDraft] = useState<Message | null>(null);
  const [view, setView] = useState<'mail' | 'admin' | 'settings'>(link.get('view') === 'admin' ? 'admin' : 'mail');
  const [checked, setChecked] = useState<string[]>([]);
  const [error, setError] = useState('');
  const [loading, setLoading] = useState(false);
  const [selected, setSelected] = useState('');
  const [showFolders, setShowFolders] = useState(false);

  const organization = context?.organizations.find((item) => item.id === organizationId);
  const mailboxes = context?.mailboxes.filter((item) => item.organization === organizationId) ?? [];
  const mailbox = mailboxes.find((item) => item.id === mailboxId);

  async function refreshContext() {
    const data = await api.call<Context>('context');
    setContext(data);
    const selectedFromUrl = organizationId === null ? data.mailboxes.find((item) => item.id === mailboxId) : undefined;
    const matchingOrganization = data.organizations.find((item) => item.id === (organizationId ?? selectedFromUrl?.organization));
    if (!matchingOrganization && requestedOrganization && organizationId === requestedOrganization) return;
    const org = matchingOrganization ?? data.organizations.at(0);
    setOrganizationId(org?.id ?? null);
    const options = data.mailboxes.filter((item) => item.organization === org?.id);
    setMailboxId((previous) => options.find((item) => item.id === previous)?.id ?? options.at(0)?.id ?? '');
  }

  useEffect(() => {
    let active = true;
    const refresh = () => { void refreshContext().catch((reason) => { if (active) setError(errorText(reason)); }); };
    refresh();
    const timer = setInterval(refresh, 60_000);
    return () => { active = false; clearInterval(timer); };
  }, [api, organizationId]);

  const listInput = { mailboxId, ...(query ? { query } : { folder }),
    ...(filters.unread ? { unread: true } : {}), ...(filters.hasAttachments ? { hasAttachments: true } : {}),
    ...(filters.after ? { after: new Date(filters.after + 'T00:00:00').toISOString() } : {}),
    ...(filters.before ? { before: new Date(filters.before + 'T00:00:00').toISOString() } : {}),
    offset: page * PAGE_SIZE, limit: PAGE_SIZE };

  async function refreshRows() {
    if (!mailboxId || !organization?.enabled) { setRows([]); return; }
    setLoading(true);
    try {
      const messages = await api.call<Message[]>('list', listInput);
      setRows(messages);
    } catch (reason) { setError(errorText(reason)); }
    finally { setLoading(false); }
  }

  useEffect(() => {
    let live = true;
    if (!mailboxId || !organization?.enabled) { setRows([]); return; }
    setRows([]);
    setChecked([]);
    const read = async () => {
      setLoading(true);
      try {
        const messages = await api.call<Message[]>('list', listInput);
        if (live) setRows(messages);
      } catch (reason) { if (live) setError(errorText(reason)); }
      finally { if (live) setLoading(false); }
    };
    void read();
    const timer = setInterval(read, 30_000);
    return () => { live = false; clearInterval(timer); };
  }, [api, mailboxId, organization?.enabled, folder, query, page, filters]);

  useEffect(() => {
    const threadId = link.get('thread');
    if (!mailboxId || mailboxId !== link.get('mailbox') || !threadId || !organization?.enabled) return;
    let live = true;
    void api.call<Message[]>('thread', { mailboxId, threadId }).then((messages) => { if (live) setThread(messages); })
      .catch((reason) => { if (live) setError(errorText(reason)); });
    return () => { live = false; };
  }, [api, link, mailboxId, organization?.enabled]);

  function navigateFolder(next: string) {
    setView('mail'); setFolder(next); setThread([]); setSelected(''); setPage(0); setDraft(null); setShowFolders(false);
    setError(''); setQuery(''); setSearch(''); setFilters({ unread: false, hasAttachments: false, after: '', before: '' });
  }

  async function update(ids: string[], fields: object, closeThread = false) {
    setError('');
    try {
      await api.call('update', { mailboxId, ids, ...fields });
      if (closeThread) { setThread([]); setSelected(''); }
      else setThread((current) => current.map((item) => ids.includes(item.id) ? { ...item, ...fields } : item));
      await refreshRows();
    } catch (reason) { setError(errorText(reason)); }
  }

  async function open(message: Message) {
    setError('');
    try {
      const detail = await api.call<Message>('get', { mailboxId, id: message.id });
      if (message.folder === 'drafts' && !detail.archivedSource) { setDraft(detail); return; }
      setSelected(message.id);
      setThread(detail.threadId ? await api.call<Message[]>('thread', { mailboxId, threadId: detail.threadId }) : [detail]);
      if (!detail.read) await update([detail.id], { read: true });
    } catch (reason) { setError(errorText(reason)); }
  }

  function searchMail(event: FormEvent) { event.preventDefault(); setQuery(search.trim()); setPage(0); setThread([]); setSelected(''); }
  const folderLabels = new Map<string, string>([...FOLDERS, ...(mailbox?.folders ?? []).map((name) => [name, name] as const)]);
  const rowIds = rows.map((row) => row.id);
  const recovered = mailbox && folder === 'drafts' ? recoveries(userId, mailbox.id).filter((item) => !rowIds.includes(item.id)) : [];
  const selectedIds = checked.length ? checked : selected ? [selected] : [];
  const canSend = Boolean(mailbox?.sendAs.length);

  return <div className="desk">
    <header className="topbar"><div className="brand"><i aria-hidden>✉</i>Festapp Pošta</div>
      {Boolean(context?.organizations.length) && <div className="mailbox-switcher">
        {(context?.organizations.length ?? 0) > 1 && <label><span>Organizace</span><select aria-label="Organizace" value={organizationId ?? ''} onChange={(event) => { setOrganizationId(Number(event.target.value)); setMailboxId(''); navigateFolder('inbox'); }}>{context?.organizations.map((item) => <option value={item.id} key={item.id}>{item.name}</option>)}</select></label>}
        {mailboxes.length > 0 && <label><span>Schránka</span><select aria-label="Schránka" value={mailboxId} onChange={(event) => { setMailboxId(event.target.value); navigateFolder('inbox'); }}>{mailboxes.map((item) => <option value={item.id} key={item.id}>{item.name} · {item.address}</option>)}</select></label>}
      </div>}
      <form className="search" onSubmit={searchMail}>
      <input placeholder="Vyhledat ve schránce" aria-label="Vyhledat ve schránce" value={search} onChange={(event) => setSearch(event.target.value)} disabled={!mailbox} />
      <button disabled={!mailbox}>Hledat</button>
    </form><div className="actions"><button className="mobile-only" onClick={() => setShowFolders(!showFolders)}>Složky</button><button className="quiet" onClick={signOut}>Odhlásit se</button></div></header>
    <aside className={`rail ${showFolders ? 'rail-open' : ''}`} aria-label="Složky pošty">
      {canSend && mailbox && <button className="primary new-mail" onClick={() => { setDraft(blankDraft(mailbox)); setView('mail'); setShowFolders(false); }}>Napsat zprávu</button>}
      {mailbox && <nav>{[...folderLabels].map(([value, name]) => <button key={value} aria-current={folder === value && view === 'mail' ? 'page' : undefined} onClick={() => navigateFolder(value)}>{name}</button>)}</nav>}
      <nav className="settings-links">{mailbox && <button onClick={() => { setView('settings'); setDraft(null); setShowFolders(false); }}>Nastavení schránky</button>}
      {organization?.admin && <button onClick={() => { setView('admin'); setDraft(null); setShowFolders(false); }}>Správa pošty</button>}</nav>
    </aside>
    <main className="workspace">
      {error && <div className="error notice" role="alert">{error}<button className="quiet" onClick={() => setError('')}>Zavřít</button></div>}
      {view === 'admin' && organization?.admin ? <Admin key={organization.id} api={api} organization={organization} change={refreshContext} /> :
      view === 'settings' && mailbox ? <MailboxSettings key={mailbox.id} api={api} mailbox={mailbox} change={refreshContext} /> :
      !mailbox || !organization?.enabled ? <section className="panel empty"><h1>Pošta</h1><p>{!context ? 'Načítá se…' : !organization?.enabled ? 'Pošta pro tuto organizaci není aktivní.' : 'Nemáte přístup k žádné schránce.'}</p></section> :
      <div className={`mail-grid ${thread.length ? 'has-thread' : ''}`}>
        <section className="panel messages" aria-label="Seznam zpráv">
          <header className="panel-heading"><div><h1>{query ? 'Výsledky hledání' : folderLabels.get(folder) ?? folder}</h1><p>{mailbox.address}</p></div><button className="quiet" onClick={() => void refreshRows()}>Obnovit</button></header>
          <details className="filter-box"><summary>Filtry</summary><div className="actions">
            <label className="check"><input type="checkbox" checked={filters.unread} onChange={(event) => { setFilters({ ...filters, unread: event.target.checked }); setPage(0); }} />Nepřečtené</label>
            <label className="check"><input type="checkbox" checked={filters.hasAttachments} onChange={(event) => { setFilters({ ...filters, hasAttachments: event.target.checked }); setPage(0); }} />S přílohou</label>
            <label>Od data<input type="date" value={filters.after} onChange={(event) => { setFilters({ ...filters, after: event.target.value }); setPage(0); }} /></label>
            <label>Před datem<input type="date" value={filters.before} onChange={(event) => { setFilters({ ...filters, before: event.target.value }); setPage(0); }} /></label>
          </div></details>
          {folder === 'trash' && mailbox.manage && rows.length > 0 && <div className="actions bulk"><button onClick={() => {
            if (confirm('Trvale odstranit všechny zprávy v Koši?')) void api.call('empty_trash', { mailboxId }).then(() => { setThread([]); return refreshRows(); }).catch((reason) => setError(errorText(reason)));
          }}>Vysypat koš</button></div>}
          {rows.length > 0 && <div className="actions bulk"><label className="check"><input type="checkbox" checked={checked.length > 0 && checked.length === rows.length} onChange={(event) => setChecked(event.target.checked ? rowIds : [])} />Vybrat vše</label>
            {selectedIds.length > 0 && <><button onClick={() => void update(selectedIds, { folder: 'archive' }, true)}>Archivovat</button><button onClick={() => void update(selectedIds, { folder: 'trash' }, true)}>Do koše</button>
              <button onClick={() => void update(selectedIds, { read: false })}>Označit jako nepřečtené</button>
              <select aria-label="Přesunout do složky" value="" onChange={(event) => event.target.value && void update(selectedIds, { folder: event.target.value }, true)}><option value="">Přesunout</option>{[...folderLabels].filter(([key]) => !['drafts', 'outbox', 'sent'].includes(key)).map(([key, title]) => <option key={key} value={key}>{title}</option>)}</select>
              {(mailbox.labels?.length ?? 0) > 0 && <select aria-label="Přidat štítek" value="" onChange={(event) => {
                const label = event.target.value;
                if (label) void Promise.all(selectedIds.map((id) => update([id], { labels: [...new Set([...(rows.find((item) => item.id === id)?.labels ?? []), label])] })));
              }}><option value="">Přidat štítek</option>{mailbox.labels.map((label) => <option key={label}>{label}</option>)}</select>}</>}
          </div>}
          {!loading && rows.length === 0 && !recovered?.length && <p className="empty">Tady zatím žádné zprávy nejsou.</p>}
          <ul className="message-list">{recovered?.map((row) => <li key={row.id}><button className="message-open" onClick={() => setDraft(row)}><strong>{row.subject || 'Bez předmětu'}</strong><span>Neuložený koncept z tohoto zařízení</span></button></li>)}
            {rows.map((row) => <li className={`${row.read ? '' : 'unread'} ${selected === row.id ? 'selected' : ''}`} key={row.id}>
              <input aria-label={`Vybrat zprávu ${row.subject || 'bez předmětu'}`} type="checkbox" checked={checked.includes(row.id)} onChange={(event) => setChecked(event.target.checked ? [...checked, row.id] : checked.filter((id) => id !== row.id))} />
              <button className="message-open" onClick={() => void open(row)}><span className="row-from">{folder === 'sent' ? row.to.join(', ') : row.from}<time>{date(row.date)}</time></span>
                <strong>{row.subject || 'Bez předmětu'}</strong><span>{row.text?.slice(0, 100)} {row.attachments.length > 0 ? ' · Příloha' : ''}</span>
                {row.labels.length > 0 && <span className="chips">{row.labels.map((label) => <small className="chip" key={label}>{label}</small>)}</span>}</button>
              <button className="star" aria-label={row.starred ? 'Odebrat hvězdičku' : 'Přidat hvězdičku'} onClick={() => void update([row.id], { starred: !row.starred })}>{row.starred ? '★' : '☆'}</button>
            </li>)}
          </ul>
          {(page > 0 || rows.length === PAGE_SIZE) && <footer className="actions pagination"><button disabled={page === 0 || loading} onClick={() => setPage(page - 1)}>Předchozí</button><button disabled={rows.length < PAGE_SIZE || loading} onClick={() => setPage(page + 1)}>Další</button></footer>}
        </section>
        <section className="panel thread" aria-label="Vlákno">
          {thread.length ? <><header className="panel-heading"><h2>{thread[0].subject || 'Bez předmětu'}</h2><button className="quiet" onClick={() => { setThread([]); setSelected(''); }}>Zpět</button></header>
            {thread.map((mail) => <article key={mail.id} className="thread-mail">
              <div className="mail-meta"><strong>{mail.from}</strong><time>{date(mail.date)}</time></div>
              {mail.to.length > 0 && <p>Komu {mail.to.join(', ')}</p>}{mail.cc.length > 0 && <p>Kopie {mail.cc.join(', ')}</p>}
              {mail.bcc.length > 0 && <p>Skrytá kopie {mail.bcc.join(', ')}</p>}
              {mail.author && <p>Odeslal/a {mail.author}</p>}{mail.status && DELIVERY[mail.status] && <p>{DELIVERY[mail.status]}</p>}
              {mail.folder === 'outbox' && <button onClick={() => void api.call<Message>('cancel', { mailboxId, id: mail.id }).then((value) => { setDraft(value); setThread([]); return refreshRows(); }).catch((reason) => setError(errorText(reason)))}>Vrátit do konceptů</button>}
              <MessageBody api={api} mail={mail} />
              {['received', 'imported'].includes(mail.status ?? '') && <button onClick={() => void download(api, mail, { id: 'original', name: `${mail.id}.eml`, size: 0, type: 'message/rfc822' }).catch((reason) => setError(errorText(reason)))}>Stáhnout originál</button>}
              {mail.archivedSource && mail.folder === 'drafts' && canSend && <button onClick={() => setDraft(importedDraft(mailbox, mail))}>Vytvořit upravitelnou kopii</button>}
              {mail.attachments.length > 0 && <div className="chips">{mail.attachments.map((file) => <button key={file.id} onClick={() => void download(api, mail, file).catch((reason) => setError(errorText(reason)))}>{file.name} · {Math.ceil(file.size / 1024)} kB</button>)}</div>}
              {canSend && <div className="actions reply"><button onClick={() => setDraft(replyDraft(mailbox, mail, 'reply'))}>Odpovědět</button><button onClick={() => setDraft(replyDraft(mailbox, mail, 'all'))}>Odpovědět všem</button><button onClick={() => setDraft(replyDraft(mailbox, mail, 'forward'))}>Přeposlat</button></div>}
            </article>)}</> : <p className="empty">Vyberte zprávu.</p>}
        </section>
      </div>}
    </main>
    {draft && mailbox?.id === draft.mailboxId && organization?.enabled && <div className="compose-wrap"><Composer key={draft.id} api={api} mailbox={mailbox} initial={draft} userId={userId} close={() => { setDraft(null); void refreshRows(); }} /></div>}
  </div>;
}

export default function Webmail() {
  const [connection, setConnection] = useState<Connection | null>(null);
  const [session, setSession] = useState<Session | null>(null);
  const [assurance, setAssurance] = useState('loading');
  const [error, setError] = useState('');
  const api = useMemo(() => connection ? new MailApi(connection.client) : null, [connection]);
  useEffect(() => {
    document.documentElement.lang = 'cs';
    let live = true;
    let unsubscribe: (() => void) | undefined;
    void connect().then((server) => {
      if (!live) return;
      setConnection(server);
      const { data: { subscription } } = server.client.auth.onAuthStateChange((_event, current) => { if (live) setSession(current); });
      unsubscribe = () => subscription.unsubscribe();
    }).catch((reason) => { if (live) setError(errorText(reason)); });
    return () => { live = false; unsubscribe?.(); };
  }, []);

  useEffect(() => {
    setAssurance('loading');
    if (!session || !connection) return;
    let live = true;
    void connection.client.rpc('get_account_assurance_v1').then(({ data, error: resultError }) => {
      if (live) setAssurance(!resultError && typeof data === 'string' ? data : 'unavailable');
    });
    return () => { live = false; };
  }, [connection, session?.access_token]);

  function signOut() {
    if (session) clearRecoveries(session.user.id);
    void connection?.client.auth.signOut({ scope: 'local' });
  }

  if (error || !connection || !api) return <main className="login-wrap"><div className="panel login"><h1>Festapp Pošta</h1><p role="status">{error || 'Pošta se načítá…'}</p>{error && <button onClick={() => location.reload()}>Načíst znovu</button>}</div></main>;
  if (!session) return <Login connection={connection} />;
  if (assurance === 'passkey_required') return <PasskeyVerification connection={connection} userId={session.user.id} email={session.user.email ?? ''} signOut={signOut} />;
  if (assurance === 'mfa_required' || assurance === 'proof_required') return <Verification connection={connection} signOut={signOut} />;
  if (assurance !== 'allowed') return <main className="login-wrap"><div className="panel login"><h1>Festapp Pošta</h1><p>{assurance === 'loading' ? 'Ověřuje se přihlášení…' : 'Pro tento účet je třeba dokončit ověření identity.'}</p><button onClick={signOut}>Odhlásit se</button></div></main>;
  return <Desk key={session.user.id} api={api} userId={session.user.id} signOut={signOut} />;
}
