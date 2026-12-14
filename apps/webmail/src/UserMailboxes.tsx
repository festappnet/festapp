import { useNotice } from './notice';
import { m } from './paraglide/messages.js';
import { useEffect, useRef, useState, type FormEvent } from 'react';
import type { AdminData, LoginOrganization, MailApi, Mailbox } from './api';
import { MailboxNoticePanel } from './MailboxNoticePanel';

type Grant = { mailboxId: string; manage: boolean; sendAs: string[] };
type UserRow = { userId: string; total?: number; name: string | null; email: string | null; revision: string;
  mailboxes: { id: string; name: string; address: string; manage: boolean; sendAs: string[] }[] };
const PAGE_SIZE = 30;

export function UserMailboxes({ api, organization, userId, mailboxes, onSaved, noticeTenant, noticeSender }: { api: MailApi; organization: number; userId: string;
  mailboxes: AdminData['mailboxes']; noticeTenant?: LoginOrganization; noticeSender?: Mailbox; onSaved: () => Promise<void> }) {
  const [queryInput, setQueryInput] = useState('');
  const [query, setQuery] = useState('');
  const [page, setPage] = useState(0);
  const [users, setUsers] = useState<UserRow[]>([]);
  const [refresh, setRefresh] = useState(0);
  const [notice, setNotice] = useState<UserRow | null>(null);
  const [editing, setEditing] = useState<UserRow | null>(null);
  const [grants, setGrants] = useState<Grant[]>([]);
  const [error, setError, reportError] = useNotice();
  const [loading, setLoading] = useState(false);
  const [saving, setSaving] = useState(false);
  const [openingSelf, setOpeningSelf] = useState(false);
  const editorHeading = useRef<HTMLHeadingElement>(null);

  useEffect(() => { editorHeading.current?.focus(); }, [editing?.userId]);

  function load() {
    return api.call<UserRow[]>('organization_users', { organization, query, limit: PAGE_SIZE + 1, offset: page * PAGE_SIZE });
  }
  useEffect(() => {
    let current = true;
    setLoading(true);
    setUsers([]);
    setError();
    void load().then((rows) => { if (current) setUsers(rows); }).catch((reason) => { if (current) reportError(reason); })
      .finally(() => { if (current) setLoading(false); });
    return () => { current = false; };
  }, [api, organization, query, page, refresh]);

  function edit(row: UserRow, addAll = false) {
    setNotice(null);
    setEditing(row);
    setError();
    const assigned = row.mailboxes.map(({ id, manage, sendAs }) => ({ mailboxId: id, manage, sendAs }));
    setGrants(addAll ? withAllMailboxes(assigned) : assigned);
  }

  function changeGrant(mailboxId: string, change: Partial<Grant>) {
    setGrants((current) => current.map((grant) => grant.mailboxId === mailboxId ? { ...grant, ...change } : grant));
  }

  function withAllMailboxes(current: Grant[]) {
    const existing = new Set(current.map(({ mailboxId }) => mailboxId));
    const missing = mailboxes.filter(({ id }) => !existing.has(id));
    return [...current, ...missing.map(({ id }) => ({ mailboxId: id, manage: false, sendAs: [] }))];
  }

  async function editOwnMailboxes() {
    setOpeningSelf(true);
    setError();
    try {
      const users = await api.call<UserRow[]>('organization_users', { organization, query: userId, limit: 1 });
      const own = users.find((row) => row.userId === userId);
      if (own) edit(own, true);
      else setError(m.selfNotMember);
    } catch (reason) { reportError(reason); }
    finally { setOpeningSelf(false); }
  }

  async function save(event: FormEvent) {
    event.preventDefault();
    if (!editing) return;
    setSaving(true);
    setError();
    try {
      await api.call<UserRow>('user_mailboxes', {
        organization, userId: editing.userId, expectedRevision: editing.revision, grants,
      });
      // A changed grant can move the user across pages.
      setPage(0);
      setRefresh((value) => value + 1);
      setEditing(null);
      await onSaved();
    } catch (reason) { reportError(reason); }
    finally { setSaving(false); }
  }

  const visibleUsers = users.slice(0, PAGE_SIZE);
  const total = users[0]?.total;
  const paging = (page > 0 || users.length > PAGE_SIZE) && <div className="actions">
    <button type="button" disabled={Boolean(editing) || openingSelf || loading || page === 0} onClick={() => setPage(page - 1)}>{m.previous()}</button>
    <button type="button" disabled={Boolean(editing) || openingSelf || loading || users.length <= PAGE_SIZE} onClick={() => setPage(page + 1)}>{m.next()}</button>
  </div>;

  return <section className="user-mailboxes" aria-labelledby="user-mailboxes-heading">
    <h3 id="user-mailboxes-heading">{m.userMailboxes()}</h3>
    <p className="help">{m.userMailboxHelp()}</p>
    {mailboxes.length > 0 && <div className="actions"><button type="button" disabled={saving || openingSelf || Boolean(editing)}
      onClick={() => void editOwnMailboxes()}>{m.addAllOwnMailboxes()}</button></div>}
    <form className="actions user-search" onSubmit={(event) => { event.preventDefault(); setQuery(queryInput.trim()); setPage(0); setNotice(null); }}>
      <label>{m.findUser()}<input type="search" value={queryInput} disabled={Boolean(editing) || openingSelf} onChange={(event) => setQueryInput(event.target.value)} placeholder={m.nameOrEmail()} /></label><button disabled={Boolean(editing) || openingSelf}>{m.search()}</button>
      {query && <button type="button" disabled={Boolean(editing) || openingSelf} onClick={() => {
        setQueryInput(''); setQuery(''); setPage(0); setNotice(null);
      }}>{m.clearSearch()}</button>}
    </form>
    {error && <p className="error" role="alert">{error}</p>}
    {total !== undefined && <output>{m.userDirectoryRange({ first: page * PAGE_SIZE + 1, last: page * PAGE_SIZE + visibleUsers.length, total })}</output>}
    {paging}
    <div className="user-mailbox-grid">
      <table><thead><tr><th scope="col">{m.user()}</th><th scope="col">{m.mailboxes()}</th><th scope="col">{m.permissions()}</th></tr></thead>
        <tbody>{visibleUsers.map((user) => <tr key={user.userId}>
          <td><strong>{user.name || user.email || m.user()}</strong>
            {user.mailboxes.length > 0 && <div><strong className="chip">{m.hasMailboxAccess()}</strong></div>}{user.email && user.name ? <small>{user.email}</small> : null}</td>
          <td>{user.mailboxes.length ? <div className="chips">{user.mailboxes.map((mailbox) => <span className="chip" key={mailbox.id}>{mailbox.address}</span>)}</div> : <span className="help">{m.noMailbox()}</span>}</td>
          <td><button type="button" disabled={Boolean(editing) || openingSelf} aria-label={m.editMailboxes({ user: user.name || user.email || user.userId })} onClick={() => edit(user)}>{m.edit()}</button>
            {noticeTenant?.mailOrigin && user.email && user.mailboxes.length > 0 && <button type="button"
              disabled={Boolean(editing)} onClick={() => setNotice(user)}>{m.previewMailboxNotice()}</button>}</td>
        </tr>)}</tbody>
      </table>
    </div>
    {loading && <p role="status">{m.loadingUsers()}</p>}
    {!loading && users.length === 0 && <p>{m.noUsers()}</p>}
    {paging}
    {notice && noticeTenant && <MailboxNoticePanel key={notice.userId} api={api} tenant={noticeTenant}
      sender={noticeSender} viewerId={userId} recipient={notice} close={() => setNotice(null)} />}
    {editing && <form className="grant-editor" onSubmit={save}>
      <div className="grant-heading">
        <div><h4 ref={editorHeading} tabIndex={-1}>{m.mailboxesFor({ user: editing.name || editing.email || editing.userId })}</h4>
          {editing.email && editing.name && <p className="help">{editing.email}</p>}</div>
        {mailboxes.length > 0 && <button type="button" disabled={saving || mailboxes.every(({ id }) => grants.some(({ mailboxId }) => mailboxId === id))}
          onClick={() => setGrants(withAllMailboxes)}>{m.addAllCurrentMailboxes()}</button>}
      </div>
      <p className="help">{m.mailboxRightsHelp()}</p>
      <output className="grant-count" aria-live="polite">{m.assignedMailboxCount({ assigned: grants.length, total: mailboxes.length })}</output>
      {mailboxes.length === 0 && <p>{m.addMailboxFirst()}</p>}
      {mailboxes.map((mailbox) => {
        const grant = grants.find(({ mailboxId }) => mailboxId === mailbox.id);
        return <fieldset key={mailbox.id} disabled={saving}>
          <legend>{mailbox.name} · {mailbox.address}</legend>
          <label className="check"><input type="checkbox" checked={Boolean(grant)} onChange={(event) => {
            setGrants(event.target.checked ? [...grants, { mailboxId: mailbox.id, manage: false, sendAs: [] }] : grants.filter(({ mailboxId }) => mailboxId !== mailbox.id));
          }} />{m.accessMessages()}</label>
          {grant && <><label className="check"><input type="checkbox" checked={grant.manage} onChange={(event) => changeGrant(mailbox.id, { manage: event.target.checked })} />{m.manageMailbox()}</label>
            {[mailbox.address, ...mailbox.aliases].map((address) => <label className="check" key={address}><input type="checkbox" checked={grant.sendAs.includes(address)} onChange={(event) => changeGrant(mailbox.id, {
              sendAs: event.target.checked ? [...grant.sendAs, address] : grant.sendAs.filter((item) => item !== address),
            })} />{m.sendAs({ address })}</label>)}</>}
        </fieldset>;
      })}
      <div className="actions grant-actions"><button className="primary" disabled={saving}>{m.savePermissions()}</button><button type="button" disabled={saving} onClick={() => setEditing(null)}>{m.cancel()}</button>
        {error && <button type="button" disabled={saving} onClick={() => void load().then((rows) => { setUsers(rows); const next = rows.find(({ userId }) => userId === editing.userId); if (next) edit(next); else setEditing(null); }).catch((reason) => reportError(reason))}>{m.reloadSettings()}</button>}</div>
    </form>}
  </section>;
}
