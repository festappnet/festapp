import { clearMobileMailStorage, mobileFestapp, postToMobile } from './mobileFestapp';
import { MailError, useNotice } from './notice';
import { m } from './paraglide/messages.js';
import { ChangeLocale, LanguagePicker, useDocumentLocale } from './LanguagePicker';
import { getLocale } from './paraglide/runtime.js';
import { useEffect, useEffectEvent, useId, useLayoutEffect, useMemo, useRef, useState, type FormEvent } from 'react';
import { createClient, type Session, type User } from '@supabase/supabase-js';
import { Admin, MailboxSettings } from './Admin';
import { blankDraft, connect, importedDraft, MailApi, replyDraft, type Attachment, type Connection, type Context, type LoginOrganization, type Mailbox, type Message } from './api';
import { clearRecoveries, Composer, recoveries } from './Composer';
import { takeGoogleCallback, type GoogleCallback } from './googleSignIn';
import { Login, PasskeyVerification, Verification } from './Login';
import { asDataUrl, copyMailMarkup, textMarkup } from './markup';
import { MessageFrame } from './MessageFrame';
import { festappSession } from './festappSession';
import { mailTheme } from './theme';
import { clearMessageFilters, MessageFilters, type MessageFilterState } from './MessageFilters';
import { MessageAttachments } from './AttachmentPreview';
import { AccountMenu } from './AccountMenu';
import { changeDraftMode, draftKey, MAX_DRAFT_WINDOWS, openDraftWindow, type DraftWindow } from './draftWindows';
import { MailBrand, MailBrandLabel } from './brand';
import { useMailRefresh } from './useMailRefresh';
import { MailboxSwitcher, UnreadCount } from './MailboxSwitcher';
import { ALL_MAIL_FOLDER, OLDER_MAIL_FOLDER, mailboxOpeningFolder, readMailLocation, resolveMailLocation, saveMailLocation, type MailLocation } from './mailLocation';

const folders = (hasHistoryCutoff: boolean): [string, string][] => [
  ['inbox', m.folderInbox()],
  ...(hasHistoryCutoff ? [[OLDER_MAIL_FOLDER, m.folderOlderMail()] as [string, string]] : []),
  [ALL_MAIL_FOLDER, m.folderAllMail()], ['sent', m.folderSent()], ['drafts', m.folderDrafts()],
  ['outbox', m.folderOutbox()], ['archive', m.folderArchive()], ['spam', m.folderSpam()], ['trash', m.folderTrash()],
];
const PAGE_SIZE = 50;
const MESSAGE_REFRESH_MS = 15_000;
const DELIVERY = new Map(Object.entries({
  queued: m.deliveryQueued, paused: m.deliveryPaused, sent: m.deliverySent, delivered: m.deliveryDelivered,
  retry: m.deliveryRetry, unknown: m.deliveryUnknown, failed: m.deliveryFailed,
  bounced: m.deliveryBounced, partial: m.deliveryPartial, scheduled: m.deliveryScheduled, suppressed: m.deliverySuppressed,
}));

function date(value?: string) {
  if (!value) return '';
  const timestamp = new Date(value);
  return Number.isNaN(timestamp.valueOf()) ? '' : new Intl.DateTimeFormat(getLocale(), { dateStyle: 'medium', timeStyle: 'short' }).format(timestamp);
}

function messageButton(pane: HTMLElement, id: string) {
  return pane.querySelector<HTMLButtonElement>(`.message-open[data-message-id="${CSS.escape(id)}"]`);
}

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
  return <MessageFrame html={mail.html} text={mail.text} images={images} />;
}

async function download(api: MailApi, mail: Message, attachment: Attachment) {
  if (mobileFestapp()) {
    postToMobile({ type: 'download', mailboxId: mail.mailboxId, messageId: mail.id, attachmentId: attachment.id, name: attachment.name });
    return;
  }
  const url = URL.createObjectURL(await api.attachment(mail.mailboxId, mail.id, attachment.id));
  const link = document.createElement('a');
  link.href = url;
  link.download = attachment.name;
  link.click();
  setTimeout(() => URL.revokeObjectURL(url), 30_000);
}

