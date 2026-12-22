import type { Check, Delivery } from './delivery';
import { useEffect, useId, useRef, useState, type ComponentProps, type ReactNode } from 'react';
import { replyRecipients, visibleBcc, type MailApi, type Mailbox, type Message, type MessageSender } from './api';
import type { ReplyAction } from './draftWindows';
import { MailIcon, type MailIconName } from './MailIcon';
import { m } from './paraglide/messages.js';

function isIncoming(mail: Message) {
  return mail.status === 'received' || (mail.status === 'imported' && !['sent', 'drafts'].includes(mail.folder));
}

function Action({ icon, label, labeled, ...props }: ComponentProps<'button'> & { icon: MailIconName; label: string; labeled?: boolean }) {
  return <button type="button" className="reader-action" data-action={icon} aria-label={label} title={label} {...props}>
    <MailIcon name={icon} filled={props['aria-pressed'] === true} />{labeled && <span>{label}</span>}
  </button>;
}

export function ReaderToolbar({ mail, mailbox, folders, close, update, multiple, children }: {
  mail: Message; mailbox: Mailbox; folders: [string, string][]; close: () => void; multiple: boolean; children?: ReactNode;
  update: (ids: string[], fields: Partial<Message>, closeThread?: boolean) => Promise<void>;
}) {
  const [expanded, setExpanded] = useState(false);
  const trigger = useRef<HTMLButtonElement>(null);
  const panelId = useId();
  const more = useRef<HTMLDivElement>(null);
  useEffect(() => {
    if (!expanded) return;
    function dismiss(event: Event) {
      if (event.target instanceof Node && !more.current?.contains(event.target)) setExpanded(false);
    }
    document.addEventListener('pointerdown', dismiss);
    document.addEventListener('focusin', dismiss);
    return () => {
      document.removeEventListener('pointerdown', dismiss);
      document.removeEventListener('focusin', dismiss);
    };
  }, [expanded]);
  const draft = mail.status === 'draft';
  const movable = !draft && mail.folder !== 'outbox';
  const canReportPhishing = isIncoming(mail);
  const restore = ['archive', 'trash', 'spam'].includes(mail.folder);
  const targets = movable ? folders.filter(([folder]) => folder !== mail.folder) : [];
  const availableLabels = mailbox.labels.filter((label) => !mail.labels.includes(label));
  function collapse() {
    setExpanded(false);
    trigger.current?.focus();
  }
  function move(folder: string) {
    if (expanded) collapse();
    void update([mail.id], { folder }, true);
  }
  return <header className="panel-heading thread-heading">
    <Action icon="back" label={m.backToMail()} onClick={close} />
    <div className="reader-tools" role="group" aria-label={m.messageActionsFor({ sender: mail.from })}>
      {movable && !restore && <Action icon="archive" label={m.archive()} onClick={() => move('archive')} />}
      {restore && (!draft || mail.folder === 'trash') &&
        <Action icon="inbox" label={draft ? m.restoreToDrafts() : m.moveToInbox()} onClick={() => move('inbox')} />}
      {mail.folder !== 'outbox' && mail.folder !== 'trash' && <Action icon="trash" label={m.trash()} onClick={() => move('trash')} />}
      <Action icon="unread" label={m.markUnread()} onClick={() => void update([mail.id], { read: false }, true)} />
      <Action icon="star" label={mail.starred ? m.unstar() : m.star()} aria-pressed={mail.starred}
        onClick={() => void update([mail.id], { starred: !mail.starred })} />
      {(canReportPhishing || targets.length > 0 || availableLabels.length > 0 || mail.labels.length > 0) && <div ref={more} className="reader-more"
        onKeyDown={(event) => {
          if (expanded && event.key === 'Escape') { event.preventDefault(); collapse(); }
        }}>
        <Action ref={trigger} icon="more" label={m.moreMessageActions()} aria-expanded={expanded}
          aria-controls={panelId} onClick={() => { trigger.current?.focus(); setExpanded(!expanded); }} />
        <div id={panelId} hidden={!expanded} className="reader-options">
          {movable && mail.folder !== 'spam' && <button type="button" onClick={() => move('spam')}>
            <MailIcon name="spam" />{m.moveToSpam()}</button>}
          {canReportPhishing && <a href="https://abuse.cloudflare.com/" target="_blank" rel="noopener noreferrer" onClick={collapse}>
            <MailIcon name="spam" />{m.reportPhishingOnCloudflare()}</a>}
          {targets.length > 0 && <select aria-label={m.moveToFolder()} value=""
            onChange={(event) => { if (event.target.value) move(event.target.value); }}>
            <option value="">{m.moveToFolder()}</option>
            {targets.map(([key, title]) => <option key={key} value={key}>{title}</option>)}
          </select>}
          {(availableLabels.length > 0 || mail.labels.length > 0) && <select aria-label={m.messageLabels()} value="" onChange={(event) => {
            const label = event.target.value;
            if (!label) return;
            collapse();
            const labels = mail.labels.includes(label) ? mail.labels.filter((item) => item !== label) : [...mail.labels, label];
            void update([mail.id], { labels });
          }}>
            <option value="">{m.messageLabels()}</option>
            {availableLabels.length > 0 && <optgroup label={m.addLabel()}>
              {availableLabels.map((label) => <option key={label}>{label}</option>)}
            </optgroup>}
            {mail.labels.length > 0 && <optgroup label={m.removeMessageLabel()}>
              {mail.labels.map((label) => <option key={label}>{label}</option>)}
            </optgroup>}
          </select>}
        </div>
      </div>}
    </div>
    {children}
    {multiple && <span className="reader-target" title={m.messageActionsFor({ sender: mail.from })}>{mail.from}</span>}
  </header>;
}

