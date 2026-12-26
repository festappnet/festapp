import { messagePreview } from './markup';
import type { Check, Delivery } from './delivery';
import { useEffect, useId, useRef, useState, type ComponentProps } from 'react';
import { replyRecipients, visibleBcc, type MailApi, type Mailbox, type Message, type MessageSender } from './api';
import type { ReplyAction } from './draftWindows';
import { MailIcon, type MailIconName } from './MailIcon';
import { m } from './paraglide/messages.js';

function isIncoming(mail: Message) {
  return mail.direction ? mail.direction === 'incoming' : mail.status === 'received' || (mail.status === 'imported' && !['sent', 'drafts'].includes(mail.folder));
}

function Action({ icon, label, labeled, ...props }: ComponentProps<'button'> & { icon: MailIconName; label: string; labeled?: boolean }) {
  return <button type="button" className="reader-action" data-action={icon} aria-label={label} title={label} {...props}>
    <MailIcon name={icon} filled={props['aria-pressed'] === true} />{labeled && <span>{label}</span>}
  </button>;
}

export function ReaderToolbar({ mail, mailbox, folders, close, update, multiple }: {
  mail: Message; mailbox: Mailbox; folders: [string, string][]; close: () => void; multiple: boolean;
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
    {multiple && <span className="reader-target" title={m.messageActionsFor({ sender: senderDetails(mail) })}>{senderLabel(mail)}</span>}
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

export function ReplyActions({ mail, mailbox, reply, forward, copying, labeled, show = 'all' }: ReplyProps & { labeled?: boolean; show?: 'all' | 'reply' | 'other' }) {
  const readOnly = !mailbox.sendAs.length || Boolean(mailbox.transportDisabled);
  if (mail.status === 'draft' || (readOnly && !labeled)) return null;
  const targets = replyRecipients(mailbox, mail);
  const canReply = !readOnly && targets.to.length > 0;
  return <>
    {show === 'all' && labeled && readOnly && <p>{mailbox.transportDisabled ? m.mailboxTransportDisabled() : m.mailboxSendDenied()}</p>}
    {show === 'all' && labeled && !readOnly && !canReply && <p>{m.noReplyRecipient()}</p>}
    {show !== 'other' && (labeled || canReply) && <Action icon="reply" label={m.reply()} labeled={labeled} disabled={!canReply} onClick={() => reply('reply')} />}
    {show !== 'reply' && !readOnly && targets.cc.length > 0 && <Action icon="replyAll" label={m.replyAll()} labeled={labeled} onClick={() => reply('all')} />}
    {show !== 'reply' && <Action icon="forward" label={m.forward()} labeled={labeled} disabled={readOnly || copying} onClick={forward} />}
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

export function MessageHeader({ api, mail, mailbox, timestamp, shortDate, reply, forward, copying, download,
  open, current, bodyId, toggle, star, status }: ReplyProps & {
  api: MailApi; timestamp: string; shortDate: string; download: () => void;
  open: boolean; current: boolean; bodyId: string; toggle?: () => void; star: () => void; status?: string;
}) {
  const [expanded, setExpanded] = useState(false);
  const [showProfile, setShowProfile] = useState(false);
  const [showActions, setShowActions] = useState(false);
  const detailsId = useId();
  const profileId = useId();
  const actionsId = useId();
  const actionsTrigger = useRef<HTMLButtonElement>(null);
  const detailsTrigger = useRef<HTMLButtonElement>(null);
  const incoming = isIncoming(mail);
  const sender = senderLabel(mail);
  const firstRecipient = mail.to[0] ?? mail.cc[0];
  const recipientCount = new Set([...mail.to, ...mail.cc].map(address => address.toLowerCase())).size;
  const own = mail.sentByViewer === true;
  const outgoing = own || mail.direction === 'outgoing';
  const direction = own ? m.messageOwn() : outgoing ? m.messageOutgoing() : incoming ? m.messageIncoming() : undefined;
  const canDownload = ['received', 'imported'].includes(mail.status ?? '');
  const canSend = mail.status !== 'draft' && mailbox.sendAs.length > 0 && !mailbox.transportDisabled;
  const fields: [string, string[]][] = [
    [m.from(), [mail.from]], [m.to(), mail.to], [m.cc(), mail.cc], [m.bcc(), visibleBcc(mail)],
    [m.replyAddress(), mail.replyTo ?? []], [m.messageDate(), [timestamp]],
  ];
  const directionMark = direction && <span className={own ? 'mail-direction own-message-mark' : open ? 'mail-sr-only' : 'mail-direction'}
    role="img" aria-label={direction} title={direction}>
    <MailIcon name={outgoing ? 'send' : 'inbox'} />
  </span>;
  const senderName = <span className="reader-sender">
    {!own && directionMark}<strong title={senderDetails(mail)} dir="auto">{sender}</strong>{own && directionMark}
  </span>;
  function closeActions() {
    setShowActions(false);
    actionsTrigger.current?.focus();
  }
  return <header className="mail-meta" onKeyDown={(event) => {
    if (event.key !== 'Escape') return;
    if (showActions) { event.preventDefault(); closeActions(); }
    else if (expanded) { event.preventDefault(); setExpanded(false); detailsTrigger.current?.focus(); }
  }} onBlur={(event) => {
    if (!event.currentTarget.contains(event.relatedTarget)) setShowActions(false);
  }}>
    <div className="reader-identity">
      {toggle ? <button type="button" className="thread-summary" data-unread={!mail.read ? '' : undefined}
        aria-expanded={open} aria-controls={bodyId} aria-current={current || undefined}
        aria-label={open ? m.collapseSenderMessage({ sender }) : undefined}
        onClick={() => { setExpanded(false); setShowProfile(false); setShowActions(false); toggle(); }}>
        <MailIcon name="chevron" />
        <span className="thread-summary-copy">{senderName}
          {!open && <span className="thread-summary-line">
            <span className="thread-summary-preview">{messagePreview(mail.preview || mail.text, mail.html)}</span>
            {status && <span className="thread-summary-state">{status}</span>}
          </span>}
        </span>
      </button> : senderName}
      {open && !mail.summaryOnly && <button type="button" className="reader-recipients" ref={detailsTrigger}
        aria-expanded={expanded} aria-controls={detailsId} aria-label={m.messageDetails()} title={m.messageDetails()}
        onClick={() => setExpanded(!expanded)}>
        <span className="reader-recipient-preview">{firstRecipient ? <>{mail.to.length ? m.to() : m.cc()} <bdi>{firstRecipient}</bdi></> : m.messageDetails()}</span>
        {recipientCount > 1 && <span className="reader-recipient-count">{m.readerMoreRecipients({ count: recipientCount - 1 })}</span>}
        <MailIcon name="chevron" />
      </button>}
    </div>
    <div className="reader-context">
      <time dateTime={mail.date} aria-label={timestamp} title={timestamp}>{shortDate}</time>
      <Action icon="star" label={mail.starred ? m.unstar() : m.star()} aria-pressed={mail.starred} onClick={star} />
      {open && !mail.summaryOnly && <>
        <ReplyActions mail={mail} mailbox={mailbox} reply={reply} forward={forward} copying={copying} show="reply" />
        {(canSend || canDownload) && <div className="reader-more">
          <Action ref={actionsTrigger} icon="more" label={m.moreMessageActions()} aria-expanded={showActions}
            aria-controls={actionsId} onClick={() => setShowActions(!showActions)} />
          <div className="reader-options" id={actionsId} hidden={!showActions}>
            {canSend && <ReplyActions mail={mail} mailbox={mailbox} reply={(mode) => { closeActions(); reply(mode); }}
              forward={() => { closeActions(); forward(); }} copying={copying} labeled show="other" />}
            {canDownload && <Action icon="download" label={m.downloadOriginal()} labeled onClick={() => { closeActions(); download(); }} />}
          </div>
        </div>}
      </>}
    </div>
    <div id={detailsId} className="reader-details" hidden={!open || !expanded || mail.summaryOnly}>
      {open && expanded && !mail.summaryOnly && <>
        <dl>{fields.filter(([, values]) => values.some(Boolean)).map(([label, values]) =>
          <div key={label}><dt>{label}</dt><dd dir="auto">{values.join(', ')}</dd></div>)}
          {incoming && <DeliveryDetails api={api} mail={mail} />}
        </dl>
        {incoming && <>
          <button type="button" className="quiet" aria-expanded={showProfile} aria-controls={profileId}
            onClick={() => setShowProfile(!showProfile)}>{m.senderProfile()}</button>
          <div id={profileId} className="sender-profile" hidden={!showProfile}>
            {showProfile && <SenderDetails api={api} mailboxId={mailbox.id} messageId={mail.id} />}
          </div>
        </>}
      </>}
    </div>
  </header>;
}
