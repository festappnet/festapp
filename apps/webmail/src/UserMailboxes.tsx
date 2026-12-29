import { useNotice } from './notice';
import { m } from './paraglide/messages.js';
import { useEffect, useMemo, useRef, useState, type FormEvent } from 'react';
import type { AdminData, LoginOrganization, MailApi, Mailbox } from './api';
import { MailboxNoticePanel } from './MailboxNoticePanel';
import { foldMailSearch } from './mailSearch';

type Grant = { mailboxId: string; manage: boolean; sendAs: string[] };
type UserRow = { userId: string; total?: number; organizationAdmin?: boolean; name: string | null; email: string | null; revision: string;
  mailboxes: { id: string; name: string; address: string; manage: boolean; sendAs: string[] }[] };
const PAGE_SIZE = 30;
const DIRECTORY_BATCH_SIZE = 100;
const MIN_SEARCH_LENGTH = 2;
const SEARCH_PAUSE_MS = 250;

export function UserMailboxes({ api, organization, userId, mailboxes, onSaved, noticeTenant, noticeSender, directoryRequest }: { api: MailApi; organization: number; userId: string;
  directoryRequest: number;
  mailboxes: AdminData['mailboxes']; noticeTenant?: LoginOrganization; noticeSender?: Mailbox; onSaved: () => Promise<void> }) {
  const [directory, setDirectory] = useState(directoryRequest > 0);
  const [query, setQuery] = useState('');
  const [appliedQuery, setAppliedQuery] = useState('');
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
    setQuery('');
    setAppliedQuery('');
    setPage(0);
  }, [directoryRequest]);

  useEffect(() => {
    const controller = new AbortController();
    setLoading(true);
    void (async () => {
      const byId = new Map<string, UserRow>();
      for (let offset = 0; ; offset += DIRECTORY_BATCH_SIZE) {
        const batch = await api.call<UserRow[]>('mail_admin_directory',
          { organization, limit: DIRECTORY_BATCH_SIZE, offset }, controller.signal);
        for (const row of batch) byId.set(row.userId, row);
        if (batch.length < DIRECTORY_BATCH_SIZE || (batch[0]?.total ?? Infinity) <= offset + batch.length) break;
      }
      if (!controller.signal.aborted) setUsers([...byId.values()]);
    })().catch((reason) => {
      if (!controller.signal.aborted) { setUsers([]); reportError(reason); }
    }).finally(() => {
      if (!controller.signal.aborted) setLoading(false);
    });
    return () => controller.abort();
  }, [api, organization, refresh]);

  useEffect(() => {
    const term = query.trim();
    if (term.length < MIN_SEARCH_LENGTH) return;
    const timeout = window.setTimeout(() => {
      setAppliedQuery(term);
      setPage(0);
    }, SEARCH_PAUSE_MS);
    return () => window.clearTimeout(timeout);
  }, [query]);

  const indexedUsers = useMemo(() => users.map((user) => ({
    user, key: foldMailSearch([user.name, user.email, user.userId].join(' ')),
  })), [users]);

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
    const own = users.find((row) => row.userId === userId);
    if (own) {
      edit(own, true);
      return;
    }
    setOpeningSelf(true);
    setError();
    try {
      const [row] = await api.call<UserRow[]>('organization_users', { organization, query: userId, limit: 1 });
      if (row?.userId === userId) edit(row, true);
      else setError(m.selfNotMember);
    } catch (reason) { reportError(reason); }
    finally { setOpeningSelf(false); }
  }

  function searchDirectory(value: string) {
    setQuery(value);
    if (value.trim().length < MIN_SEARCH_LENGTH) {
      setAppliedQuery('');
      setPage(0);
    }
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

  // The paged RPC returns assigned users first. Search and table paging use
  // the complete authorized snapshot, without reordering it.
  const terms = foldMailSearch(appliedQuery).split(/\s+/).filter(Boolean);
  const results = indexedUsers.filter(({ user, key }) =>
    (directory ? user.organizationAdmin : user.mailboxes.length > 0) && terms.every((term) => key.includes(term)));
  const lastPage = Math.max(0, Math.ceil(results.length / PAGE_SIZE) - 1);
  const currentPage = Math.min(page, lastPage);
  const firstIndex = currentPage * PAGE_SIZE;
  const visibleUsers = results.slice(firstIndex, firstIndex + PAGE_SIZE).map(({ user }) => user);
  const paging = lastPage > 0 && <div className="actions">
    <button type="button" disabled={loading || currentPage === 0} onClick={() => setPage(currentPage - 1)}>{m.previous()}</button>
    <button type="button" disabled={loading || currentPage >= lastPage} onClick={() => setPage(currentPage + 1)}>{m.next()}</button>
  </div>;

  function switchList(next: boolean) {
    setError();
    if (directory === next) return;
    setDirectory(next);
    setPage(0);
    setQuery('');
    setAppliedQuery('');
  }

  return <section className="user-mailboxes settings-content" aria-label={m.userMailboxes()}>
    {error && !editing && <p className="error" role="alert">{error}</p>}
    {!editing && !notice && <>
    <div className="access-tools">
      <div className="access-choice" role="group" aria-label={m.userMailboxes()}>
        <button type="button" aria-pressed={!directory} onClick={() => switchList(false)}>{m.accessList()}</button>
        <button type="button" aria-pressed={directory} onClick={() => switchList(true)}>{m.orgDirectory()}</button>
      </div>
      {mailboxes.length > 0 && <details className="access-more">
        <summary>{m.accessMore()}</summary>
        <button type="button" disabled={saving || loading || openingSelf}
          onClick={() => void editOwnMailboxes()}>{m.addAllOwnMailboxes()}</button>
      </details>}
    </div>
    <p className="help">{directory ? m.directoryScope() : m.userMailboxHelp()}</p>
    <div role="search" aria-label={m.findUser()} className="actions user-search">
      <label>{m.findUser()}<input ref={userSearch} type="search" value={query} onChange={(event) => searchDirectory(event.target.value)} placeholder={m.nameOrEmail()} /></label>
      {query && <button type="button" onClick={() => { searchDirectory(''); userSearch.current?.focus(); }}>{m.clearSearch()}</button>}
    </div>
    {!loading && !error && visibleUsers.length > 0 && directory && <output aria-live="polite">
      {m.userDirectoryRange({ first: firstIndex + 1, last: firstIndex + visibleUsers.length, total: results.length })}
    </output>}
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
          <td><button type="button" aria-label={m.editMailboxes({ user: user.name || user.email || user.userId })} onClick={() => edit(user)}>{m.edit()}</button>
            {noticeTenant?.mailOrigin && user.email && user.mailboxes.length > 0 && <button type="button"
              onClick={() => setNotice(user)}>{m.previewMailboxNotice()}</button>}</td>
        </tr>)}</tbody>
      </table>
    </div>}
    {loading && <p role="status">{m.loadingUsers()}</p>}
    {!loading && error && users.length === 0 && <button type="button" onClick={() => {
      setError(); setRefresh((value) => value + 1);
    }}>{m.reloadSettings()}</button>}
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
            {[mailbox.address, ...mailbox.aliases].map((address) => {
              const inherited = grant.manage && address !== mailbox.address;
              return <label className="check" key={address}><input type="checkbox"
                checked={inherited || grant.sendAs.includes(address)} disabled={inherited}
                onChange={(event) => changeGrant(mailbox.id, {
                  sendAs: event.target.checked ? [...grant.sendAs, address] : grant.sendAs.filter((item) => item !== address),
                })} />{m.sendAs({ address })}</label>;
            })}</>}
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