export function initials(from: string) {
  const words = from.split(/[<@]/u)[0].split(/[^\p{L}\p{N}]+/u).filter(Boolean);
  return words.slice(0, 2).map((word) => Array.from(word)[0]).join('').toLocaleUpperCase() || '@';
}

export function senderLabel(sender: MessageSender) {
  return sender.sentByViewer ? m.senderMe() : sender.fromName?.trim() || sender.from;
}

export function senderDetails(sender: MessageSender) {
  const label = senderLabel(sender);
  return label && sender.from && label !== sender.from ? `${label} <${sender.from}>` : label;
}

type ReplyProps = {
  mail: Message; mailbox: Mailbox; reply: (mode: ReplyAction) => void;
  forward: () => void; copying: boolean;
};

export function ReplyActions({ mail, mailbox, reply, forward, copying, labeled }: ReplyProps & { labeled?: boolean }) {
  const readOnly = !mailbox.sendAs.length || Boolean(mailbox.transportDisabled);
  if (mail.status === 'draft' || (readOnly && !labeled)) return null;
  const targets = replyRecipients(mailbox, mail);
  const canReply = !readOnly && targets.to.length > 0;
  return <>
    {labeled && readOnly && <p>{mailbox.transportDisabled ? m.mailboxTransportDisabled() : m.mailboxSendDenied()}</p>}
    {labeled && !readOnly && !canReply && <p>{m.noReplyRecipient()}</p>}
    {(labeled || canReply) && <Action icon="reply" label={m.reply()} labeled={labeled} disabled={!canReply} onClick={() => reply('reply')} />}
    {!readOnly && targets.cc.length > 0 && <Action icon="replyAll" label={m.replyAll()} labeled={labeled} onClick={() => reply('all')} />}
    <Action icon="forward" label={m.forward()} labeled={labeled} disabled={readOnly || copying} onClick={forward} />
  </>;
}

type SenderProfile = { name: string | null; events: { title: string; role: 'participant' | 'volunteer' }[] };

function SenderDetails({ api, mailboxId, messageId }: { api: MailApi; mailboxId: string; messageId: string }) {
  const [profile, setProfile] = useState<SenderProfile | null | 'error'>();
  useEffect(() => {
    const controller = new AbortController();
    const { signal } = controller;
    setProfile(undefined);
    void api.call<SenderProfile | null>('sender_profile', { mailboxId, messageId }, signal)
      .then((result) => { if (!signal.aborted) setProfile(result); })
      .catch(() => { if (!signal.aborted) setProfile('error'); });
    return () => controller.abort();
  }, [api, mailboxId, messageId]);

  return <div role="status" className="reader-details">
    {profile === undefined ? m.loading() : profile === 'error' ? m.operationFailed() : !profile ? m.noSenderProfile() : <>
      {profile.name && <strong dir="auto">{profile.name}</strong>}
      <ul>{profile.events.map((event, index) => <li key={index}>
        <bdi>{event.title}</bdi> - {event.role === 'volunteer' ? m.senderVolunteer() : m.senderParticipant()}
      </li>)}</ul>
    </>}
  </div>;
}

