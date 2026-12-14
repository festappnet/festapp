import { m } from './paraglide/messages.js';

export function MailboxTransportInfo() {
  return <details className="mailbox-transport-info">
    <summary aria-label={m.mailboxTransportInfo()}><span aria-hidden="true">i</span></summary>
    <p>{m.mailboxTransportDisabled()}</p>
  </details>;
}