function Desk({ api, userId, signOut, tenant, configuredOrganizations }: {
  api: MailApi; userId: string; signOut: () => void; tenant?: number; configuredOrganizations: LoginOrganization[];
}) {
  const link = useMemo(() => new URLSearchParams(location.search), []);
  const [context, setContext] = useState<Context | null>(null);
  const requestedOrganization = (tenant ?? Number(link.get('organization'))) || null;
  const [organizationId, setOrganizationId] = useState<number | null>(requestedOrganization);
  const [position, setPosition] = useState<MailLocation>({ mailboxId: link.get('mailbox') || '', folder: '' });
  const { mailboxId, folder } = position;
  const [search, setSearch] = useState('');
  const [query, setQuery] = useState('');
  const [filters, setFilters] = useState(clearMessageFilters);
  const [page, setPage] = useState(0);
  const [rows, setRows] = useState<Message[]>([]);
  const [unread, setUnread] = useState<{ organization: number | null; counts?: ReadonlyMap<string, number>; unavailable?: boolean }>();
  const [hasMore, setHasMore] = useState(false);
  const [thread, setThread] = useState<Message[]>([]);
  const [drafts, setDrafts] = useState<DraftWindow[]>([]);
  const [mobile, setMobile] = useState(false);
  const [view, setView] = useState<'mail' | 'admin' | 'settings'>(link.get('view') === 'admin' ? 'admin' : 'mail');
  const [checked, setChecked] = useState<string[]>([]);
  const [error, setError, reportError] = useNotice();
  const [loading, setLoading] = useState(false);
  const [selected, setSelected] = useState('');
  const [showFolders, setShowFolders] = useState(false);
  const [copying, setCopying] = useState(false);
  const listHeading = useRef<HTMLHeadingElement>(null);
  const readerHeading = useRef<HTMLHeadingElement>(null);
  const linkedArticle = useRef<HTMLElement>(null);
  const composeButton = useRef<HTMLButtonElement>(null);
  const draftTray = useRef<HTMLDivElement>(null);
  const workspace = useRef<HTMLElement>(null);
  const foldersButton = useRef<HTMLButtonElement>(null);
  const foldersPanel = useRef<HTMLElement>(null);
  const listScroll = useRef({ top: 0, messageId: '', offset: 0 });
  const returnToList = useRef(false);
  const openSequence = useRef(0);
  const openedLink = useRef(false);
  const mailboxThread = thread.filter((item) => item.mailboxId === mailboxId);
  const readerOpen = mailboxThread.length > 0;
  useEffect(() => {
    const viewport = window.matchMedia('(max-width: 700px)');
    const match = () => {
      setMobile(viewport.matches);
      if (!viewport.matches) setShowFolders(false);
    };
    match();
    viewport.addEventListener('change', match);
    return () => viewport.removeEventListener('change', match);
  }, []);

  useLayoutEffect(() => {
    if (!showFolders) return;
    const rail = foldersPanel.current;
    (rail?.querySelector<HTMLElement>('[aria-current]') ?? rail?.querySelector('button'))?.focus();
  }, [showFolders]);

  useLayoutEffect(() => {
    const pane = workspace.current;
    if (!pane || view !== 'mail') return;
    if (readerOpen) {
      const article = selected === link.get('message') ? linkedArticle.current : null;
      if (article) {
        const padding = Number.parseFloat(getComputedStyle(pane).scrollPaddingBlockStart) || 0;
        pane.scrollTop += article.getBoundingClientRect().top - pane.getBoundingClientRect().top - padding;
        article.focus({ preventScroll: true });
      } else {
        pane.scrollTop = 0;
        readerHeading.current?.focus({ preventScroll: true });
      }
    } else if (returnToList.current) {
      returnToList.current = false;
      const { top, messageId, offset } = listScroll.current;
      const source = messageButton(pane, messageId);
      // A background refresh can insert new rows while a conversation is open.
      pane.scrollTop = source
        ? pane.scrollTop + source.getBoundingClientRect().top - pane.getBoundingClientRect().top - offset
        : top;
      (source ?? listHeading.current)?.focus({ preventScroll: true });
    }
  }, [readerOpen, view, link, selected]);

  const organization = context?.organizations.find((item) => item.id === organizationId);
  useEffect(() => {
    if (context && view === 'admin' && !organization?.admin) setView('mail');
  }, [context, view, organization?.admin]);
  const mailboxes = context?.mailboxes.filter((item) => item.organization === organizationId) ?? [];
  const mailbox = mailboxes.find((item) => item.id === mailboxId);
  const canSavePosition = Boolean(organization?.enabled && mailbox);
  useEffect(() => {
    if (canSavePosition && organizationId !== null) saveMailLocation(userId, organizationId, position);
  }, [canSavePosition, organizationId, position, userId]);

  const mailboxCounts = unread?.organization === organizationId && organization?.enabled ? unread : undefined;
  const authorizedDrafts = context?.mailboxes.filter((item) => item.sendAs.length && context.organizations.some(
    (org) => org.id === item.organization && org.enabled,
  ));
  const activeWindow = drafts.find(({ initial, mode }) => initial.mailboxId === mailbox?.id && mode !== 'minimized');
  const modalCompose = Boolean(activeWindow && authorizedDrafts?.some(({ id }) => id === activeWindow.initial.mailboxId)
    && (mobile || activeWindow.mode === 'expanded'));
  const activeKey = activeWindow ? draftKey(activeWindow.initial) : '';
  const modalTitleId = useId();
  const inboxUnreadId = useId();
  useEffect(() => {
    if (!context) return;
    setDrafts((current) => {
      const allowed = current.filter(({ initial }) => context.mailboxes.some((item) => item.id === initial.mailboxId &&
        item.sendAs.length && context.organizations.some((org) => org.id === item.organization && org.enabled)));
      return allowed.length === current.length ? current : allowed;
    });
  }, [context]);
  const navigation = useMemo(() => ({}), [api, organizationId, organization?.enabled, mailboxId, view, folder, query, page, filters]);
  const currentNavigation = useRef(navigation);
  useLayoutEffect(() => { currentNavigation.current = navigation; }, [navigation]);

  const contextScope = useMemo(() => ({}), [api, organizationId, tenant]);
  const refreshContext = useMailRefresh(contextScope, 60_000, async (signal, interactive) => {
    try {
      const response = await api.call<Context>('context', {}, signal);
      if (signal.aborted) return;
      const data = tenant ? {
        profile: response.profile,
        organizations: response.organizations.filter(({ id }) => id === tenant),
        mailboxes: response.mailboxes.filter(({ organization }) => organization === tenant),
      } : response;
      setContext(data);
      const selectedFromUrl = organizationId === null ? data.mailboxes.find((item) => item.id === mailboxId) : undefined;
      const matchingOrganization = data.organizations.find((item) => item.id === (organizationId ?? selectedFromUrl?.organization));
      if (!matchingOrganization && requestedOrganization && organizationId === requestedOrganization) return;
      const org = matchingOrganization ?? data.organizations.at(0);
      setOrganizationId(org?.id ?? null);
      const options = data.mailboxes.filter((item) => item.organization === org?.id);
      const saved = org?.enabled ? readMailLocation(userId, org.id) : null;
      const hasHistoryCutoff = Boolean(org?.historyCutoff);
      const standardFolders = folders(hasHistoryCutoff).map(([name]) => name);
      setPosition((previous) => resolveMailLocation(options, standardFolders, previous, saved, hasHistoryCutoff));
    } catch (reason) { if (!signal.aborted && interactive) reportError(reason); }
  });

  const dayAfter = (value: string) => {
    const date = new Date(value + 'T00:00:00');
    date.setDate(date.getDate() + 1);
    return date.toISOString();
  };
  const listScope = query ? { query }
    : folder === ALL_MAIL_FOLDER ? { allMail: true }
    : folder === OLDER_MAIL_FOLDER ? { olderMail: true }
    : { folder };
  const listInput = { mailboxId, ...listScope,
    ...(filters.unread ? { unread: true } : {}), ...(filters.hasAttachments ? { hasAttachments: true } : {}),
    ...(filters.after ? { after: new Date(filters.after + 'T00:00:00').toISOString() } : {}),
    ...(filters.before ? { before: dayAfter(filters.before) } : {}),
    offset: page * PAGE_SIZE, limit: PAGE_SIZE + 1 };

  function applyRows(messages: Message[]) {
    setHasMore(messages.length > PAGE_SIZE);
    const visible = messages.slice(0, PAGE_SIZE);
    setRows(visible);
    setChecked((current) => current.filter((id) => visible.some((message) => message.id === id)));
  }

  useLayoutEffect(() => {
    workspace.current?.scrollTo(0, 0);
    listScroll.current = { top: 0, messageId: '', offset: 0 };
    setRows([]);
    setChecked([]);
    setHasMore(false);
    setLoading(false);
  }, [navigation]);

  const refreshRows = useMailRefresh(mailbox && organization?.enabled && view === 'mail' ? navigation : null,
    MESSAGE_REFRESH_MS, async (signal, interactive) => {
      if (interactive) setLoading(true);
      try {
        const snapshot = await api.call<{ rows: Message[]; inboxUnread: { mailboxId: string; count: number }[] }>(
          'list_snapshot', listInput, signal);
        if (!signal.aborted) {
          applyRows(snapshot.rows);
          setUnread({ organization: organizationId, counts: new Map(snapshot.inboxUnread.map(({ mailboxId, count }) => [mailboxId, count])) });
        }
      } catch (reason) {
        if (!signal.aborted) {
          setUnread({ organization: organizationId, unavailable: true });
          if (interactive) reportError(reason);
        }
      }
      finally { if (!signal.aborted && interactive) setLoading(false); }
    });

  const readerMessage = mailboxThread.find((item) => item.id === selected) ?? mailboxThread[0];
  const readerThreadId = readerMessage?.threadId;
  const readerMessageId = readerThreadId ? undefined : readerMessage?.id;
  const readerScope = useMemo(() => readerThreadId || readerMessageId ? {} : null,
    [api, mailboxId, readerThreadId, readerMessageId]);
  useMailRefresh(view === 'mail' && organization?.enabled ? readerScope : null, MESSAGE_REFRESH_MS, async (signal) => {
    try {
      const messages = readerThreadId
        ? await api.call<Message[]>('thread', { mailboxId, threadId: readerThreadId }, signal)
        : [await api.call<Message>('get', { mailboxId, id: readerMessageId }, signal)].filter(Boolean);
      if (!signal.aborted) setThread((current) => {
        const existing = new Map(current.map((mail) => [mail.id, mail]));
        return messages.map((mail) => {
          const prior = existing.get(mail.id);
          // Keep the existing message and its inline image downloads when it did not change.
          return prior && JSON.stringify(mail) === JSON.stringify(prior) ? prior : mail;
        });
      });
    } catch { /* Retry without interrupting the open conversation. */ }
  }, false);

  const linkedMailboxId = mailbox?.id;
  useEffect(() => {
    const threadId = link.get('thread');
    if (!linkedMailboxId || linkedMailboxId !== link.get('mailbox') || !threadId || !organization?.enabled) return;
    let live = true;
    void api.call<Message[]>('thread', { mailboxId: linkedMailboxId, threadId }).then((messages) => { if (live) setThread(messages); })
      .catch((reason) => { if (live) reportError(reason); });
    return () => { live = false; };
  }, [api, link, linkedMailboxId, organization?.enabled]);

  function navigateFolder(next: string, nextMailboxId = mailboxId, explicitFolder = true) {
    if (next !== folder) setRows([]);
    setPosition({ mailboxId: nextMailboxId, folder: next, explicitFolder });
    setView('mail'); setThread([]); setSelected(''); setPage(0); setShowFolders(false);
    setError(); setQuery(''); setSearch(''); setFilters(clearMessageFilters);
    workspace.current?.scrollTo(0, 0);
  }

  function closeReader() {
    returnToList.current = readerOpen;
    setThread([]);
    setSelected('');
  }

  async function update(ids: string[], fields: object, closeThread = false) {
    setError();
    try {
      await api.call('update', { mailboxId, ids, ...fields });
      if (currentNavigation.current !== navigation) return;
      if (closeThread) closeReader();
      else setThread((current) => current.map((item) => ids.includes(item.id) ? { ...item, ...fields } : item));
      await refreshRows();
    } catch (reason) { if (currentNavigation.current === navigation) reportError(reason); }
  }

  async function open(message: Pick<Message, 'id'>) {
    const request = ++openSequence.current;
    setError();
    try {
      const detail = await api.call<Message>('get', { mailboxId, id: message.id });
      if (currentNavigation.current !== navigation || request !== openSequence.current) return;
      if (detail.folder === 'drafts' && !detail.archivedSource) { compose(detail); return; }
      const messages = detail.threadId ? await api.call<Message[]>('thread', { mailboxId, threadId: detail.threadId }) : [detail];
      if (currentNavigation.current !== navigation || request !== openSequence.current) return;
      const pane = workspace.current;
      const source = pane && messageButton(pane, message.id);
      if (pane && source) listScroll.current = {
        top: pane.scrollTop, messageId: message.id,
        offset: source.getBoundingClientRect().top - pane.getBoundingClientRect().top,
      };
      setSelected(message.id);
      setThread(messages);
      if (!detail.read) await update([detail.id], { read: true });
    } catch (reason) { if (currentNavigation.current === navigation && request === openSequence.current) reportError(reason); }
  }

  const openLinkedMessage = useEffectEvent((id: string) => { void open({ id }); });
  useEffect(() => {
    const message = link.get('message');
    if (!message || openedLink.current || !linkedMailboxId ||
      linkedMailboxId !== link.get('mailbox') || !organization?.enabled) return;
    openedLink.current = true;
    openLinkedMessage(message);
  }, [link, linkedMailboxId, organization?.enabled]);

  async function copyDraft(source: Message, forward: boolean) {
    if (!mailbox || copying) return;
    setCopying(true);
    setError();
    try {
      const next = forward ? replyDraft(mailbox, source, 'forward') : importedDraft(mailbox, source);
      const copies = await api.copyAttachments(source);
      const body = source.html ? copyMailMarkup(source.html, source.attachments, copies) : textMarkup(source.text);
      const html = forward
        ? `<p></p>${mailbox.signature ? textMarkup(mailbox.signature) : ''}<blockquote>${textMarkup(m.forwardAttribution({ sender: source.from }))}${body}</blockquote>`
        : body;
      const saved = await api.call<Message | { conflict: true }>('save', { ...next, html, attachments: [...copies.values()] });
      if ('conflict' in saved) throw new MailError(m.copyFailed);
      if (currentNavigation.current !== navigation) return;
      compose(saved);
      void refreshRows();
    } catch (reason) { if (currentNavigation.current === navigation) reportError(reason); }
    finally { setCopying(false); }
  }

  function changePage(next: number) {
    setShowFolders(false);
    workspace.current?.scrollTo(0, 0);
    setPage(next); setThread([]); setSelected(''); setChecked([]);
  }
  function compose(initial: Message) {
    if (drafts.length >= MAX_DRAFT_WINDOWS && !drafts.some((window) => draftKey(window.initial) === draftKey(initial))) {
      const owner = authorizedDrafts?.find(({ id }) => id === drafts[0]?.initial.mailboxId);
      setError(() => m.tooManyDraftWindows({ mailbox: owner?.name || m.mailbox() }));
      return;
    }
    setDrafts((current) => openDraftWindow(current, initial));
  }
  function changeFilters(next: MessageFilterState) { setFilters(next); changePage(0); }
  function searchMail(event: FormEvent) { event.preventDefault(); setQuery(search.trim()); changePage(0); }
  const filtered = Boolean(query || filters.after || filters.before || filters.unread || filters.hasAttachments);
  const folderLabels = new Map<string, string>([...folders(Boolean(organization?.historyCutoff)), ...(mailbox?.folders ?? []).map((name) => [name, name] as const)]);
  const mailboxRows = rows.filter((item) => item.mailboxId === mailboxId);
  const rowIds = mailboxRows.map((row) => row.id);
  const recovered = mailbox && folder === 'drafts' ? recoveries(userId, mailbox.id).filter((item) => !rowIds.includes(item.id)) : [];
  const selectedIds = checked.filter((id) => rowIds.includes(id));
  const activeMessage = mailboxThread.find(({ id }) => id === selected);
  const canSend = Boolean(mailbox?.sendAs.length);
  const noticeTenant = configuredOrganizations.find(({ id }) => id === organizationId);
  const preferredNoticeSender = noticeTenant?.mailboxNoticeSender;
  const noticeSender = preferredNoticeSender ? mailboxes.find((item) => item.sendAs.includes(preferredNoticeSender))
    : canSend ? mailbox : mailboxes.find((item) => item.sendAs.length);

  return <div className="desk">
    <header className="topbar" inert={modalCompose || undefined}><MailBrandLabel />
      {Boolean(context?.organizations.length) && <div className="mailbox-switcher">
        {(context?.organizations.length ?? 0) > 1 && <label><span>{m.organization()}</span><select aria-label={m.organization()} value={organizationId ?? ''} onChange={(event) => { setOrganizationId(Number(event.target.value)); navigateFolder('', '', false); }}>{context?.organizations.map((item) => <option value={item.id} key={item.id}>{item.name}</option>)}</select></label>}
        <MailboxSwitcher key={organizationId} items={mailboxes} value={mailboxId} counts={mailboxCounts?.counts}
          unavailable={mailboxCounts?.unavailable} change={(id) => navigateFolder(mailboxOpeningFolder(mailboxes.find((item) => item.id === id), Boolean(organization?.historyCutoff)), id, false)} />
      </div>}
      <form role="search" className="search" onSubmit={searchMail}>
      <input type="search" placeholder={m.searchMailbox()} aria-label={m.searchMailbox()} value={search} onChange={(event) => setSearch(event.target.value)} disabled={!mailbox} />
      <button disabled={!mailbox}>{m.search()}</button>
      {query && <button type="button" className="quiet" onClick={() => { setSearch(''); setQuery(''); changePage(0); }}>{m.clearSearch()}</button>}
    </form><div className="actions"><button ref={foldersButton} className="mobile-only" aria-expanded={showFolders} aria-controls="mail-folders" onClick={() => setShowFolders(!showFolders)}>{m.folders()}</button>
      <AccountMenu profile={context?.profile} organization={organization?.name}
        appOrigin={mobileFestapp() ? undefined : configuredOrganizations.find(({ id }) => id === organizationId)?.appOrigin} inApp={Boolean(mobileFestapp())} signOut={signOut} />
    </div></header>
    <aside ref={foldersPanel} id="mail-folders" onKeyDown={(event) => {
      if (showFolders && event.key === 'Escape') {
        setShowFolders(false);
        foldersButton.current?.focus();
      }
    }} className={`rail ${showFolders ? 'rail-open' : ''}`} aria-label={m.mailFolders()} inert={modalCompose || undefined}>
      {canSend && mailbox && <button ref={composeButton} className="primary new-mail" onClick={() => { compose(blankDraft(mailbox)); setView('mail'); setShowFolders(false); }}>{m.compose()}</button>}
      {mailbox && <nav>{[...folderLabels].map(([value, name]) => <button key={value} className="folder-option"
        aria-current={folder === value && view === 'mail' ? 'page' : undefined} aria-label={value === 'inbox' ? name : undefined}
        aria-describedby={value === 'inbox' ? inboxUnreadId : undefined} onClick={() => navigateFolder(value)}>{name}
        {value === 'inbox' && <span id={inboxUnreadId}><UnreadCount count={mailboxCounts?.counts?.get(mailbox.id)}
          unavailable={mailboxCounts?.unavailable} /></span>}
      </button>)}</nav>}
      <nav className="settings-links">{mailbox && <button onClick={() => { setView('settings'); setShowFolders(false); }}>{m.mailboxSettings()}</button>}
      {organization?.admin && <button onClick={() => { setView('admin'); setShowFolders(false); }}>{m.mailAdmin()}</button>}</nav>
    </aside>
    <main ref={workspace} className="workspace" tabIndex={0} inert={modalCompose || undefined}>
      {error && <div className="error notice" role="alert">{error}<button className="quiet" onClick={() => setError()}>{m.close()}</button></div>}
      {view === 'admin' && organization?.admin ? <Admin key={organization.id} api={api} organization={organization} userId={userId} change={refreshContext}
        noticeTenant={noticeTenant} noticeSender={noticeSender} /> :
      view === 'settings' && mailbox ? <MailboxSettings key={mailbox.id} api={api} mailbox={mailbox} change={refreshContext} /> :
      !mailbox || !organization?.enabled ? <section className="panel empty"><h1>{m.mail()}</h1><p>{!context ? m.loading() : !organization?.enabled ? m.mailDisabled() : m.noMailboxAccess()}</p>
        {context && organization?.enabled && !mailbox && (organization.admin
          ? <button type="button" className="primary" onClick={() => setView('admin')}>{m.mailAdmin()}</button>
          : <p>{m.askForMailbox()}</p>)}</section> :
      (!readerOpen ? <section className="panel messages" aria-label={m.messagesList()}>
          <header className="panel-heading list-heading"><div><h1 ref={listHeading} tabIndex={-1}>{query ? m.searchResults() : folderLabels.get(folder) ?? folder}</h1><p>{query ? m.wholeMailbox() : mailbox.address}</p></div></header>
          <MessageFilters filters={filters} change={changeFilters} />
          {(mailboxRows.length > 0 || page > 0) && <div className="actions bulk">
            {mailboxRows.length > 0 && <label className="check"><input type="checkbox" checked={selectedIds.length === mailboxRows.length} onChange={(event) => setChecked(event.target.checked ? rowIds : [])} />{m.selectAll()}</label>}
            {mailboxRows.length > 0 && folder === 'trash' && !filtered && mailbox.manage && <button type="button" className="quiet" onClick={() => {
              if (confirm(m.confirmEmptyTrash())) void api.call('empty_trash', { mailboxId }).then(() => { setThread([]); return refreshRows(); }).catch((reason) => reportError(reason));
            }}>{m.emptyTrash()}</button>}
            {selectedIds.length > 0 && <><button onClick={() => void update(selectedIds, { folder: 'archive' }, true)}>{m.archive()}</button><button onClick={() => void update(selectedIds, { folder: 'trash' }, true)}>{m.trash()}</button>
              <button onClick={() => void update(selectedIds, { read: false })}>{m.markUnread()}</button>
              <select aria-label={m.moveToFolder()} value="" onChange={(event) => event.target.value && void update(selectedIds, { folder: event.target.value }, true)}><option value="">{m.move()}</option>{[...folderLabels].filter(([key]) => ![ALL_MAIL_FOLDER, OLDER_MAIL_FOLDER, 'drafts', 'outbox', 'sent'].includes(key)).map(([key, title]) => <option key={key} value={key}>{title}</option>)}</select>
              {(mailbox.labels?.length ?? 0) > 0 && <select aria-label={m.addLabel()} value="" onChange={(event) => {
                const label = event.target.value;
                if (label) void Promise.all(selectedIds.map((id) => update([id], { labels: [...new Set([...(mailboxRows.find((item) => item.id === id)?.labels ?? []), label])] })));
              }}><option value="">{m.addLabel()}</option>{mailbox.labels.map((label) => <option key={label}>{label}</option>)}</select>}</>}
            {(page > 0 || hasMore) && <div className="actions pagination">
              {mailboxRows.length > 0 && <span>{page * PAGE_SIZE + 1} - {page * PAGE_SIZE + mailboxRows.length}</span>}
              <button disabled={page === 0 || loading} onClick={() => changePage(page - 1)}>{m.previous()}</button>
              <button disabled={!hasMore || loading} onClick={() => changePage(page + 1)}>{m.next()}</button>
            </div>}
          </div>}
          {!loading && mailboxRows.length === 0 && !recovered?.length && <p className="empty" role="status">{filtered ? m.noMatchingMessages() : m.emptyList()}</p>}
          {(mailboxRows.length > 0 || recovered.length > 0) && <table className="message-list" aria-label={m.messagesList()}>
            <thead><tr><th className="message-control" scope="col" colSpan={2}>{m.select()}</th><th className="message-sender" scope="col">{m.from()}</th><th scope="col">{m.subject()}</th><th className="message-date" scope="col">{m.messageDate()}</th></tr></thead>
            <tbody>{recovered.map((row) => <tr key={row.id}><td colSpan={5}><button className="message-open" onClick={() => compose(row)}><strong>{row.subject || m.noSubject()}</strong><span>{m.recoveredDraft()}</span></button></td></tr>)}
            {mailboxRows.map((row) => {
              const correspondent = row.folder === 'sent' ? row.to.join(', ') : row.from;
              return <tr className={`message-row ${row.read ? '' : 'unread'} ${checked.includes(row.id) ? 'selected' : ''}`} key={row.id}
                onClick={(event) => { if (event.target instanceof Element && !event.target.closest('button,input')) void open(row); }}>
                <td className="message-control"><input aria-label={row.subject ? m.selectMessage({ subject: row.subject }) : m.selectUntitled()} type="checkbox" checked={checked.includes(row.id)} onChange={(event) => setChecked(event.target.checked ? [...checked, row.id] : checked.filter((id) => id !== row.id))} /></td>
                <td className="message-control"><button type="button" className="star" aria-pressed={row.starred}
                  aria-label={row.starred ? m.unstar() : m.star()} onClick={() => void update([row.id], { starred: !row.starred })}>{row.starred ? '★' : '☆'}</button></td>
                <td className="message-sender"><span title={correspondent}>{correspondent}</span></td>
                <td><button className="message-open" data-message-id={row.id}
                  onKeyDown={(event) => {
                    if (event.altKey || event.ctrlKey || event.metaKey || event.shiftKey) return;
                    if (event.key !== 'ArrowDown' && event.key !== 'ArrowUp') return;
                    const current = event.currentTarget.closest('tr');
                    const next = event.key === 'ArrowDown' ? current?.nextElementSibling : current?.previousElementSibling;
                    event.preventDefault();
                    next?.querySelector<HTMLButtonElement>('.message-open')?.focus();
                  }} onClick={() => void open(row)}><span className="mobile-correspondent"><span>{correspondent}</span><time>{date(row.date)}</time></span>
                  <strong>{row.subject || m.noSubject()}</strong><span>{row.text?.slice(0, 100)} {row.attachments.length > 0 ? ` · ${m.attachment()}` : ''}</span>
                  {row.labels.length > 0 && <span className="chips">{row.labels.map((label) => <small className="chip" key={label}>{label}</small>)}</span>}</button></td>
                <td className="message-date"><time>{date(row.date)}</time></td>
              </tr>;
            })}</tbody>
          </table>}
        </section> : <section className="panel thread" aria-labelledby="thread-heading"
          onKeyDown={(event) => {
            if (event.key === 'Escape' && !event.defaultPrevented && !(event.target instanceof Element && event.target.closest('dialog'))) closeReader();
          }}>
          <header className="panel-heading thread-heading"><div className="actions">
            <button type="button" className="quiet thread-back" aria-label={m.backToMail()} title={m.backToMail()} onClick={closeReader}>
              <svg aria-hidden="true" focusable="false" width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.75" strokeLinecap="round" strokeLinejoin="round">
                <path d="m11 5-7 7 7 7M4 12h16" />
              </svg>
            </button>
            {activeMessage && activeMessage.status !== 'draft' && activeMessage.folder !== 'archive' && <button type="button" onClick={() => void update([activeMessage.id], { folder: 'archive' }, true)}>{m.archive()}</button>}
            {activeMessage && activeMessage.folder !== 'trash' && <button type="button" onClick={() => void update([activeMessage.id], { folder: 'trash' }, true)}>{m.trash()}</button>}
            {activeMessage?.folder === 'trash' && activeMessage.status === 'draft' && <button type="button" onClick={() =>
              void update([activeMessage.id], { folder: 'inbox' }, true)}>{m.restoreToDrafts()}</button>}
          </div></header>
          <h1 id="thread-heading" ref={readerHeading} tabIndex={-1}>{activeMessage?.subject || thread[0].subject || m.noSubject()}</h1>
            {mailboxThread.map((mail) => <article key={mail.id} className="thread-mail" tabIndex={-1} ref={mail.id === link.get('message') ? linkedArticle : undefined}>
              <div className="mail-meta"><strong>{mail.from}</strong><time>{date(mail.date)}</time></div>
              {mail.to.length > 0 && <p>{m.to()} {mail.to.join(', ')}</p>}{mail.cc.length > 0 && <p>{m.cc()} {mail.cc.join(', ')}</p>}
              {mail.bcc.length > 0 && <p>{m.bcc()} {mail.bcc.join(', ')}</p>}
              {mail.author && <p>{m.author({ name: mail.author })}</p>}{mail.status && DELIVERY.has(mail.status) && <p>{DELIVERY.get(mail.status)?.()}</p>}
              {mail.folder === 'outbox' && <button onClick={() => void api.call<Message>('cancel', { mailboxId, id: mail.id }).then((value) => {
                if (currentNavigation.current !== navigation) return;
                compose(value); setThread([]); return refreshRows();
              }).catch((reason) => reportError(reason))}>{m.returnToDrafts()}</button>}
              <MessageBody api={api} mail={mail} />
              {['received', 'imported'].includes(mail.status ?? '') && <button onClick={() => void download(api, mail, { id: 'original', name: `${mail.id}.eml`, size: 0, type: 'message/rfc822' }).catch((reason) => reportError(reason))}>{m.downloadOriginal()}</button>}
              {mail.archivedSource && mail.folder === 'drafts' && canSend && <button disabled={copying} onClick={() => void copyDraft(mail, false)}>{m.editableCopy()}</button>}
              {mail.attachments.length > 0 && <MessageAttachments api={api} mail={mail} download={(file) => void download(api, mail, file).catch((reason) => reportError(reason))} />}
              {canSend && <div className="actions reply"><button onClick={() => compose(replyDraft(mailbox, mail, 'reply'))}>{m.reply()}</button><button onClick={() => compose(replyDraft(mailbox, mail, 'all'))}>{m.replyAll()}</button><button disabled={copying} onClick={() => void copyDraft(mail, true)}>{m.forward()}</button></div>}
            </article>)}
        </section>)}
    </main>
    <div ref={draftTray} className={`compose-dock${modalCompose ? ' compose-modal' : ''}`}
      role={modalCompose ? 'dialog' : undefined} aria-modal={modalCompose || undefined} aria-labelledby={modalCompose ? modalTitleId : undefined}>
      {drafts.map(({ initial, mode, restoreMode }) => {
        const owner = authorizedDrafts?.find(({ id }) => id === initial.mailboxId);
        if (!owner) return null;
        const key = draftKey(initial);
        const visible = owner.id === mailbox?.id;
        return <Composer key={key} api={api} mailbox={owner} initial={initial} userId={userId} mode={mode} restoreMode={restoreMode}
          visible={visible} modalTitleId={modalCompose && key === activeKey ? modalTitleId : undefined} mobile={mobile}
          timeZone={configuredOrganizations.find(({ id }) => id === owner.organization)?.timeZone}
          modeChanged={(next) => setDrafts((current) => changeDraftMode(current, key, next))}
          close={() => {
            setDrafts((current) => current.filter((entry) => draftKey(entry.initial) !== key));
            if (owner.id === mailbox?.id && currentNavigation.current === navigation) {
              void refreshRows();
              requestAnimationFrame(() => {
                if (document.activeElement !== document.body) return;
                const currentTitle = draftTray.current?.querySelector<HTMLElement>('.draft-window:not(.minimized):not([hidden]) h2');
                (currentTitle ?? (mobile ? foldersButton.current : composeButton.current))?.focus({ preventScroll: true });
              });
            }
          }} />;
      })}
    </div>
  </div>;
}

