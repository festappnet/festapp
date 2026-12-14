import { useEffect, useId, useRef, useState } from 'react';
import { blankDraft, type LoginOrganization, type MailApi, type Mailbox } from './api';
import { mailboxNotice, noticeGuide, queueMailboxNotice, type NoticeMailbox } from './mailboxNotice';
import { MailError, useNotice } from './notice';
import { m } from './paraglide/messages.js';

type NoticeUser = { userId: string; email: string | null; revision: string; mailboxes: NoticeMailbox[] };
type Destination = 'member' | 'test';

export function MailboxNoticePanel({ api, tenant, sender, viewerId, recipient, close }: {
  api: MailApi; tenant: LoginOrganization; sender?: Mailbox; viewerId: string; recipient: NoticeUser; close: () => void;
}) {
  const title = useId();
  const heading = useRef<HTMLHeadingElement>(null);
  useEffect(() => { heading.current?.focus(); }, []);
  const [delivered, setDelivered] = useState<Destination[]>([]);
  const [busy, setBusy] = useState(false);
  const [error, setError, reportError] = useNotice();
  const inFlight = useRef(false);
  const ids = useRef<Partial<Record<Destination, string>>>({});
  const notice = mailboxNotice(tenant, recipient.mailboxes);

  const from = tenant.mailboxNoticeSender ?? sender?.sendAs[0];
  const canSend = !!from && sender?.sendAs.includes(from);
  const guide = noticeGuide(tenant);
  const images = guide ? `img-src ${guide.login} ${guide.mailbox};` : '';
  const preview = `<!doctype html><meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; navigate-to 'none'; form-action 'none'; ${images}">` + notice.html;

  async function send(destination: Destination) {
    if (!sender || !from || !canSend || inFlight.current || delivered.includes(destination)) return;
    inFlight.current = true;
    setBusy(true);
    setError();
    try {
      const byId = async (id: string) => {
        const rows = await api.call<NoticeUser[]>('organization_users', { organization: tenant.id, query: id, limit: 1 });
        return rows.find((row) => row.userId === id);
      };
      const current = await byId(recipient.userId);
      if (!current || current.revision !== recipient.revision || !current.email || current.email !== recipient.email) throw new MailError(m.permissionsChanged);
      const addressed = destination === 'test' ? await byId(viewerId) : current;
      if (!addressed?.email) throw new MailError(m.permissionDenied);
      const draft = blankDraft(sender);
      ids.current[destination] ??= draft.id;
      await queueMailboxNotice(api, { ...draft, from, id: ids.current[destination]!, to: [addressed.email],
        ...mailboxNotice(tenant, current.mailboxes, destination === 'test') });
      setDelivered((previous) => [...previous, destination]);
    } catch (reason) { reportError(reason); }
    finally { inFlight.current = false; setBusy(false); }
  }

  return <section className="grant-editor mailbox-notice" aria-labelledby={title}>
    <h2 ref={heading} tabIndex={-1} id={title}>{m.previewMailboxNotice()}</h2>
    <p>{m.mailboxNoticeRecipient()} <strong>{recipient.email}</strong></p>
    {from && <p>{m.from()} <strong>{from}</strong></p>}
    <iframe title={notice.subject} sandbox="" referrerPolicy="no-referrer" srcDoc={preview} />
    {!canSend && <p className="help">{m.mailboxNoticeSenderMissing()}</p>}
    {error && <p className="error" role="alert">{error}</p>}
    {delivered.length > 0 && <p role="status">{m.mailboxNoticeQueued()}</p>}
    <div className="actions">
      <button type="button" disabled={!canSend || busy || delivered.includes('test')} onClick={() => void send('test')}>{m.mailboxNoticeSendTest()}</button>
      <button type="button" className="primary" disabled={!canSend || busy || delivered.includes('member')} onClick={() => void send('member')}>{m.mailboxNoticeSend()}</button>
      <button type="button" disabled={busy} onClick={close}>{m.close()}</button>
    </div>
  </section>;
}