function DeliveryDetails({ api, mail }: { api: MailApi; mail: Message }) {
  const [delivery, setDelivery] = useState<Delivery>();
  useEffect(() => {
    const request = new AbortController();
    api.delivery(mail.mailboxId, mail.id, request.signal).catch(() => ({})).then(result => {
      if (!request.signal.aborted) setDelivery(result);
    });
    return () => request.abort();
  }, [api, mail.mailboxId, mail.id]);

  if (!delivery?.recipient) return <div><dt>{m.deliveryDetails()}</dt>
    <dd role="status">{delivery ? m.deliveryUnavailable() : m.loading()}</dd></div>;

  const { recipient, spf, dkim, dmarc } = delivery;
  const hiddenAddress = ![...mail.to, ...mail.cc].some(address => address.toLowerCase() === recipient.toLowerCase());
  const labels = {
    pass: m.authPass, fail: m.authFail, softfail: m.authSoftfail, neutral: m.authNeutral,
    none: m.authNone, temperror: m.authTemporary, permerror: m.authError, policy: m.authPolicy,
  };
  function result(check?: Check) {
    return check ? <>{labels[check.status]()} {check.domain && <bdi>{check.domain}</bdi>}</> : m.authUnavailable();
  }
  return <>
    <div><dt>{m.deliveredTo()}</dt><dd><bdi>{recipient}</bdi>
      {hiddenAddress && <small>{m.deliveryDifference()}</small>}</dd></div>
    {spf || dkim || dmarc ? <>
      <div><dt>{m.mailFromDomain()}</dt><dd>{result(spf)}</dd></div>
      <div><dt>{m.signatureDomain()}</dt><dd>{result(dkim)}</dd></div>
      <div><dt>{m.senderAlignment()}</dt><dd>{result(dmarc)}<small>{m.authCaution()}</small></dd></div>
    </> : <div><dt>{m.senderVerification()}</dt><dd>{m.authUnavailable()}</dd></div>}
  </>;
}

export function MessageHeader({ api, mail, mailbox, timestamp, reply, forward, copying, download }: ReplyProps & {
  api: MailApi;
  timestamp: string; download: () => void;
}) {
  const [expanded, setExpanded] = useState(false);
  const detailsId = useId();
  const profileId = useId();
  const [showProfile, setShowProfile] = useState(false);
  const incoming = isIncoming(mail);
  const sender = senderLabel(mail);
  const summary = mail.to.length ? mail.to : mail.cc;
  const fields: [string, string[]][] = [
    [m.from(), [mail.from]], [m.to(), mail.to], [m.cc(), mail.cc], [m.bcc(), visibleBcc(mailbox, mail)],
    [m.replyAddress(), mail.replyTo ?? []],
  ];
  return <header className="mail-meta">
    <span className="reader-avatar" aria-hidden="true">{initials(sender)}</span>
    <div className="reader-identity">
      <div className="reader-sender">
        <strong dir="auto" title={senderDetails(mail)}>{sender}</strong>
        {incoming && <button type="button" className="sender-profile-link" aria-expanded={showProfile}
          aria-controls={profileId} onClick={() => setShowProfile(!showProfile)}>{m.senderProfile()}</button>}
      </div>
      <button type="button" className="reader-recipients" aria-expanded={expanded} aria-controls={detailsId}
        aria-label={m.messageDetails()} title={m.messageDetails()} onClick={() => setExpanded(!expanded)}>
        <span>{summary.length ? <>{mail.to.length ? m.to() : m.cc()} <bdi>{summary.join(', ')}</bdi></> : m.messageDetails()}</span>
        <MailIcon name="chevron" />
      </button>
    </div>
    <div className="reader-context">
      <time dateTime={mail.date}>{timestamp}</time>
      <div className="reply">
        <ReplyActions mail={mail} mailbox={mailbox} reply={reply} forward={forward} copying={copying} />
        {['received', 'imported'].includes(mail.status ?? '') &&
          <Action icon="download" label={m.downloadOriginal()} onClick={download} />}
      </div>
    </div>
    {incoming && <div id={profileId} className="sender-profile" hidden={!showProfile}>
      {showProfile && <SenderDetails key={mailbox.id + mail.id} api={api} mailboxId={mailbox.id} messageId={mail.id} />}
    </div>}
    <dl className="reader-details" id={detailsId} hidden={!expanded}>
      {expanded && fields.filter(([, values]) => values.length).map(([label, values]) =>
        <div key={label}><dt>{label}</dt><dd dir="auto">{values.join(', ')}</dd></div>)}
      {expanded && incoming && <DeliveryDetails api={api} mail={mail} />}
    </dl>
  </header>;
}