export default function Webmail() {
  const change = useDocumentLocale();
  return <ChangeLocale.Provider value={change}><MailSession /></ChangeLocale.Provider>;
}

function MailSession() {
  const [callback] = useState(takeGoogleCallback);
  const [connection, setConnection] = useState<Connection | null>(null);
  const [error, , reportError] = useNotice();
  const brand = connection?.tenant?.brandName || m.brand();
  useEffect(() => { document.title = brand; }, [brand]);
  useEffect(() => {
    let live = true;
    const fromFestapp = Boolean(mobileFestapp()) || new URLSearchParams(location.search).get('festapp') === '1';
    void connect(fromFestapp).then((server) => { if (live) setConnection(server); }).catch((reason) => { if (live) reportError(reason); });
    return () => { live = false; };
  }, []);
  useLayoutEffect(() => {
    const palette = mailTheme(connection?.tenant?.palette);
    if (!palette) return;
    const root = document.documentElement;
    for (const [name, value] of Object.entries(palette)) root.style.setProperty(name, value);
    root.dataset.mailTheme = '';
    return () => {
      for (const name of Object.keys(palette)) root.style.removeProperty(name);
      delete root.dataset.mailTheme;
    };
  }, [connection]);
  if (!connection) return <SessionStatus message={error || m.loadingMail()} action={error ? m.reload() : undefined} activate={() => location.reload()} />;
  const search = new URLSearchParams(location.search);
  return <MailBrand.Provider value={{ name: brand, hasLogo: Boolean(connection.tenant?.appOrigin) }}>{(mobileFestapp() || search.get('festapp') === '1')
    ? <FestappMailSession connection={connection} organization={mobileFestapp() ? Number(search.get('organization')) : connection.tenant?.id ?? Number(search.get('organization'))} />
    : <DirectMailSession connection={connection} callback={callback} />}</MailBrand.Provider>;
}

