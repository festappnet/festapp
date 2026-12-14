import { useNotice } from './notice';
import { m } from './paraglide/messages.js';
import { useEffect, useRef, useState, type FormEvent } from 'react';
import type { AdminData, LoginOrganization, MailApi, Mailbox } from './api';
import { MailboxNoticePanel } from './MailboxNoticePanel';

type Grant = { mailboxId: string; manage: boolean; sendAs: string[] };
type UserRow = { userId: string; total?: number; name: string | null; email: string | null; revision: string;
  mailboxes: { id: string; name: string; address: string; manage: boolean; sendAs: string[] }[] };
const PAGE_SIZE = 30;

export function UserMailboxes({ api, organization, userId, mailboxes, onSaved, noticeTenant, noticeSender, active, directoryRequest }: { api: MailApi; organization: number; userId: string;
  active: boolean; directoryRequest: number;
  mailboxes: AdminData['mailboxes']; noticeTenant?: LoginOrganization; noticeSender?: Mailbox; onSaved: () => Promise<void> }) {
  const [directory, setDirectory] = useState(directoryRequest > 0);
  const [queryInput, setQueryInput] = useState('');
  const [query, setQuery] = useState('');
  const [page, setPage] = useState(0);
  const [users, setUsers] = useState<UserRow[]>([]);
  const [refresh, setRefresh] = useState(0);
  const [notice, setNotice] = useState<UserRow | null>(null);
  const [editing, setEditing] = useState<UserRow | null>(null);
  const [grants, setGrants] = useState<Grant[]>([]);
  const [error, setError, reportError] = useNotice();
  const [loading, setLoading] = useState(true);
  const [saving, setSaving] = useState(false);
  const [openingSelf, setOpeningSelf] = useState(false);
  const userSearch = useRef<HTMLInputElement>(null);
  const editorHeading = useRef<HTMLHeadingElement>(null);

  const hadDetail = useRef(false);
  useEffect(() => {
    if (editing) editorHeading.current?.focus();
    else if (!notice && hadDetail.current) userSearch.current?.focus({ preventScroll: true });
    hadDetail.current = Boolean(editing || notice);
  }, [editing?.userId, notice]);

  useEffect(() => {
    if (!directoryRequest) return;
    setDirectory(true);
    setQueryInput('');
    setQuery('');
    setPage(0);
  }, [directoryRequest]);

  function load() {
    return api.call<UserRow[]>('organization_users', { organization, query, limit: PAGE_SIZE + 1, offset: page * PAGE_SIZE });
  }
  useEffect(() => {
    if (!active) return;
    let current = true;
    setLoading(true);
    setUsers([]);
    void load().then((rows) => { if (current) setUsers(rows); }).catch((reason) => { if (current) reportError(reason); })
      .finally(() => { if (current) setLoading(false); });
    return () => { current = false; };
  }, [active, api, organization, query, page, refresh]);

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
    if (!editing || saving) return;
    setSaving(true);
    setError();
    try {
      await api.call<UserRow>('user_mailboxes', {
        organization, userId: editing.userId, expectedRevision: editing.revision, grants,
      });
      // A changed grant can move the user across pages.
      setPage(0);
      setRefresh((value) => value + 1);
      await onSaved();
      setEditing(null);
    } catch (reason) { reportError(reason); }
    finally { setSaving(false); }
  }

  // The SQL directory puts accounts with grants first, before LIMIT/OFFSET.
  // Its total counts every matching account, never the number of grants.
  const results = directory ? users : users.filter((user) => user.mailboxes.length > 0);
  const visibleUsers = results.slice(0, PAGE_SIZE);
  const total = directory ? users[0]?.total : undefined;
  const paging = (page > 0 || results.length > PAGE_SIZE) && <div className="actions">
    <button type="button" disabled={openingSelf || loading || page === 0} onClick={() => setPage(page - 1)}>{m.previous()}</button>
    <button type="button" disabled={openingSelf || loading || results.length <= PAGE_SIZE} onClick={() => setPage(page + 1)}>{m.next()}</button>
  </div>;

  function switchList(next: boolean) {
    setError();
    if (directory === next) return;
    setDirectory(next);
    setPage(0);
    setQueryInput('');
    setQuery('');
  }

  return <section className="user-mailboxes settings-content" aria-label={m.userMailboxes()}>
    {error && !editing && <p className="error" role="alert">{error}</p>}
    {!editing && !notice && <>
    <div className="access-tools">
      <div className="access-choice" role="group" aria-label={m.userMailboxes()}>
        <button type="button" disabled={openingSelf} aria-pressed={!directory} onClick={() => switchList(false)}>{m.accessList()}</button>
        <button type="button" disabled={openingSelf} aria-pressed={directory} onClick={() => switchList(true)}>{m.orgDirectory()}</button>
      </div>
      {mailboxes.length > 0 && <details className="access-more">
        <summary>{m.accessMore()}</summary>
        <button type="button" disabled={saving || openingSelf}
          onClick={() => void editOwnMailboxes()}>{m.addAllOwnMailboxes()}</button>
      </details>}
    </div>
    <p className="help">{directory ? m.directoryScope() : m.userMailboxHelp()}</p>
    <form className="actions user-search" onSubmit={(event) => { event.preventDefault(); setError(); setQuery(queryInput.trim()); setRefresh((value) => value + 1); setPage(0); setNotice(null); }}>
      <label>{m.findUser()}<input ref={userSearch} type="search" value={queryInput} disabled={openingSelf} onChange={(event) => setQueryInput(event.target.value)} placeholder={m.nameOrEmail()} /></label><button disabled={openingSelf}>{m.search()}</button>
      {query && <button type="button" disabled={openingSelf} onClick={() => {
        setError(); setQueryInput(''); setQuery(''); setPage(0);
      }}>{m.clearSearch()}</button>}
    </form>
    {total !== undefined && <output>{m.userDirectoryRange({ first: page * PAGE_SIZE + 1, last: page * PAGE_SIZE + visibleUsers.length, total })}</output>}
    {visibleUsers.length > 0 && <div className="user-mailbox-grid">
      <table><thead><tr><th scope="col">{m.user()}</th><th scope="col">{m.mailboxes()}</th><th scope="col">{m.permissions()}</th></tr></thead>
        <tbody>{visibleUsers.map((user) => <tr key={user.userId}>
          <td><strong>{user.name || user.email || m.user()}</strong>
            {user.mailboxes.length > 0 && <div><strong className="access-label">{m.hasMailboxAccess()}</strong></div>}{user.email && user.name ? <small>{user.email}</small> : null}</td>
          <td>{user.mailboxes.length ? <div className="access-addresses">{user.mailboxes.map((mailbox) => <div key={mailbox.id}>
            <span>{mailbox.address}</span>
            <small>{[m.mailGrantBasic(), ...(mailbox.manage ? [m.mailGrantManage()] : []),
              ...mailbox.sendAs.map((address) => address === mailbox.address ? m.mailGrantSend() : m.mailGrantSender({ address }))].join(' · ')}</small>
          </div>)}</div> : <span className="help">{m.noMailbox()}</span>}</td>
          <td><button type="button" disabled={openingSelf} aria-label={m.editMailboxes({ user: user.name || user.email || user.userId })} onClick={() => edit(user)}>{m.edit()}</button>
            {noticeTenant?.mailOrigin && user.email && user.mailboxes.length > 0 && <button type="button"
              disabled={openingSelf} onClick={() => setNotice(user)}>{m.previewMailboxNotice()}</button>}</td>
        </tr>)}</tbody>
      </table>
    </div>}
    {loading && <p role="status">{m.loadingUsers()}</p>}
    {!loading && !error && !visibleUsers.length && <p>{directory ? m.noUsers() : m.noGrantedUsers()}</p>}
    {paging}
    </>}
    {notice && noticeTenant && <MailboxNoticePanel key={notice.userId} api={api} tenant={noticeTenant}
      sender={noticeSender} viewerId={userId} recipient={notice} close={() => setNotice(null)} />}
    {editing && <form className="grant-editor" onSubmit={save}>
      <div className="grant-heading">
        <div><h2 ref={editorHeading} tabIndex={-1}>{m.mailboxesFor({ user: editing.name || editing.email || editing.userId })}</h2>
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
      <div className="actions grant-actions">{error && <p className="error" role="alert">{error}</p>}<button className="primary" disabled={saving}>{m.savePermissions()}</button><button type="button" disabled={saving} onClick={() => { setError(); setEditing(null); }}>{m.cancel()}</button>
        {error && <button type="button" disabled={saving} onClick={async () => {
          setSaving(true);
          try {
            const rows = await api.call<UserRow[]>('organization_users', { organization, query: editing.userId, limit: 1 });
            const current = rows.find((row) => row.userId === editing.userId);
            await onSaved();
            if (current) edit(current);
            else { setEditing(null); setError(m.permissionsChanged); }
            setRefresh((value) => value + 1);
          } catch (reason) { reportError(reason); }
          finally { setSaving(false); }
        }}>{m.reloadSettings()}</button>}</div>
    </form>}
  </section>;
}
