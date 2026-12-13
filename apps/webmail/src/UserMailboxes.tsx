import { useNotice } from './notice';
import { m } from './paraglide/messages.js';
import { useEffect, useState, type FormEvent } from 'react';
import type { AdminData, MailApi } from './api';

type Grant = { mailboxId: string; manage: boolean; sendAs: string[] };
type UserRow = { userId: string; name: string | null; email: string | null; revision: string;
  mailboxes: { id: string; name: string; address: string; manage: boolean; sendAs: string[] }[] };
const PAGE_SIZE = 30;

export function UserMailboxes({ api, organization, mailboxes, onSaved }: { api: MailApi; organization: number;
  mailboxes: AdminData['mailboxes']; onSaved: () => Promise<void> }) {
  const [queryInput, setQueryInput] = useState('');
  const [query, setQuery] = useState('');
  const [page, setPage] = useState(0);
  const [users, setUsers] = useState<UserRow[]>([]);
  const [editing, setEditing] = useState<UserRow | null>(null);
  const [grants, setGrants] = useState<Grant[]>([]);
  const [error, setError, reportError] = useNotice();
  const [loading, setLoading] = useState(false);
  const [saving, setSaving] = useState(false);

  function load() {
    return api.call<UserRow[]>('organization_users', { organization, query, limit: PAGE_SIZE, offset: page * PAGE_SIZE });
  }
  useEffect(() => {
    let current = true;
    setLoading(true);
    setError();
    void load().then((rows) => { if (current) setUsers(rows); }).catch((reason) => { if (current) reportError(reason); })
      .finally(() => { if (current) setLoading(false); });
    return () => { current = false; };
  }, [api, organization, query, page]);

  function edit(row: UserRow) {
    setEditing(row);
    setError();
    setGrants(row.mailboxes.map(({ id, manage, sendAs }) => ({ mailboxId: id, manage, sendAs })));
  }

  function changeGrant(mailboxId: string, change: Partial<Grant>) {
    setGrants((current) => current.map((grant) => grant.mailboxId === mailboxId ? { ...grant, ...change } : grant));
  }

  async function save(event: FormEvent) {
    event.preventDefault();
    if (!editing) return;
    setSaving(true);
    setError();
    try {
      const updated = await api.call<UserRow>('user_mailboxes', {
        organization, userId: editing.userId, expectedRevision: editing.revision, grants,
      });
      setUsers((current) => current.map((user) => user.userId === updated.userId ? updated : user));
      setEditing(null);
      await onSaved();
    } catch (reason) { reportError(reason); }
    finally { setSaving(false); }
  }

  return <section className="user-mailboxes" aria-labelledby="user-mailboxes-heading">
    <h3 id="user-mailboxes-heading">{m.userMailboxes()}</h3>
    <form className="actions user-search" onSubmit={(event) => { event.preventDefault(); setQuery(queryInput.trim()); setPage(0); setEditing(null); }}>
      <label>{m.findUser()}<input type="search" value={queryInput} onChange={(event) => setQueryInput(event.target.value)} placeholder={m.nameOrEmail()} /></label><button>{m.search()}</button>
    </form>
    {error && <p className="error" role="alert">{error}</p>}
    <div className="user-mailbox-grid">
      <table><thead><tr><th scope="col">{m.user()}</th><th scope="col">{m.mailboxes()}</th><th scope="col">{m.permissions()}</th></tr></thead>
        <tbody>{users.map((user) => <tr key={user.userId}>
          <td><strong>{user.name || user.email || m.user()}</strong>{user.email && user.name ? <small>{user.email}</small> : null}</td>
          <td>{user.mailboxes.length ? <div className="chips">{user.mailboxes.map((mailbox) => <span className="chip" key={mailbox.id}>{mailbox.address}</span>)}</div> : <span className="help">{m.noMailbox()}</span>}</td>
          <td><button type="button" aria-label={m.editMailboxes({ user: user.name || user.email || user.userId })} onClick={() => edit(user)}>{m.edit()}</button></td>
        </tr>)}</tbody>
      </table>
    </div>
    {loading && <p role="status">{m.loadingUsers()}</p>}
    {!loading && users.length === 0 && <p>{m.noUsers()}</p>}
    {(page > 0 || users.length === PAGE_SIZE) && <div className="actions"><button type="button" disabled={loading || page === 0} onClick={() => setPage(page - 1)}>{m.previous()}</button><button type="button" disabled={loading || users.length !== PAGE_SIZE} onClick={() => setPage(page + 1)}>{m.next()}</button></div>}
    {editing && <form className="grant-editor" onSubmit={save}>
      <h4>{m.mailboxesFor({ user: editing.name || editing.email || editing.userId })}</h4>
      {mailboxes.length === 0 && <p>{m.addMailboxFirst()}</p>}
      {mailboxes.map((mailbox) => {
        const grant = grants.find(({ mailboxId }) => mailboxId === mailbox.id);
        return <fieldset key={mailbox.id} disabled={saving}>
          <legend>{mailbox.name} · {mailbox.address}</legend>
          <label className="check"><input type="checkbox" checked={Boolean(grant)} onChange={(event) => {
            setGrants(event.target.checked ? [...grants, { mailboxId: mailbox.id, manage: false, sendAs: [] }] : grants.filter(({ mailboxId }) => mailboxId !== mailbox.id));
          }} />{m.readMailbox()}</label>
          {grant && <><label className="check"><input type="checkbox" checked={grant.manage} onChange={(event) => changeGrant(mailbox.id, { manage: event.target.checked })} />{m.manageMailbox()}</label>
            {[mailbox.address, ...mailbox.aliases].map((address) => <label className="check" key={address}><input type="checkbox" checked={grant.sendAs.includes(address)} onChange={(event) => changeGrant(mailbox.id, {
              sendAs: event.target.checked ? [...grant.sendAs, address] : grant.sendAs.filter((item) => item !== address),
            })} />{m.sendAs({ address })}</label>)}</>}
        </fieldset>;
      })}
      <div className="actions"><button className="primary" disabled={saving}>{m.savePermissions()}</button><button type="button" disabled={saving} onClick={() => setEditing(null)}>{m.close()}</button>
        <button type="button" disabled={saving} onClick={() => void load().then((rows) => { setUsers(rows); const next = rows.find(({ userId }) => userId === editing.userId); if (next) edit(next); else setEditing(null); }).catch((reason) => reportError(reason))}>{m.reloadSettings()}</button></div>
    </form>}
  </section>;
}