function SessionStatus({ message, action, activate }: { message: string; action?: string; activate?: () => void }) {
  return <main className="login-wrap"><div className="panel login"><LanguagePicker /><h1><MailBrandLabel /></h1><p role="status">{message}</p>
    {action && <button onClick={activate}>{action}</button>}</div></main>;
}

function FestappMailSession({ connection, organization }: { connection: Connection; organization: number }) {
  const mobile = mobileFestapp();
  const relay = useMemo(() => festappSession(connection.organizations, organization), [connection, organization]);
  const [user, setUser] = useState<User | null>(null);
  const [unavailable, setUnavailable] = useState(false);
  const api = useMemo(() => {
    if (!relay) return null;
    const token = () => relay.getToken().catch((error) => { setUnavailable(true); throw error; });
    return new MailApi(createClient(connection.origin, connection.publicKey, { accessToken: token }), token);
  }, [connection, relay]);

  useEffect(() => {
    if (!api || !relay || unavailable) return;
    let active = true;
    const verify = async () => {
      try {
        const token = await relay.getToken();
        const { data, error } = await connection.client.auth.getUser(token);
        if (error || !data.user) throw new Error('festapp_session_unavailable');
        const assurance = await api.client.rpc('get_account_assurance_v1');
        if (assurance.error || assurance.data !== 'allowed') throw new Error('festapp_session_unavailable');
        const context = await api.call<Context>('context');
        const access = context.organizations.find((item) => item.id === organization && item.enabled);
        const hasMailbox = context.mailboxes.some((item) => item.organization === organization);
        const permitted = mobile
          ? hasMailbox && (mobile === 'ios' ? access?.mobileIos : access?.mobileAndroid) === true
          : hasMailbox || access?.admin;
        if (!access || !permitted) {
          throw new Error('festapp_session_unavailable');
        }
        if (active) setUser(data.user);
      } catch { if (active) setUnavailable(true); }
    };
    void verify();
    const timer = window.setInterval(verify, 15_000);
    return () => { active = false; window.clearInterval(timer); };
  }, [api, connection, mobile, organization, relay, unavailable]);

  function exitFestappSession() {
    const here = new URL(location.href);
    here.searchParams.delete('festapp');
    location.replace(here.toString());
  }

  useEffect(() => {
    if (mobile && unavailable) clearMobileMailStorage();
  }, [mobile, unavailable]);

  if ((!api || unavailable) && mobile) return <SessionStatus message={m.mobileSessionUnavailable()} action={m.reload()} activate={() => location.reload()} />;
  if (!api || unavailable) return <SessionStatus message={m.festappSessionUnavailable()} action={m.signIn()} activate={exitFestappSession} />;
  if (!user) return <SessionStatus message={m.verifying()} />;
  return <Desk key={user.id} api={api} userId={user.id} tenant={connection.tenant?.id} configuredOrganizations={connection.organizations} signOut={() => {
    clearRecoveries(user.id);
    if (mobile) {
      clearMobileMailStorage();
      postToMobile({ type: 'close' });
    } else {
      window.opener = null;
    }
    setUnavailable(true);
  }} />;
}

function DirectMailSession({ connection, callback }: { connection: Connection; callback: GoogleCallback | null }) {
  const [session, setSession] = useState<Session | null>();
  const callbackUsed = useRef(false);
  const [checked, setChecked] = useState<{ token: string; decision: string }>();
  const token = session?.access_token;
  const organization = connection.tenant?.id;
  const assurance = checked?.token === token ? checked?.decision : undefined;
  const api = useMemo(() => new MailApi(connection.client), [connection]);

  useEffect(() => {
    const { data: { subscription } } = connection.client.auth.onAuthStateChange((_event, current) => {
      if (current) callbackUsed.current = true;
      setSession(current);
    });
    return () => subscription.unsubscribe();
  }, [connection]);

  useEffect(() => {
    if (!token) return;
    let live = true;
    void connection.client.rpc('get_account_assurance_v1', organization ? { p_organization: organization } : {}).then(({ data, error }) => {
      if (live) setChecked({ token, decision: !error && typeof data === 'string' ? data : 'unavailable' });
    });
    return () => { live = false; };
  }, [connection, organization, token]);

  function signOut() {
    if (session) clearRecoveries(session.user.id);
    void connection?.client.auth.signOut({ scope: 'local' });
  }

  if (session === undefined) return <SessionStatus message={m.verifying()} />;
  if (!session) return <Login connection={connection} callback={callbackUsed.current ? null : callback} />;
  if (assurance === 'passkey_required') return <PasskeyVerification connection={connection} userId={session.user.id} email={session.user.email ?? ''} signOut={signOut} />;
  if (assurance === 'mfa_required' || assurance === 'proof_required') return <Verification connection={connection} signOut={signOut} />;
  if (!assurance) return <SessionStatus message={m.verifying()} />;
  if (assurance !== 'allowed') return <main className="login-wrap"><div className="panel login"><LanguagePicker /><h1><MailBrandLabel /></h1><p>{m.verificationRequired()}</p><button onClick={signOut}>{m.signOut()}</button></div></main>;
  return <Desk key={session.user.id} api={api} userId={session.user.id} tenant={connection.tenant?.id}
    configuredOrganizations={connection.organizations} signOut={signOut} />;
}
