import { MailSelect } from './MailSelect';
import { NewsletterStudio } from './NewsletterStudio';
import { newsletterUnits, newsletterUrl, positiveId } from './newsletterApi';
import { AbsenceBanner } from './AbsencePanel';
import { clearMobileMailStorage, mobileFestapp, mobileMailBridge, mobileMailResumed, postToMobile } from './mobileFestapp';
import { dialogBackdrop } from './dialogBackdrop';
import { MailError, useNotice } from './notice';
import { m } from './paraglide/messages.js';
import { ChangeLocale, LanguagePicker, useDocumentLocale } from './LanguagePicker';
import { getLocale } from './paraglide/runtime.js';
import { memo, useCallback, useEffect, useEffectEvent, useId, useLayoutEffect, useMemo, useRef, useState, type FormEvent } from 'react';
import { createClient, type Session, type User } from '@supabase/supabase-js';
import { Admin } from './Admin';
import { MailboxSettings } from './MailboxSettings';
import { blankDraft, connect, importedDraft, isEditableDraft, MailApi, MissingMailMessage, replyDelivery, replyDraft, replyRecipients, usesDeliverySender, type Attachment, type Connection, type Context, type LoginOrganization, type Mailbox, type Message } from './api';
import { clearRecoveries, Composer, readDraftRecovery, recoveries } from './Composer';
import { takeGoogleCallback, type GoogleCallback } from './googleSignIn';
import { Login, PasskeyEnrollment, PasskeyVerification, Verification } from './Login';
import { asDataUrl, copyMailMarkup, messagePreview, textMarkup } from './markup';
import { MailIcon } from './MailIcon';
import { initials, MessageHeader, ReaderToolbar, ReplyActions, senderDetails, senderLabel } from './ReaderActions';
import { contentId } from './readerImages';
import { useMailImagePreferences, type MailImageSettings } from './mailImagePreferences';
import { MessageFrame } from './MessageFrame';
import { festappSession, FestappSessionDenied, initialLoginPlatform, tokenIdentity } from './festappSession';
import { mailTheme, type MailColorMode } from './theme';
import { ChangeMailAppearance, mailAppearanceKey, MailAppearance, readMailAppearance, writeMailAppearance } from './mailAppearance';
import { clearMessageFilters, MessageFilters, type MessageFilterState } from './MessageFilters';
import { ConversationAttachments, MessageAttachments } from './AttachmentPreview';
import { AccountMenu } from './AccountMenu';
import { changeDraftMode, clearDraftWorkspace, draftKey, draftPlacement, insertSubmittedReply, MAX_DRAFT_WINDOWS, mergeDraftWorkspace, openDraftWindow,
  readDraftWorkspace, saveDraftWorkspace, type DraftWindow, type ReplyAction, type SavedDraftWindow } from './draftWindows';
import { MailBrand, MailBrandLabel } from './brand';
import { useMailFavicon } from './useMailFavicon';
import { submissionReceipt, watchSubmission, type SendReceipt } from './sendConfirmation';
import { useMailRefresh } from './useMailRefresh';
import { MailListCache } from './mailListCache';
import { MailboxSwitcher, UnreadCount } from './MailboxSwitcher';
import { readLastMailOrganization, readMailLocation, resolveMailLocation, saveMailLocation, type MailLocation } from './mailLocation';
import { conversationPreference, mergeThreadRows, threadRows, type ThreadPage } from './threadReading';
import { listenToMailHistory, readMailRoute, writeMailRoute, type MailboxSettingsSection, type MailRoute } from './mailRoute';

const folders = (): [string, string][] => [
  ['inbox', m.folderInbox()], ['sent', m.folderSent()], ['drafts', m.folderDrafts()],
  ['outbox', m.folderOutbox()], ['archive', m.folderArchive()], ['spam', m.folderSpam()], ['trash', m.folderTrash()],
];
const PAGE_SIZE = 50;

const MESSAGE_REFRESH_MS = 15_000;
const SENT_STATUSES = new Set(['sent', 'delivered', 'partial']);
const DELIVERY = new Map(Object.entries({
  queued: m.deliverySending, paused: m.deliveryPaused, sent: m.deliverySent, delivered: m.deliveryDelivered,
  retry: m.deliveryRetry, unknown: m.deliveryUnknown, failed: m.deliveryFailed,
  bounced: m.deliveryBounced, partial: m.deliveryPartial, scheduled: m.deliveryScheduled, suppressed: m.deliverySuppressed,
}));

function date(value?: string, compact = false) {
  if (!value) return '';
  const timestamp = new Date(value);
  if (Number.isNaN(timestamp.valueOf())) return '';
  const now = new Date();
  const options: Intl.DateTimeFormatOptions = !compact ? { dateStyle: 'medium', timeStyle: 'short' }
    : timestamp.toDateString() === now.toDateString() ? { timeStyle: 'short' }
    : timestamp.getFullYear() === now.getFullYear() ? { day: 'numeric', month: 'short' }
    : { dateStyle: 'short' };
  return new Intl.DateTimeFormat(getLocale(), options).format(timestamp);
}

function MailSkeleton({ message, kind = 'list' }: { message: string; kind?: 'list' | 'search' | 'reader' }) {
  return <div role="status" className={`mail-skeleton mail-skeleton-${kind}${kind === 'search' ? ' search-loading' : ''}`}>
    <span className="mail-sr-only">{message}</span>
    {Array.from({ length: kind === 'reader' ? 4 : 6 }, (_, row) =>
      <div key={row} aria-hidden="true"><i /><i /><i /></div>)}
  </div>;
}

function messageButton(pane: HTMLElement, mailboxId: string, id: string) {
  return pane.querySelector<HTMLButtonElement>(`.message-open[data-mailbox-id="${CSS.escape(mailboxId)}"][data-message-id="${CSS.escape(id)}"]`);
}

function visibleThread(messages: Message[], mailboxId?: string, selected?: string) {
  return messages.filter((item) => item.mailboxId === mailboxId &&
    !(item.status === 'draft' && ((item.folder === 'drafts' && !item.archivedSource) ||
      (item.folder === 'trash' && item.id !== selected))));
}

function RepliedIndicator() {
  return <span className="replied-indicator"><MailIcon name="reply" />{m.repliedIndicator()}</span>;
}

function SpamVerdictBadge({ verdict }: { verdict?: Message['spamVerdict'] }) {
  if (verdict !== 'suspicious' && verdict !== 'spam') return null;
  const label = verdict === 'spam' ? m.clearSpamBadge() : m.suspiciousSpamBadge();
  return <small className="chip spam-verdict" title={label}>{label}</small>;
}

const MessageSnippet = memo(function MessageSnippet({ text, html }: Pick<Message, 'text' | 'html'>) {
  return <span>{messagePreview(text, html)}</span>;
});

function MessageBody({ api, mail, imageSettings }: { api: MailApi; mail: Message; imageSettings: MailImageSettings }) {
  const [images, setImages] = useState(new Map<string, string>());
  const { attachments, mailboxId, id } = mail;
  useEffect(() => {
    let live = true;
    Promise.all(attachments.filter((item) => item.cid && item.type.startsWith('image/')).map(async (item) => {
      try {
        return [contentId(item.cid!), await asDataUrl(await api.attachment(mailboxId, id, item.id, true))] as const;
      } catch { return null; }
    })).then((entries) => { if (live) setImages(new Map(entries.filter((entry) => entry !== null))); });
    return () => { live = false; };
  }, [api, attachments, mailboxId, id]);
  return <MessageFrame collapseQuotes key={imageSettings.preference} imageSettings={imageSettings} html={mail.html} text={mail.text} images={images} />;
}

async function download(api: MailApi, mail: Pick<Message, 'id' | 'mailboxId'>, attachment: Attachment) {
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

function Desk({ api, connection, userId, signOut, tenant, loginPlatform, configuredOrganizations, offlineImages }: {
  connection: Connection;
  api: MailApi; userId: string; signOut: () => void; tenant?: number; configuredOrganizations: LoginOrganization[];
  loginPlatform?: number; offlineImages?: boolean;
}) {
  const link = useMemo(() => new URLSearchParams(location.search), []);
  const imageSettings = useMailImagePreferences(userId);
  const [context, setContext] = useState<Context | null>(null);
  const requestedOrganization = (tenant ?? loginPlatform ?? Number(link.get('organization'))) || null;
  const [initialRoute] = useState(() => readMailRoute(userId, requestedOrganization ?? undefined));
  const notificationReply = !initialRoute && link.get('action') === 'reply' && link.get('festapp') === '1' && !!mobileFestapp();
  const [organizationId, setOrganizationId] = useState<number | null>(initialRoute?.organization ?? requestedOrganization);
  const [newsletterOrganization, setNewsletterOrganization] = useState<number>();
  useEffect(() => {
    if (!organizationId) return;
    const controller = new AbortController();
    void newsletterUnits(api, organizationId, controller.signal).then((units) => {
      if (!controller.signal.aborted) setNewsletterOrganization(units.length ? organizationId : undefined);
    }).catch(() => { if (!controller.signal.aborted) setNewsletterOrganization(undefined); });
    return () => controller.abort();
  }, [api, organizationId]);

  const [position, setPosition] = useState<MailLocation>({
    mailboxId: initialRoute?.mailboxId ?? link.get('mailbox') ?? '', folder: initialRoute?.folder ?? '', edition: initialRoute?.edition,
  });
  const { mailboxId, folder } = position;
  const [search, setSearch] = useState(initialRoute?.query ?? '');
  const [query, setQuery] = useState(initialRoute?.query ?? '');
  const [searchScope, setSearchScope] = useState<'all' | 'current'>(initialRoute?.scope ?? 'all');
  const [draftOwner, setDraftOwner] = useState('');
  const [filterFields, setFilters] = useState(initialRoute?.filters ?? clearMessageFilters);
  const [page, setPage] = useState(initialRoute?.page ?? 0);
  const [rows, setRows] = useState<Message[]>([]);
  const [unread, setUnread] = useState<{ organization: number | null; counts?: ReadonlyMap<string, number>; unavailable?: boolean }>();
  const [hasMore, setHasMore] = useState(false);
  const [total, setTotal] = useState<number>();
  const [thread, setThread] = useState<Message[]>([]);
  const [conversations, setConversations] = useState(() => conversationPreference(userId));
  const [threadView, setThreadView] = useState(false);
  const [threadPage, setThreadPage] = useState<ThreadPage>();
  const [expanded, setExpanded] = useState<Set<string>>(() => new Set());
  const [bodyErrors, setBodyErrors] = useState<Set<string>>(() => new Set());
  const [pageStatus, setPageStatus] = useState<{ direction: 'older' | 'newer' | 'latest'; error?: boolean }>();
  const [newMessage, setNewMessage] = useState('');
  const [hadOlderPage, setHadOlderPage] = useState(false);
  const [hadNewerPage, setHadNewerPage] = useState(false);
  const pendingScroll = useRef<{ node: HTMLElement; top: number }>(null);
  const pendingBodies = useRef(new Map<string, number>());
  const [drafts, setDrafts] = useState<DraftWindow[]>([]);
  const [savedWorkspace] = useState(() => readDraftWorkspace(userId));
  const [unresolvedDrafts, setUnresolvedDrafts] = useState(savedWorkspace.windows);
  const [workspaceReady, setWorkspaceReady] = useState(savedWorkspace.windows.length === 0);
  const pendingDraftRecovery = useEffectEvent(() => unresolvedDrafts);
  const [restoreAttempt, setRestoreAttempt] = useState(0);
  const [mobile, setMobile] = useState(false);
  const [settingsSection, setSettingsSection] = useState<MailboxSettingsSection>(initialRoute?.settingsSection ?? 'personal');
  const [view, setView] = useState<MailRoute['view']>(initialRoute?.view ?? (link.get('view') === 'admin' ? 'admin' : 'mail'));
  const [checked, setChecked] = useState<string[]>([]);
  const [trashSelection, setTrashSelection] = useState<{ ids: string[]; navigation: object }>();
  const [error, setError, reportError] = useNotice();
  const [sendConfirmation, setSendConfirmation] = useState<SendReceipt>();
  useEffect(() => {
    if (!sendConfirmation) return;
    const finish = (receipt?: SendReceipt) => setSendConfirmation((current) => current === sendConfirmation ? receipt : current);
    if (sendConfirmation.status === 'pending') {
      const controller = new AbortController();
      watchSubmission(api, sendConfirmation, controller.signal, finish);
      return () => controller.abort();
    }
    const timeout = window.setTimeout(() => finish(), 6000);
    return () => window.clearTimeout(timeout);
  }, [api, sendConfirmation]);
  const [loading, setLoading] = useState(true);
  const [listUnavailable, setListUnavailable] = useState(false);
  const [pendingReader, setPendingReader] = useState<{ navigation: object }>();
  const [selected, setSelected] = useState('');
  const [showFolders, setShowFolders] = useState(false);
  const [copying, setCopying] = useState(false);
  const hasListSnapshot = useRef(false);
  const listHeading = useRef<HTMLHeadingElement>(null);
  const readerLoadingBack = useRef<HTMLButtonElement>(null);
  const readerHeading = useRef<HTMLHeadingElement>(null);
  const readerChrome = useRef<HTMLDivElement>(null);
  const linkedArticle = useRef<HTMLElement>(null);
  const composeButton = useRef<HTMLButtonElement>(null);
  const inlineSlot = useRef<HTMLDivElement>(null);
  const replyBar = useRef<HTMLDivElement>(null);
  const draftTray = useRef<HTMLDivElement>(null);
  const workspace = useRef<HTMLElement>(null);
  const foldersButton = useRef<HTMLButtonElement>(null);
  const foldersPanel = useRef<HTMLElement>(null);
  const listScroll = useRef<{ top: number; mailboxId: string; messageId: string; offset: number; threadId?: string }>({ top: 0, mailboxId: '', messageId: '', offset: 0 });
  const returnToList = useRef(false);
  const openSequence = useRef(0);
  const replySequence = useRef(0);
  useLayoutEffect(() => () => { ++replySequence.current; }, []);
  const replaceRoute = useRef(true);
  const [target, setTarget] = useState(() => {
    const message = initialRoute ? initialRoute.message : link.get('message');
    const threadId = initialRoute ? null : link.get('thread');
    return message || threadId ? { message, threadId, reply: notificationReply, conversation: initialRoute?.conversation,
      owner: initialRoute?.owner || mailboxId, mailboxId, organization: organizationId } : null;
  });
  const [linkedId, setLinkedId] = useState(target?.message);
  const mailboxes = context?.mailboxes.filter((item) => item.organization === organizationId) ?? [];
  const globalSearch = Boolean(query) && searchScope === 'all' && mailboxes.length > 1;
  const byId = new Map(mailboxes.map((item) => [item.id, item]));
  const mailbox = byId.get(mailboxId);
  // A result owns its reader and replies, without replacing the saved folder.
  const readerMailbox = globalSearch && thread.length ? byId.get(thread[0].mailboxId) : mailbox;
  const readerMailboxId = readerMailbox?.id;
  const mailboxThread = visibleThread(thread, readerMailboxId, selected).filter((item) => threadView || item.id === selected);
  const readerOpen = mailboxThread.length > 0;
  useLayoutEffect(() => {
    if (thread.length && !readerOpen) { setThread([]); setSelected(''); }
  }, [thread.length, readerOpen]);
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

  const organization = context?.organizations.find((item) => item.id === organizationId);
  const historyCutoff = organization?.historyCutoff;
  const edition = historyCutoff ? position.edition : undefined;
  const filters = useMemo(() => ({ ...filterFields, edition }), [filterFields, edition]);
  useEffect(() => {
    if (context && view === 'admin' && !organization?.admin) setView('mail');
  }, [context, view, organization?.admin]);
  const canSavePosition = Boolean(organization?.enabled && mailbox);
  useEffect(() => {
    if (canSavePosition && organizationId !== null) saveMailLocation(userId, organizationId, position);
  }, [canSavePosition, organizationId, position, userId]);

  const mailboxCounts = unread?.organization === organizationId && organization?.enabled ? unread : undefined;
  useMailFavicon(mailboxes, mailboxCounts?.counts);
  const authorizedDrafts = context?.mailboxes.filter((item) => context.organizations.some(
    (org) => org.id === item.organization && org.enabled,
  ));
  const composerMailboxId = byId.has(draftOwner) && drafts.some(({ initial }) => initial.mailboxId === draftOwner)
    ? draftOwner : mailbox?.id;
  const placedDrafts = drafts.map((draft) => ({ ...draft, ...draftPlacement(draft, view === 'mail' ? mailboxThread : []) }));
  const activeWindow = placedDrafts.find(({ initial, mode }) => initial.mailboxId === composerMailboxId && mode !== 'minimized');
  const modalCompose = Boolean(activeWindow && authorizedDrafts?.some(({ id }) => id === activeWindow.initial.mailboxId)
    && (mobile || activeWindow.mode === 'expanded'));
  const activeKey = activeWindow ? draftKey(activeWindow.initial) : '';
  const modalTitleId = useId();
  const inboxUnreadId = useId();
  useEffect(() => {
    if (!context) return;
    setDrafts((current) => {
      const allowed = current.filter(({ initial }) => context.mailboxes.some((item) => item.id === initial.mailboxId &&
        context.organizations.some((org) => org.id === item.organization && org.enabled)));
      return allowed.length === current.length ? current : allowed;
    });
  }, [context]);
  useEffect(() => {
    const pending = pendingDraftRecovery();
    if (!context || !pending.length) return;
    const controller = new AbortController();
    const available = context.mailboxes.filter((item) => context.organizations.some(
      (org) => org.enabled && org.id === item.organization));
    const unresolved = new Set<SavedDraftWindow>();
    async function restore(saved: SavedDraftWindow): Promise<DraftWindow | undefined> {
      const owner = available.find(({ id }) => id === saved.mailboxId);
      if (!owner) return;
      const window = (initial: Message, blank = false) => ({ initial, mode: saved.mode, restoreMode: saved.restoreMode, replyAction: saved.replyAction, blank });
      const recovery = readDraftRecovery(userId, owner.id, saved.id);
      try {
        const draft = await api.call<Message | null>('get', { mailboxId: owner.id, id: saved.id }, controller.signal);
        if (draft && isEditableDraft(draft) && draft.mailboxId === owner.id && draft.id === saved.id) return window(draft);
        if (draft) return;
        throw new MissingMailMessage();
      } catch (reason) {
        if (controller.signal.aborted || (reason instanceof MailError && reason.translate === m.permissionDenied)) return;
        if (reason instanceof MissingMailMessage) {
          if (recovery?.revision === 0) return window(recovery, true);
          if (saved.blank && !saved.replyAction && !recovery) return window({ ...blankDraft(owner), id: saved.id }, true);
          return;
        }
        if (recovery) return window(recovery, saved.blank);
        unresolved.add(saved);
      }
    }
    const retry = () => setRestoreAttempt((attempt) => attempt + 1);
    window.addEventListener('online', retry);
    void Promise.all(pending.map(restore)).then((windows) => {
      if (controller.signal.aborted) return;
      const restored = windows.filter((entry): entry is DraftWindow => entry !== undefined);
      setDrafts((current) => mergeDraftWorkspace(current, restored));
      if (restored.some(({ initial }) => initial.mailboxId === savedWorkspace.owner)) {
        setDraftOwner((current) => current || savedWorkspace.owner);
      }
      setUnresolvedDrafts(pending.filter((item) => unresolved.has(item)));
      setWorkspaceReady(true);
    });
    return () => { controller.abort(); window.removeEventListener('online', retry); };
  }, [api, context, restoreAttempt, savedWorkspace.owner, userId]);

  useLayoutEffect(() => {
    saveDraftWorkspace(userId, drafts, draftOwner || (unresolvedDrafts.length ? savedWorkspace.owner : ''), unresolvedDrafts);
  }, [drafts, draftOwner, savedWorkspace.owner, unresolvedDrafts, userId]);

  const accessScope = JSON.stringify(context?.mailboxes
    .filter((item) => context.organizations.some((org) => org.enabled && org.id === item.organization))
    .map(({ organization, id }) => `${organization}/${id}`).sort());
  const listCache = useMemo(() => new MailListCache(), [api, userId, tenant, accessScope]);
  const navigation = useMemo(() => ({}), [listCache, organizationId, organization?.enabled, mailboxId, view, folder, query, globalSearch, page, filters, historyCutoff]);
  const listNavigation = useMemo(() => ({}), [navigation, conversations]);
  const readerLoading = pendingReader?.navigation === navigation;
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
      const wantedOrganization = organizationId ?? selectedFromUrl?.organization ?? readLastMailOrganization(userId);
      const matchingOrganization = data.organizations.find((item) => item.id === wantedOrganization);
      if (!matchingOrganization && requestedOrganization && organizationId === requestedOrganization) return;
      const org = matchingOrganization ?? data.organizations.at(0);
      if (organizationId !== null && org?.id !== organizationId) navigateFolder('', '');
      setOrganizationId(org?.id ?? null);
      const options = data.mailboxes.filter((item) => item.organization === org?.id);
      const saved = org?.enabled ? readMailLocation(userId, org.id) : null;
      const hasHistoryCutoff = Boolean(org?.historyCutoff);
      const standardFolders = folders().map(([name]) => name);
      setPosition((previous) => resolveMailLocation(options, standardFolders, previous, saved, hasHistoryCutoff));
    } catch (reason) { if (!signal.aborted && interactive) reportError(reason); }
  });

  const dayAfter = (value: string) => {
    const date = new Date(value + 'T00:00:00');
    date.setDate(date.getDate() + 1);
    return date.toISOString();
  };
  const inboxReadingMode = !query && folder === 'inbox';
  const listScope = query ? { organization: organizationId, query } : { folder, ...(inboxReadingMode ? { conversations } : {}) };
  const after = edition === 'current' ? historyCutoff : filters.after && new Date(filters.after + 'T00:00:00').toISOString();
  const before = edition === 'previous' ? historyCutoff : filters.before && dayAfter(filters.before);
  const listInput = { ...(globalSearch ? {} : { mailboxId }), ...listScope,
    ...(filters.unread ? { unread: true } : {}), ...(filters.hasAttachments ? { hasAttachments: true } : {}),
    ...(after ? { after } : {}), ...(before ? { before } : {}),
    offset: page * PAGE_SIZE, limit: PAGE_SIZE + 1 };
  const listKey = JSON.stringify([organizationId, listInput]);

  function applyRows(messages: Message[], count?: number) {
    // Older servers only return the extra lookahead row. Never present that as a total.
    setTotal(count);
    setHasMore(count === undefined ? messages.length > PAGE_SIZE : (page + 1) * PAGE_SIZE < count);
    const visible = messages.slice(0, PAGE_SIZE);
    setRows(visible);
    setChecked((current) => current.filter((id) => visible.some((message) => message.id === id)));
  }

  useLayoutEffect(() => {
    if (!readerOpen && !returnToList.current) {
      workspace.current?.scrollTo(0, 0);
      listScroll.current = { top: 0, mailboxId: '', messageId: '', offset: 0 };
    }
    const cached = canSavePosition && view === 'mail' ? listCache.read(listKey) : undefined;
    hasListSnapshot.current = Boolean(cached);
    applyRows(cached?.rows ?? [], cached?.total);
    setChecked([]);
    setLoading(!cached);
    setListUnavailable(false);
    setPendingReader(undefined);
  }, [listNavigation]);

  useLayoutEffect(() => {
    const pane = workspace.current;
    if (!pane || view !== 'mail') return;
    if (readerLoading) {
      pane.scrollTop = 0;
      readerLoadingBack.current?.focus({ preventScroll: true });
      return;
    }
    if (readerOpen) {
      const article = linkedArticle.current;
      if (article) {
        const viewport = pane.getBoundingClientRect();
        const header = readerChrome.current;
        const top = header?.hasAttribute('data-grouped')
          ? viewport.top + header.getBoundingClientRect().height + 4
          : viewport.top + (Number.parseFloat(getComputedStyle(pane).scrollPaddingBlockStart) || 0);
        const bounds = article.getBoundingClientRect();
        if (bounds.top < top || bounds.top + Math.min(bounds.height, 96) > viewport.bottom) {
          pane.scrollTop += bounds.top - top;
        }
        (article.querySelector<HTMLButtonElement>('.thread-summary') ?? article).focus({ preventScroll: true });
      } else {
        pane.scrollTop = 0;
        readerHeading.current?.focus({ preventScroll: true });
      }
    } else if (returnToList.current) {
      returnToList.current = false;
      const { top, mailboxId, messageId, offset } = listScroll.current;
      const source = messageButton(pane, mailboxId, messageId)
        ?? (listScroll.current.threadId ? pane.querySelector<HTMLButtonElement>(
          `.message-open[data-thread-id="${CSS.escape(listScroll.current.threadId)}"]`) : null);
      // A background refresh can insert new rows while a conversation is open.
      pane.scrollTop = source
        ? pane.scrollTop + source.getBoundingClientRect().top - pane.getBoundingClientRect().top - offset
        : top;
      (source ?? listHeading.current)?.focus({ preventScroll: true });
    }
  }, [readerLoading, readerOpen, readerMailboxId, view, linkedId, selected]);

  function preserveReaderPosition() {
    const pane = workspace.current;
    if (!pane) return;
    const header = readerChrome.current;
    const top = header?.hasAttribute('data-grouped') ? header.getBoundingClientRect().bottom : pane.getBoundingClientRect().top;
    const node = Array.from(pane.querySelectorAll<HTMLElement>('.thread-mail'))
      .find((item) => item.getBoundingClientRect().bottom > top);
    if (node) pendingScroll.current = { node, top: node.getBoundingClientRect().top };
  }

  useLayoutEffect(() => {
    const anchor = pendingScroll.current;
    pendingScroll.current = null;
    if (anchor?.node.isConnected && workspace.current) {
      workspace.current.scrollTop += anchor.node.getBoundingClientRect().top - anchor.top;
    }
  }, [thread, newMessage, pageStatus]);

  // The foreground list already returns counts. In other views and background
  // tabs only request the aggregate, without refreshing messages or search.
  const countsScope = useMemo(() => canSavePosition ? {} : null, [api, organizationId, mailboxId, canSavePosition]);
  const needsCounts = view !== 'mail' || Boolean(query);
  function applyCounts(inboxUnread: { mailboxId: string; count: number }[]) {
    setUnread({ organization: organizationId, counts: new Map(inboxUnread.map(({ mailboxId, count }) => [mailboxId, count])) });
  }
  const refreshSearchCounts = useMailRefresh(countsScope, 60_000, async (signal) => {
    try {
      const snapshot = await api.call<{ inboxUnread: { mailboxId: string; count: number }[] }>(
        'unread_counts', { mailboxId }, signal);
      if (!signal.aborted) applyCounts(snapshot.inboxUnread);
    } catch { /* Keep the last known counts until the next successful refresh. */ }
  }, needsCounts, needsCounts ? 'always' : 'hidden');

  const refreshRows = useMailRefresh(mailbox && organization?.enabled && view === 'mail' ? listNavigation : null,
    MESSAGE_REFRESH_MS, async (signal, interactive) => {
      const revision = listCache.revision;
      const accept = (messages: Message[], count?: number) => {
        if (signal.aborted || currentNavigation.current !== navigation) return false;
        const authorized = messages.filter((row) => globalSearch ? byId.has(row.mailboxId) : row.mailboxId === mailboxId);
        const total = authorized.length === messages.length ? count : undefined;
        listCache.write(listKey, { rows: authorized, total }, Boolean(filters.unread), revision);
        hasListSnapshot.current = true;
        applyRows(authorized, total);
        setListUnavailable(false);
        return true;
      };
      try {
        if (query) {
          const result = await api.call<Message[] | { rows: Message[]; total: number }>(
            'search_mailboxes', { ...listInput, includeTotal: true }, signal);
          if (Array.isArray(result)) accept(result);
          else accept(result.rows, result.total);
          return;
        }
        const snapshot = await api.call<{ rows: Message[]; total?: number; inboxUnread: { mailboxId: string; count: number }[] }>(
          'list_snapshot', listInput, signal);
        if (accept(snapshot.rows, snapshot.total)) applyCounts(snapshot.inboxUnread);
      } catch (reason) {
        if (!signal.aborted && currentNavigation.current === navigation) {
          const denied = reason instanceof MailError && reason.translate === m.permissionDenied;
          if (denied) {
            listCache.clear();
            hasListSnapshot.current = false;
            applyRows([]);
            setThread([]);
            setSelected('');
            ++openSequence.current;
            setPendingReader(undefined);
            void refreshContext();
          }
          if (!hasListSnapshot.current) setListUnavailable(true);
          if (!query && !hasListSnapshot.current) setUnread({ organization: organizationId, unavailable: true });
          if (interactive || denied) reportError(reason);
        }
      }
      finally { if (!signal.aborted && currentNavigation.current === navigation) setLoading(false); }
    });

  const readerMessage = mailboxThread.find((item) => item.id === selected) ?? mailboxThread.at(-1);
  const threadSize = threadPage?.total ?? readerMessage?.threadSize ?? mailboxThread.length;
  const readerThreadId = readerMessage?.threadId;
  const readerMessageId = readerMessage?.id;
  const readerScope = useMemo(() => readerMessageId ? {} : null,
    [api, readerMailboxId, readerThreadId, readerMessageId, threadView]);
  const [attachmentReader, setAttachmentReader] = useState<object | null>(null);
  const showThreadAttachments = Boolean(threadView && readerThreadId && threadPage?.hasAttachments);
  const attachmentsOpen = showThreadAttachments && attachmentReader === readerScope;
  const currentReader = useRef(readerScope);
  useLayoutEffect(() => { currentReader.current = readerScope; }, [readerScope]);
  const refreshThread = useMailRefresh(view === 'mail' && organization?.enabled ? readerScope : null, MESSAGE_REFRESH_MS, async (signal) => {
    if (!readerMailboxId || !readerMessageId) return;
    try {
      if (!threadView || !readerThreadId) {
        const mail = await api.call<Message>('get', { mailboxId: readerMailboxId, id: readerMessageId, includeThreadSize: true }, signal);
        if (!signal.aborted && mail?.mailboxId === readerMailboxId && mail.id === readerMessageId) {
          setThread((current) => mergeThreadRows(current, [mail]));
        }
        return;
      }
      const result = await readThreadPage(readerMailboxId, readerThreadId, { latest: true }, signal);
      if (signal.aborted) return;
      if (Array.isArray(result)) {
        setThread((current) => mergeThreadRows(current, visibleThread(result, readerMailboxId, readerMessageId)));
        return;
      }
      const summaries = threadRows(result);
      const knownNewest = threadPage?.latestId;
      const latest = summaries.at(-1);
      if (knownNewest && latest && latest.id === result.latestId && latest.id !== knownNewest && !latest.read &&
          latest.id !== newMessage && !mailboxThread.some((mail) => mail.id === latest.id)) {
        preserveReaderPosition();
        setNewMessage(latest.id);
      }
      setThreadPage((current) => current && { ...current, total: result.total, hasAttachments: result.hasAttachments });
      const visibleIds = new Set(mailboxThread.map((mail) => mail.id));
      setThread((current) => mergeThreadRows(current, summaries.filter((mail) => visibleIds.has(mail.id))));
    } catch (reason) {
      if (!signal.aborted && reason instanceof MailError && reason.translate === m.permissionDenied) {
        closeReader();
        void refreshContext();
      }
    }
  }, false);

  // Back/Forward restores the list first. Only the resulting authorized navigation
  // may load its reader, using the same request sequence as a row click.
  const restoreRoute = useEffectEvent(() => {
    const route = readMailRoute(userId, tenant);
    if (!context) return;
    const org = context.organizations.find((item) => item.id === route?.organization && item.enabled);
    const options = context.mailboxes.filter((item) => item.organization === org?.id);
    if (!route || !org || !options.some((item) => item.id === route.mailboxId)) {
      replaceRoute.current = true;
      navigateFolder('inbox');
      return;
    }
    ++openSequence.current;
    replaceRoute.current = true;
    returnToList.current = readerOpen && route.view === 'mail' && !route.message;
    setOrganizationId(org.id);
    setPosition(resolveMailLocation(options, folders().map(([name]) => name),
      { mailboxId: route.mailboxId, folder: route.folder, edition: route.edition }, null, !!org.historyCutoff));
    setSearch(route.query); setQuery(route.query); setSearchScope(route.scope);
    setFilters((current) => current.unread === route.filters.unread && current.hasAttachments === route.filters.hasAttachments &&
      current.after === route.filters.after && current.before === route.filters.before ? current : route.filters);
    setPage(route.page); setView(route.view === 'admin' && !org.admin ? 'mail' : route.view);
    setSettingsSection(route.settingsSection ?? 'personal');
    setDraftOwner(''); setThread([]); setSelected(''); setShowFolders(false); setPendingReader(undefined); setError();
    setLinkedId(route.message);
    setTarget(route.message ? { message: route.message, owner: route.owner ?? route.mailboxId,
      mailboxId: route.mailboxId, organization: org.id, reply: false, threadId: null, conversation: route.conversation } : null);
  });
  useEffect(() => listenToMailHistory(() => restoreRoute()), []);

  useLayoutEffect(() => {
    if (!canSavePosition || !organizationId || !folder || target || (view === 'admin' && !organization?.admin)) return;
    const message = view === 'mail' ? readerMessage : undefined;
    writeMailRoute({ organization: organizationId, mailboxId, folder, edition, view, settingsSection, page, filters: filterFields,
      query, scope: searchScope, message: message?.id, owner: message?.mailboxId, conversation: threadView }, userId, replaceRoute.current);
    replaceRoute.current = false;
  }, [canSavePosition, organizationId, mailboxId, folder, edition, view, settingsSection, page, filterFields, query, searchScope,
    readerMessage?.id, readerMessage?.mailboxId, userId, target, organization?.admin, threadView]);

  function navigateFolder(next: string, nextMailboxId = mailboxId) {
    ++openSequence.current;
    setTarget(null); setLinkedId(null);
    setDraftOwner('');
    setPosition({ mailboxId: nextMailboxId, folder: next });
    setView('mail'); setThread([]); setSelected(''); setPage(0); setShowFolders(false); setPendingReader(undefined);
    setError(); setQuery(''); setSearch(''); setFilters(clearMessageFilters);
    workspace.current?.scrollTo(0, 0);
  }

  function readerBack() {
    const entry = history.state?.festappMail;
    if (entry?.fromList && entry.userId === userId && entry.hash === location.hash) history.back();
    else closeReader();
  }

  function closeReader() {
    replaceRoute.current = readerOpen;
    setTarget(null); setLinkedId(null);
    ++openSequence.current;
    returnToList.current = readerOpen || readerLoading;
    setPendingReader(undefined);
    setThread([]);
    setSelected('');
  }

  async function update(ids: string[], fields: Partial<Pick<Message, 'read' | 'folder' | 'starred' | 'labels'>>, closeThread = false, ownerId = mailboxId) {
    const request = openSequence.current;
    setError();
    try {
      await api.call('update', { mailboxId: ownerId, ids, ...fields });
      if (fields.read !== undefined && Object.keys(fields).length === 1) listCache.updateRead(ownerId, ids, fields.read);
      else listCache.clear();
      if (currentNavigation.current !== navigation) return;
      if (query && ('read' in fields || 'folder' in fields)) void refreshSearchCounts();
      if (request !== openSequence.current) return refreshRows();
      if (closeThread) closeReader();
      else setThread((current) => current.map((item) => ids.includes(item.id) ? { ...item, ...fields } : item));
      await refreshRows();
    } catch (reason) { if (currentNavigation.current === navigation) reportError(reason); }
  }

  async function deleteTrashSelection(ids: string[]) {
    setError();
    try {
      await api.call('delete_trash_selection', { mailboxId, ids });
      listCache.clear();
      if (currentNavigation.current !== navigation) return;
      setChecked((current) => current.filter((id) => !ids.includes(id)));
      await refreshRows();
    } catch (reason) { if (currentNavigation.current === navigation) reportError(reason); }
  }

  function readThreadPage(ownerId: string, threadId: string, params: object = {}, signal?: AbortSignal) {
    return api.call<ThreadPage | Message[]>('thread', { mailboxId: ownerId, threadId, page: true, ...params }, signal);
  }

  function showReading(messages: Message[], ownerId: string, id: string, context: boolean, snapshot?: ThreadPage) {
    const visible = visibleThread(messages, ownerId, id);
    const mail = visible.find((item) => item.id === id);
    if (readerOpen) replaceRoute.current = true;
    setSelected(id);
    setThreadView(context);
    setThreadPage(snapshot);
    setHadOlderPage(Boolean(snapshot?.older));
    setHadNewerPage(Boolean(snapshot?.newer));
    setNewMessage('');
    setPageStatus(undefined);
    setBodyErrors(new Set());
    setExpanded(new Set([id]));
    setThread(visible);
    setPendingReader(undefined);
    if (mail && (!mail.read || mail.readByViewer === false)) void update([id], { read: true }, false, ownerId);
  }

  async function openConversation(ownerId: string, threadId: string, request: number, anchor?: Message) {
    const result = await readThreadPage(ownerId, threadId, anchor ? { anchorId: anchor.id } : {});
    if (currentNavigation.current !== navigation || request !== openSequence.current) return;
    const items = visibleThread(Array.isArray(result) ? result : threadRows(result), ownerId, anchor?.id);
    const focusId = anchor?.id ?? (Array.isArray(result)
      ? items.slice().reverse().find((mail) => !mail.read)?.id ?? items.at(-1)?.id
      : result.targetId ?? items.at(-1)?.id);
    if (!focusId) return;
    const focus = anchor ?? (Array.isArray(result) ? items.find((item) => item.id === focusId)
      : await api.call<Message>('get', { mailboxId: ownerId, id: focusId, includeThreadSize: true }));
    if (!focus || focus.mailboxId !== ownerId || focus.id !== focusId ||
        currentNavigation.current !== navigation || request !== openSequence.current) return;
    showReading(mergeThreadRows(items, [focus]), ownerId, focusId, true, Array.isArray(result) ? undefined : result);
    return focus;
  }

  async function open(message: Pick<Message, 'id' | 'mailboxId' | 'threadId' | 'threadSize'>, linked = false, restoreConversation = false) {
    if (!linked) { setTarget(null); setLinkedId(null); }
    const ownerId = message.mailboxId;
    if (!byId.has(ownerId) || (!globalSearch && ownerId !== mailboxId)) return;
    const request = ++openSequence.current;
    const pane = workspace.current;
    const source = pane && messageButton(pane, ownerId, message.id);
    if (pane && source) listScroll.current = {
      top: pane.scrollTop, mailboxId: ownerId, messageId: message.id, threadId: message.threadId,
      offset: source.getBoundingClientRect().top - pane.getBoundingClientRect().top,
    };
    setPendingReader({ navigation });
    setError();
    try {
      const grouped = !linked && inboxReadingMode && conversations;
      if (grouped && message.threadId && message.threadSize !== undefined) {
        return await openConversation(ownerId, message.threadId, request);
      }
      const detail = await api.call<Message>('get', { mailboxId: ownerId, id: message.id, includeThreadSize: true });
      if (currentNavigation.current !== navigation || request !== openSequence.current) return;
      if (detail.mailboxId !== ownerId || detail.id !== message.id) return;
      if (isEditableDraft(detail)) { compose(detail); return; }
      if ((grouped || restoreConversation) && detail.threadId) return await openConversation(ownerId, detail.threadId, request, detail);
      showReading([detail], ownerId, detail.id, false);
      return detail;
    } catch (reason) {
      if (currentNavigation.current === navigation && request === openSequence.current) {
        returnToList.current = !readerOpen;
        reportError(reason);
      }
    } finally {
      if (currentNavigation.current === navigation && request === openSequence.current) setPendingReader(undefined);
    }
  }

  async function setReadingContext(next: boolean) {
    if (!readerMessage || !readerMailboxId) return;
    if (!next) {
      ++openSequence.current;
      replaceRoute.current = true;
      setPageStatus(undefined);
      setThreadView(false);
      return;
    }
    if (threadView || !readerThreadId) return;
    const request = ++openSequence.current;
    setError();
    try { await openConversation(readerMailboxId, readerThreadId, request, readerMessage); }
    catch (reason) {
      if (currentNavigation.current === navigation && request === openSequence.current) reportError(reason);
    }
  }

  function historyControl(direction: 'older' | 'newer' | 'latest', label: string, available: boolean) {
    const active = pageStatus?.direction === direction;
    return <div className="thread-page-control">
      <button type="button" className="quiet" aria-disabled={!available || Boolean(pageStatus && !pageStatus.error)}
        onClick={() => available && void loadThreadPage(direction)}>{label}</button>
      {active && <span role={pageStatus.error ? 'alert' : 'status'}>{pageStatus.error ? m.threadPageFailed() : m.loadingMessage()}</span>}
    </div>;
  }

  function changeReadingMode(next: boolean) {
    if (next === conversations) return;
    setConversations(conversationPreference(userId, next));
    setPage(0);
  }

  async function expandMessage(mail: Message, select = false) {
    if (!select && expanded.has(mail.id) && !bodyErrors.has(mail.id)) {
      setExpanded((current) => new Set([...current].filter((id) => id !== mail.id)));
      return;
    }
    if (select) setSelected(mail.id);
    setExpanded((current) => new Set(current).add(mail.id));
    if (mail.summaryOnly) {
      const request = openSequence.current;
      if (pendingBodies.current.get(mail.id) === request) return;
      pendingBodies.current.set(mail.id, request);
      setBodyErrors((current) => new Set([...current].filter((id) => id !== mail.id)));
      try {
        const detail = await api.call<Message>('get', { mailboxId: mail.mailboxId, id: mail.id, includeThreadSize: true });
        if (request !== openSequence.current || currentNavigation.current !== navigation) return;
        if (!detail || detail.mailboxId !== mail.mailboxId || detail.id !== mail.id) throw new Error('Missing message');
        setThread((current) => mergeThreadRows(current, [detail]));
      } catch {
        if (request === openSequence.current && currentNavigation.current === navigation) {
          setBodyErrors((current) => new Set(current).add(mail.id));
        }
        return;
      } finally {
        if (pendingBodies.current.get(mail.id) === request) pendingBodies.current.delete(mail.id);
      }
    }
    if (!mail.read || mail.readByViewer === false) void update([mail.id], { read: true }, false, mail.mailboxId);
  }

  async function loadThreadPage(direction: 'older' | 'newer' | 'latest') {
    if (!readerMailboxId || !readerThreadId || (pageStatus && !pageStatus.error)) return;
    const cursor = direction === 'older' ? threadPage?.older : threadPage?.newer;
    if (direction !== 'latest' && !cursor) return;
    const request = openSequence.current;
    if (direction === 'older') preserveReaderPosition();
    setPageStatus({ direction, error: false });
    try {
      const result = await readThreadPage(readerMailboxId, readerThreadId, direction === 'latest' ? { latest: true } : { cursor, direction });
      if (currentNavigation.current !== navigation || request !== openSequence.current) return;
      if (Array.isArray(result)) { setPageStatus(undefined); return; }
      const incoming = threadRows(result);
      if (direction === 'latest') {
        const latest = incoming.at(-1);
        if (!latest) { setPageStatus(undefined); return; }
        const detail = await api.call<Message>('get', { mailboxId: readerMailboxId, id: latest.id, includeThreadSize: true });
        if (currentNavigation.current !== navigation || request !== openSequence.current) return;
        if (!detail || detail.mailboxId !== readerMailboxId || detail.id !== latest.id) throw new Error('Missing message');
        showReading(mergeThreadRows(incoming, [detail]), readerMailboxId, latest.id, true, result);
        return;
      }
      if (direction === 'older') preserveReaderPosition();
      setThread((current) => mergeThreadRows(current, incoming));
      setThreadPage((current) => current && { ...current, [direction]: result[direction], total: result.total });
      setPageStatus(undefined);
    } catch {
      if (currentNavigation.current === navigation && request === openSequence.current) {
        if (direction === 'older') preserveReaderPosition();
        setPageStatus({ direction, error: true });
      }
    }
  }

  const replyToLinkedMessage = useEffectEvent((mail: Message) => {
    const owner = byId.get(mail.mailboxId);
    if (owner?.sendAs.length && !owner.transportDisabled && mail.status === 'received' && replyRecipients(owner, mail).to.length) {
      replyTo(owner, mail, 'reply');
    }
  });
  const openLinkedMessage = useEffectEvent(async (next: NonNullable<typeof target>) => {
    try {
      if ((next.organization && next.organization !== organizationId) || next.mailboxId !== mailboxId ||
          !byId.has(next.owner) || view !== 'mail') return;
      if (next.message) {
        const detail = await open({ id: next.message, mailboxId: next.owner }, true, next.conversation);
        if (detail && next.reply) replyToLinkedMessage(detail);
      } else if (next.threadId) {
        const request = ++openSequence.current;
        setPendingReader({ navigation });
        try {
          await openConversation(mailboxId, next.threadId, request);
        } catch (reason) {
          if (request === openSequence.current && currentNavigation.current === navigation) reportError(reason);
        } finally {
          if (request === openSequence.current && currentNavigation.current === navigation) setPendingReader(undefined);
        }
      }
    } finally { setTarget((current) => current === next ? null : current); }
  });
  useEffect(() => {
    if (target && canSavePosition && (workspaceReady || !target.reply)) void openLinkedMessage(target);
  }, [target, canSavePosition, target?.reply && workspaceReady]);

  async function copyDraft(source: Message, forward: boolean) {
    const mailbox = byId.get(source.mailboxId);
    if (!mailbox || copying) return;
    const request = openSequence.current;
    setCopying(true);
    setError();
    try {
      const next = forward ? replyDraft(mailbox, source, 'forward') : importedDraft(mailbox, source);
      const copies = await api.copyAttachments(source);
      const body = source.html ? copyMailMarkup(source.html, source.attachments, copies) : textMarkup(source.text);
      const html = forward
        ? `${next.html || '<p></p>'}<blockquote>${textMarkup(m.forwardAttribution({ sender: source.from }))}${body}</blockquote>`
        : body;
      const saved = await api.call<Message | { conflict: true }>('save', { ...next, html, attachments: [...copies.values()] });
      if ('conflict' in saved) throw new MailError(m.copyFailed);
      listCache.clear();
      if (currentNavigation.current !== navigation || request !== openSequence.current) return;
      compose(saved);
      void refreshRows();
    } catch (reason) { if (currentNavigation.current === navigation && request === openSequence.current) reportError(reason); }
    finally { setCopying(false); }
  }

  function changePage(next: number) {
    setTarget(null); setLinkedId(null);
    ++openSequence.current;
    setShowFolders(false);
    workspace.current?.scrollTo(0, 0);
    setPage(next); setThread([]); setSelected(''); setChecked([]); setPendingReader(undefined);
  }
  const composeContext = useRef({ drafts, byId });
  useLayoutEffect(() => { composeContext.current = { drafts, byId }; }, [drafts, byId]);
  function compose(initial: Message, replyAction?: ReplyAction) {
    ++replySequence.current;
    const { drafts } = composeContext.current;
    if (drafts.length >= MAX_DRAFT_WINDOWS && !drafts.some((window) => draftKey(window.initial) === draftKey(initial))) {
      const owner = authorizedDrafts?.find(({ id }) => id === drafts[0]?.initial.mailboxId);
      setError(() => m.tooManyDraftWindows({ mailbox: owner?.name || m.mailbox() }));
      return;
    }
    setDraftOwner(initial.mailboxId);
    setDrafts((current) => openDraftWindow(current, initial, replyAction));
  }
  function replyTo(owner: Mailbox, mail: Message, mode: ReplyAction) {
    const existing = drafts.find(({ initial, replyAction }) => replyAction === mode &&
      initial.mailboxId === owner.id && initial.replyToId === mail.id);
    if (existing) compose(existing.initial, mode);
    else if (!usesDeliverySender(owner, mail)) compose(replyDraft(owner, mail, mode), mode);
    else {
      const request = ++replySequence.current;
      const reader = openSequence.current;
      void replyDelivery(api, owner.id, mail.id).then((delivery) => {
        if (request !== replySequence.current || reader !== openSequence.current || currentNavigation.current !== navigation) return;
        const latestOwner = composeContext.current.byId.get(owner.id);
        if (!latestOwner?.sendAs.length) return;
        compose(replyDraft(latestOwner, mail, mode, latestOwner === owner ? delivery : undefined), mode);
      });
    }
    if (!mobile && existing && existing.mode !== 'minimized') {
      const slot = existing.mode === 'inline' ? inlineSlot.current : draftTray.current;
      if (existing.mode === 'inline') slot?.scrollIntoView({ block: 'nearest' });
      slot?.querySelector<HTMLElement>('.draft-window:not(.minimized):not([hidden]) .tiptap')?.focus();
    }
  }
  function changeFilters({ edition, ...next }: MessageFilterState) {
    setFilters(next);
    setPosition((previous) => previous.edition === edition ? previous : { ...previous, edition });
    changePage(0);
  }
  function searchMail(event: FormEvent) { event.preventDefault(); setView('mail'); setError(); setQuery(search.trim()); changePage(0); }
  const filtered = Boolean(query || after || before || filters.unread || filters.hasAttachments);
  const listShowsRecipients = !query && (folder === 'sent' || folder === 'drafts');
  const recipientLabel = (to: string[]) => to.join(', ') || m.toFieldEmpty();
  const labelsFor = (mailbox?: Mailbox) => new Map<string, string>([...folders(), ...(mailbox?.folders ?? []).map((name) => [name, name] as const)]);
  const folderLabels = labelsFor(mailbox);
  const mailboxRows = rows.filter((item) => globalSearch ? byId.has(item.mailboxId) : item.mailboxId === mailboxId);
  const range = mailboxRows.length ? `${page * PAGE_SIZE + 1} - ${page * PAGE_SIZE + mailboxRows.length}` : '0';
  const showPager = page > 0 || hasMore;
  const rowIds = mailboxRows.map((row) => row.id);
  const recovered = mailbox && !query && folder === 'drafts' ? recoveries(userId, mailbox.id).filter((item) => !rowIds.includes(item.id)) : [];
  const selectedIds = checked.filter((id) => rowIds.includes(id));
  const selectedInTrash = selectedIds.every((id) => mailboxRows.find((row) => row.id === id)?.folder === 'trash');
  const moveFolders = [...labelsFor(readerMailbox)].filter(([key]) => !['drafts', 'outbox', 'sent'].includes(key));
  const canSend = Boolean(mailbox?.sendAs.length);
  const noticeTenant = configuredOrganizations.find(({ id }) => id === organizationId);
  const preferredNoticeSender = noticeTenant?.mailboxNoticeSender;
  const noticeSender = preferredNoticeSender ? mailboxes.find((item) => item.sendAs.includes(preferredNoticeSender))
    : canSend ? mailbox : mailboxes.find((item) => item.sendAs.length);

  return <div className="desk" data-embedded={mobileFestapp() ? '' : undefined}>
    <header className="topbar" inert={modalCompose || undefined}>
      {canSavePosition ? <button type="button" className="brand-home" title={m.folderInbox()} onClick={() => navigateFolder('inbox')}>
        <MailBrandLabel /><span className="mail-sr-only"> - {m.folderInbox()}</span>
      </button> : <MailBrandLabel />}
      {Boolean(context?.organizations.length) && <div className="mailbox-switcher">
        {(context?.organizations.length ?? 0) > 1 && <label><span>{m.organization()}</span>
          <MailSelect label={m.organization()} value={organizationId ?? ''} onChange={(value) => {
            setOrganizationId(Number(value)); navigateFolder('', '');
          }} options={context?.organizations.map((item) => ({ value: item.id, label: item.name })) ?? []} />
        </label>}
        <MailboxSwitcher key={organizationId} items={mailboxes} value={mailboxId} counts={mailboxCounts?.counts}
          unavailable={mailboxCounts?.unavailable} change={(id) => navigateFolder('inbox', id)} />
      </div>}
      <form role="search" className="search" onSubmit={searchMail}>
        <button type="submit" disabled={!mailbox} aria-label={m.search()} title={m.search()}><MailIcon name="search" /></button>
        <input type="search" maxLength={160} placeholder={mobile ? m.search() : m.searchMailbox()} aria-label={m.searchMailbox()} value={search} onChange={(event) => setSearch(event.target.value)} disabled={!mailbox} />
        {query && <button type="button" aria-label={m.clearSearch()} title={m.clearSearch()} onClick={() => { setSearch(''); setQuery(''); changePage(0); }}>
          <MailIcon name="close" />
        </button>}
        {mailboxes.length > 1 && <MailSelect className="search-scope" searchScope label={m.searchScope()}
          value={searchScope} onChange={(value) => {
            setSearchScope(value === 'all' ? 'all' : 'current');
            if (query) { setError(); changePage(0); }
          }} options={[
            { value: 'all', label: m.allMailboxes() },
            { value: 'current', label: m.currentMailbox() },
          ]} />}

      </form>
      <div className="actions"><button ref={foldersButton} className="mobile-only" aria-label={m.folders()} aria-expanded={showFolders} aria-controls="mail-folders" onClick={() => setShowFolders(!showFolders)}><MailIcon name="menu" /></button>
      <AccountMenu profile={context?.profile} organization={organization?.name}
        appOrigin={mobileFestapp() ? undefined : configuredOrganizations.find(({ id }) => id === organizationId)?.appOrigin} inApp={Boolean(mobileFestapp())} signOut={signOut}
        offlineImages={offlineImages} changeOfflineImages={(enabled) => postToMobile({ type: 'offlineImages', enabled })} />
    </div></header>
    <aside ref={foldersPanel} id="mail-folders" onKeyDown={(event) => {
      if (showFolders && event.key === 'Escape') {
        setShowFolders(false);
        foldersButton.current?.focus();
      }
    }} className={`rail ${showFolders ? 'rail-open' : ''}`} aria-label={m.mailFolders()} inert={modalCompose || undefined}>
      {canSend && mailbox && <button ref={composeButton} className="primary new-mail" onClick={() => { compose(blankDraft(mailbox)); setView('mail'); setShowFolders(false); }}><MailIcon name="compose" />{m.compose()}</button>}
      {mailbox && <nav>{[...folderLabels].map(([value, name]) => <button key={value} className="folder-option"
        aria-current={folder === value && view === 'mail' ? 'page' : undefined} aria-label={value === 'inbox' ? name : undefined}
        aria-describedby={value === 'inbox' ? inboxUnreadId : undefined} onClick={() => navigateFolder(value)}>{name}
        {value === 'inbox' && <span id={inboxUnreadId}><UnreadCount count={mailboxCounts?.counts?.get(mailbox.id)}
          unavailable={mailboxCounts?.unavailable} /></span>}
      </button>)}</nav>}
      <nav className="settings-links">{newsletterOrganization && newsletterOrganization === organizationId && !mobileFestapp() &&
        <a className="newsletter-nav" href={newsletterUrl(newsletterOrganization)}>{m.newsletters()}</a>}{mailbox && <button aria-current={view === 'settings' ? 'page' : undefined} onClick={() => { setSettingsSection('personal'); setView('settings'); setShowFolders(false); }}>{m.mailboxSettings()}</button>}
      {organization?.admin && <button aria-current={view === 'admin' ? 'page' : undefined} onClick={() => { setView('admin'); setShowFolders(false); }}>{m.mailAdmin()}</button>}</nav>
    </aside>
    <main ref={workspace} className="workspace" tabIndex={0} inert={modalCompose || undefined}>
      {error && <div className="error notice" role="alert">{error}<button className="quiet" onClick={() => setError()}>{m.close()}</button></div>}
      {view === 'admin' && organization?.admin ? <Admin key={organization.id} api={api} organization={organization} userId={userId} change={refreshContext}
        noticeTenant={noticeTenant} noticeSender={noticeSender} /> :
      view === 'settings' && mailbox ? <MailboxSettings connection={connection} conversations={conversations} changeReadingMode={changeReadingMode} section={settingsSection} selectSection={setSettingsSection} key={mailbox.id} api={api} mailbox={mailbox} change={refreshContext} imageSettings={imageSettings} /> :
      !mailbox || !organization?.enabled ? <section className="panel empty"><h1>{m.mail()}</h1>{!context && !error ? <MailSkeleton message={m.loadingMail()} /> : context && <p>{!organization?.enabled ? m.mailDisabled() : m.noMailboxAccess()}</p>}
        {context && organization?.enabled && !mailbox && (organization.admin
          ? <button type="button" className="primary" onClick={() => setView('admin')}>{m.mailAdmin()}</button>
          : <p>{m.askForMailbox()}</p>)}</section> :
      (readerLoading ? <section className="panel thread" onKeyDown={(event) => {
        if (event.key === 'Escape') closeReader();
      }}>
        <header className="panel-heading thread-heading">
          <button ref={readerLoadingBack} type="button" className="quiet" onClick={closeReader}><MailIcon name="back" />{m.backToMail()}</button>
        </header>
        <MailSkeleton message={m.loadingMessage()} kind="reader" />
      </section> : !readerMessage || !readerMailbox ? <section className={`panel messages${inboxReadingMode ? ' messages-inbox' : ''}`} aria-label={m.messagesList()}>
          <header className="panel-heading list-heading"><div><h1 ref={listHeading} tabIndex={-1}>{query ? m.searchResults() : folderLabels.get(folder) ?? folder}</h1><p>{globalSearch ? m.allMailboxes() : query ? m.wholeMailbox() : mailbox.address}</p></div>
          </header>
          {!globalSearch && <AbsenceBanner mailbox={mailbox} edit={() => {
            setSettingsSection('absence'); setView('settings'); setShowFolders(false);
          }} />}
          <MessageFilters filters={filters} change={changeFilters} editions={Boolean(historyCutoff)} />
          {((!globalSearch && mailboxRows.length > 0) || showPager || total !== undefined) && <div className="actions bulk">
            {!globalSearch && mailboxRows.length > 0 && <label className="check"><input type="checkbox" checked={selectedIds.length === mailboxRows.length} onChange={(event) => setChecked(event.target.checked ? rowIds : [])} />{m.selectAll()}</label>}
            {mailboxRows.length > 0 && folder === 'trash' && !filtered && mailbox.manage && <button type="button" className="quiet" onClick={() => {
              if (confirm(m.confirmEmptyTrash())) void api.call('empty_trash', { mailboxId }).then(() => {
                listCache.clear();
                if (currentNavigation.current === navigation) { setThread([]); return refreshRows(); }
              }).catch((reason) => reportError(reason));
            }}>{m.emptyTrash()}</button>}
            {selectedIds.length > 0 && <><button onClick={() => void update(selectedIds, { folder: 'archive' }, true)}>{m.archive()}</button>
              {folder === 'trash'
                ? mailbox.manage && selectedInTrash && <button type="button" onClick={() => setTrashSelection({ ids: selectedIds, navigation })}>{m.deletePermanently()}</button>
                : <button onClick={() => void update(selectedIds, { folder: 'trash' }, true)}>{m.trash()}</button>}
              <button onClick={() => void update(selectedIds, { read: false })}>{m.markUnread()}</button>
              <MailSelect label={m.moveToFolder()} value="" placeholder={m.move()}
                onChange={(folder) => void update(selectedIds, { folder }, true)}
                options={moveFolders.filter(([key]) => key !== folder).map(([value, label]) => ({ value, label }))} />
              {(mailbox.labels?.length ?? 0) > 0 && <MailSelect label={m.addLabel()} value="" onChange={(label) => {
                if (label) void Promise.all(selectedIds.map((id) => update([id], { labels: [...new Set([...(mailboxRows.find((item) => item.id === id)?.labels ?? []), label])] })));
              }} options={mailbox.labels.map((label) => ({ value: label, label }))} />}</>}

            {(showPager || total !== undefined) && <div className="actions pagination">
              {total !== undefined ? <span>{m.messageRangeTotal({ range, total })}</span> : mailboxRows.length > 0 && <span>{range}</span>}
              {showPager && <>
                <button disabled={page === 0 || loading} onClick={() => changePage(page - 1)}>{m.previous()}</button>
                <button disabled={!hasMore || loading} onClick={() => changePage(page + 1)}>{m.next()}</button>
              </>}
            </div>}
          </div>}
          {loading && mailboxRows.length === 0 && <MailSkeleton message={query ? m.searchingMessages() : m.loadingMail()} kind={query ? 'search' : 'list'} />}
          {!loading && !listUnavailable && mailboxRows.length === 0 && !recovered?.length && <p className="empty" role="status">
            {filtered ? m.noMatchingMessages() : folder === 'sent' ? m.emptySent() : m.emptyList()}
          </p>}
          {(mailboxRows.length > 0 || recovered.length > 0) && <table className={`message-list${inboxReadingMode ? ' message-list-inbox' : ''}`} aria-label={m.messagesList()}>
            <thead><tr>
              <th className="message-control" scope="col" colSpan={globalSearch ? 1 : 2}><span className={globalSearch || inboxReadingMode ? 'mail-sr-only' : undefined}>{globalSearch ? m.searchStarColumn() : m.select()}</span></th>
              <th className="message-sender" scope="col"><span className={inboxReadingMode ? 'mail-sr-only' : undefined}>{listShowsRecipients ? m.to() : m.from()}</span></th>
              <th scope="col"><span className={inboxReadingMode ? 'mail-sr-only' : undefined}>{m.subject()}</span></th>
              <th className="message-date" scope="col"><span className={inboxReadingMode ? 'mail-sr-only' : undefined}>{m.messageDate()}</span></th>
            </tr></thead>
            <tbody>{recovered.map((row) => <tr key={row.id}><td colSpan={5}><button className="message-open" onClick={() => compose(row)}>
              <strong>{row.subject || m.noSubject()}</strong><span>{row.to.length > 0 && <>{m.to()} </>}{recipientLabel(row.to)}</span><span>{m.recoveredDraft()}</span>
            </button></td></tr>)}
            {mailboxRows.map((row) => {
              const senders = [row, ...(row.threadParticipants ?? []).filter((sender) =>
                sender.from.toLowerCase() !== row.from.toLowerCase() ||
                Boolean(sender.sentByViewer) !== Boolean(row.sentByViewer))].slice(0, 3);
              const correspondent = listShowsRecipients ? recipientLabel(row.to) : senders.map(senderLabel).join(', ');
              const correspondentDetails = listShowsRecipients ? correspondent : senders.map(senderDetails).join(', ');
              const read = row.conversationRead ?? row.read;
              const fullDate = date(row.date);
              const rowDate = fullDate && <time dateTime={row.date} title={fullDate} aria-label={fullDate}>{date(row.date, true)}</time>;
              const resultAddress = globalSearch && byId.get(row.mailboxId)?.address;
              return <tr className={`message-row ${read ? '' : 'unread'} ${checked.includes(row.id) ? 'selected' : ''}`} key={`${row.mailboxId}/${row.id}`}
                onClick={(event) => { if (event.target instanceof Element && !event.target.closest('button,input,label')) void open(row); }}>
                {!globalSearch && <td className="message-control"><label className="message-select"><input aria-label={row.subject ? m.selectMessage({ subject: row.subject }) : m.selectUntitled()} type="checkbox" checked={checked.includes(row.id)} onChange={(event) => setChecked(event.target.checked ? [...checked, row.id] : checked.filter((id) => id !== row.id))} />
                  <span aria-hidden="true">{initials(correspondent)}</span></label></td>}
                <td className="message-control star-cell"><button type="button" className="star" aria-pressed={row.starred}
                  aria-label={row.starred ? m.unstar() : m.star()} onClick={() => void update([row.id], { starred: !row.starred }, false, row.mailboxId)}><MailIcon name="star" filled={row.starred} /></button></td>
                <td className="message-sender"><span dir="auto" title={correspondentDetails}>{correspondent}</span></td>
                <td><button className="message-open" data-mailbox-id={row.mailboxId} data-message-id={row.id} data-thread-id={row.threadId}
                  onKeyDown={(event) => {
                    if (event.altKey || event.ctrlKey || event.metaKey || event.shiftKey) return;
                    if (event.key !== 'ArrowDown' && event.key !== 'ArrowUp') return;
                    const current = event.currentTarget.closest('tr');
                    const next = event.key === 'ArrowDown' ? current?.nextElementSibling : current?.previousElementSibling;
                    event.preventDefault();
                    next?.querySelector<HTMLButtonElement>('.message-open')?.focus();
                  }} onClick={() => void open(row)}><span className="mobile-correspondent"><span dir="auto" title={correspondentDetails}>{listShowsRecipients && row.to.length > 0 && <span className="mail-sr-only">{m.to()} </span>}{correspondent}</span>{rowDate}</span>
                  {!read && <span className="mail-sr-only">{m.unread()}</span>}
                  {resultAddress && <span className="result-mailbox" title={resultAddress}>{resultAddress}</span>}
                  {row.folder === 'drafts' && !row.archivedSource &&
                    <span className="draft-row-status">{m.draftIndicator()}</span>}
                  <span className="message-subject">
                    <strong title={row.subject}>{row.subject || m.noSubject()}</strong>
                    {inboxReadingMode && conversations && (row.threadSize ?? 0) > 1 &&
                      <small className="chip thread-count" aria-label={m.threadMessageCount({ count: row.threadSize! })}>{row.threadSize}</small>}
                    {row.replied && <RepliedIndicator />}
                    <SpamVerdictBadge verdict={row.spamVerdict ?? (row.conversationSuspicious ? 'suspicious' : undefined)} />
                  </span>
                  <span className="message-preview">
                    <MessageSnippet text={row.text} html={row.html} />
                    {row.attachments.length > 0 && <span className="message-attachment" title={m.attachment()}>
                      <MailIcon name="attachment" /><span className="mail-sr-only">{m.attachment()}</span>
                    </span>}
                  </span>
                  {row.labels.length > 0 && <span className="chips" title={row.labels.join(', ')}>{row.labels.map((label) => <small className="chip" key={label}>{label}</small>)}</span>}</button></td>
                <td className="message-date">{rowDate}</td>
              </tr>;
            })}</tbody>
          </table>}
        </section> : <section className="panel thread" aria-labelledby="thread-heading"
          onKeyDown={(event) => {
            if (event.key === 'Escape' && !event.defaultPrevented && !(event.target instanceof Element && event.target.closest('dialog'))) readerBack();
          }}>
          <div className="reader-chrome" ref={readerChrome} data-grouped={threadSize > 1 ? '' : undefined}>
            <ReaderToolbar key={readerMessage.id} mail={readerMessage} mailbox={readerMailbox} folders={moveFolders}
              close={readerBack} update={(ids, fields, close) => update(ids, fields, close, readerMailbox.id)} multiple={mailboxThread.length > 1} />
            {globalSearch && <p className="result-mailbox">{readerMailbox.address}</p>}
            <div className="reader-subject">
              <h1 id="thread-heading" ref={readerHeading} tabIndex={-1}>{readerMessage.subject || mailboxThread[0].subject || m.noSubject()}</h1>
              {threadSize > 1 && <div className="thread-reading-controls">
                {threadView && <small>{m.threadMessageCount({ count: threadSize })}</small>}
                <button type="button" className="quiet" onClick={() => void setReadingContext(!threadView)}>
                  {threadView ? m.backToMessage() : m.showConversation()}
                </button>
                {showThreadAttachments && <button type="button" className="quiet" aria-expanded={attachmentsOpen}
                  aria-controls="thread-attachment-panel" onClick={() => setAttachmentReader(attachmentsOpen ? null : readerScope)}>
                  {m.threadAttachments()}
                </button>}
              </div>}
            </div>
            {readerMessage.labels.length > 0 && <div className="chips reader-labels">
              {readerMessage.labels.map((label) => <small className="chip" key={label}>{label}</small>)}
            </div>}
            {threadView && threadPage && <div className="thread-new-message" role="status">
              {newMessage && historyControl('latest', m.jumpToNewMessage() + ' · ' + m.messageUnread(), true)}
            </div>}
          </div>
          {showThreadAttachments && <div id="thread-attachment-panel" hidden={!attachmentsOpen}>
            {attachmentsOpen && readerThreadId && <ConversationAttachments api={api} mailboxId={readerMailbox.id}
              threadId={readerThreadId} formatDate={date}
              download={(mail, file) => void download(api, mail, file).catch((reason) => reportError(reason))} />}
          </div>}
          {threadView && threadPage && hadOlderPage &&
            historyControl('older', m.loadOlderMessages(), Boolean(threadPage.older))}
          {mailboxThread.map((mail) => {
            const summarized = threadView && threadSize > 1;
            const open = !summarized || expanded.has(mail.id);
            const current = mail.id === selected;
            const unread = !mail.read;
            const status = unread ? m.messageUnread() : mail.status ? DELIVERY.get(mail.status)?.() : undefined;
            return <article key={`${mail.mailboxId}:${mail.id}`} className={`thread-mail${summarized ? ' thread-entry' : ''}${current ? ' thread-target' : ''}`}
              data-message-id={mail.id} tabIndex={-1} ref={current ? linkedArticle : undefined}>
              <MessageHeader api={api} mail={mail} mailbox={readerMailbox} timestamp={date(mail.date)} shortDate={date(mail.date, true)}
                open={open} current={current} bodyId={`mail-body-${mail.id}`} toggle={summarized ? () => void expandMessage(mail) : undefined}
                status={status} star={() => void update([mail.id], { starred: !mail.starred }, false, mail.mailboxId)}
                copying={copying} reply={(mode) => replyTo(readerMailbox, mail, mode)} forward={() => void copyDraft(mail, true)}
                download={() => void download(api, mail, { id: 'original', name: `${mail.id}.eml`, size: 0, type: 'message/rfc822' }).catch((reason) => reportError(reason))} />
              <div id={`mail-body-${mail.id}`} className="thread-content" hidden={!open}>
                {open && (mail.summaryOnly ? bodyErrors.has(mail.id)
                  ? <div role="alert" className="thread-page-control">{m.threadPageFailed()}
                      <button type="button" className="quiet" onClick={() => void expandMessage(mail, true)}>{m.threadRetry()}</button></div>
                  : <MailSkeleton message={m.loadingMessage()} kind="reader" />
                : <>
                  <SpamVerdictBadge verdict={mail.spamVerdict} />
                  {mail.replied && <p className="message-replied"><RepliedIndicator /></p>}
                  {mail.author && mail.status && SENT_STATUSES.has(mail.status) && <p className="message-author">{m.author({ name: mail.author })}</p>}
                  {mail.status === 'draft' && mail.folder === 'trash' && <p className="message-delivery-status">{m.discardedDraft()}</p>}
                  {mail.status && DELIVERY.has(mail.status) && <p className="message-delivery-status">{DELIVERY.get(mail.status)?.()}</p>}
                  <MessageBody api={api} mail={mail} imageSettings={imageSettings} />
                  {mail.archivedSource && mail.folder === 'drafts' && readerMailbox.sendAs.length > 0 && <button disabled={copying} onClick={() => void copyDraft(mail, false)}>{m.editableCopy()}</button>}
                  {mail.attachments.length > 0 && <MessageAttachments api={api} mail={mail} download={(file) => void download(api, mail, file).catch((reason) => reportError(reason))} />}
                </>)}
              </div>
            </article>;
          })}
          {threadView && hadNewerPage && historyControl('newer', m.loadNewerMessages(), Boolean(threadPage?.newer))}
          <div ref={inlineSlot} className="thread-reply" />
        </section>)}
    </main>
    {trashSelection?.navigation === navigation && <dialog {...dialogBackdrop} className="panel mail-confirmation" aria-labelledby="mail-confirmation-text"
      ref={(dialog) => { if (dialog && !dialog.open) dialog.showModal(); }}
      onClose={(event) => {
        setTrashSelection(undefined);
        if (event.currentTarget.returnValue === 'delete' && currentNavigation.current === trashSelection.navigation) {
          void deleteTrashSelection(trashSelection.ids);
        }
      }}>
      <form method="dialog">
        <p id="mail-confirmation-text">{m.confirmDeleteTrashSelection({ count: trashSelection.ids.length })}</p>
        <div className="actions">
          <button type="submit" value="cancel" autoFocus>{m.cancel()}</button>
          <button type="submit" value="delete">{m.deletePermanently()}</button>
        </div>
      </form>
    </dialog>}
    {view === 'mail' && organization?.enabled && mailbox && readerMailbox && readerMessage &&
      activeWindow?.mode !== 'inline' && readerMessage.status !== 'draft' &&
      <div className="thread-actions" ref={replyBar} inert={modalCompose || undefined} role="group"
        aria-label={m.messageActionsFor({ sender: readerMessage.from })}
        onKeyDown={(event) => { if (event.key === 'Escape') readerBack(); }}>
        <ReplyActions labeled mail={readerMessage} mailbox={readerMailbox} copying={copying}
          reply={(mode) => replyTo(readerMailbox, readerMessage, mode)} forward={() => void copyDraft(readerMessage, true)} />
      </div>}
    <div ref={draftTray} className={`compose-dock${modalCompose ? ' compose-modal' : ''}`}
      role={modalCompose ? 'dialog' : undefined} aria-modal={modalCompose || undefined} aria-labelledby={modalCompose ? modalTitleId : undefined}>
      {placedDrafts.map(({ initial, mode, restoreMode }) => {
        const owner = authorizedDrafts?.find(({ id }) => id === initial.mailboxId);
        if (!owner) return null;
        const key = draftKey(initial);
        const visible = owner.id === composerMailboxId;
        return <Composer key={key} inlineSlot={inlineSlot} draftTray={draftTray} api={api} mailbox={owner} initial={initial} userId={userId} mode={mode} restoreMode={restoreMode}
          visible={visible} modalTitleId={modalCompose && key === activeKey ? modalTitleId : undefined} mobile={mobile}
          timeZone={configuredOrganizations.find(({ id }) => id === owner.organization)?.timeZone}
          refreshSenderPermissions={refreshContext}
          modeChanged={(next) => setDrafts((current) => changeDraftMode(current, key, next))}
          markPersisted={() => {
            listCache.clear();
            setDrafts((current) => current.some((entry) => draftKey(entry.initial) === key && entry.blank)
              ? current.map((entry) => draftKey(entry.initial) === key ? { ...entry, blank: false } : entry)
              : current);
          }}
          close={(submitted, localOnly) => {
            if (submitted) setSendConfirmation(submissionReceipt(submitted));
            if (localOnly) setError(mobileFestapp() ? m.draftSavedInSession : m.draftSavedOnDevice);
            listCache.clear();
            setDrafts((current) => current.filter((entry) => draftKey(entry.initial) !== key));
            if (owner.id === composerMailboxId && currentNavigation.current === navigation) {
              const reply = submitted && initial.replyToId && submitted.replyToId === initial.replyToId &&
                draftKey(submitted) === key && readerScope && currentReader.current === readerScope &&
                submitted.mailboxId === readerMailboxId && submitted.threadId === readerThreadId ? submitted : undefined;
              if (reply) {
                setThread((current) => insertSubmittedReply(current, reply));
                setExpanded((current) => new Set(current).add(reply.id));
                // Supersede any thread snapshot requested before send committed.
                void refreshThread();
              }
              void refreshRows();
              requestAnimationFrame(() => {
                if (document.activeElement !== document.body || currentNavigation.current !== navigation ||
                    currentReader.current !== readerScope) return;
                if (reply) {
                  const row = workspace.current?.querySelector<HTMLElement>(`.thread-mail[data-message-id="${CSS.escape(reply.id)}"]`);
                  row?.focus({ preventScroll: true });
                  row?.scrollIntoView({ block: 'nearest' });
                  return;
                }
                if (replyBar.current && (mode === 'inline' || mobile)) {
                  replyBar.current.querySelector<HTMLButtonElement>('button:enabled')?.focus({ preventScroll: true });
                  return;
                }
                const currentTitle = draftTray.current?.querySelector<HTMLElement>('.draft-window:not(.minimized):not([hidden]) h2');
                (currentTitle ?? composeButton.current ?? foldersButton.current)?.focus({ preventScroll: true });
              });
            }
          }} />;
      })}
    </div>
    <div className="mail-send-confirmation" role="status" aria-atomic="true">
      {sendConfirmation && <span key={`${sendConfirmation.id}/${sendConfirmation.revision}`}>
        <MailIcon name={sendConfirmation.status === 'scheduled' ? 'calendar' : 'send'} />
        {sendConfirmation.status === 'scheduled' ? m.sendConfirmationScheduled()
          : sendConfirmation.status === 'pending' ? m.sendConfirmationPending()
          : m.sendConfirmationSent()}
      </span>}
    </div>
  </div>;
}

export default function Webmail() {
  const change = useDocumentLocale();
  return <ChangeLocale.Provider value={change}><MailSession /></ChangeLocale.Provider>;
}

function MailSession() {
  const [callback] = useState(takeGoogleCallback);
  const parameters = new URLSearchParams(location.search);
  const mobile = mobileFestapp();
  const linked = Boolean(mobile) || parameters.get('festapp') === '1';
  const legacyPopup = linked && !mobile;
  const [colorMode, setColorMode] = useState(() => readMailAppearance(legacyPopup));
  const changeAppearance = useCallback((mode: MailColorMode) => {
    writeMailAppearance(mode);
    setColorMode(mode);
  }, []);
  const [connection, setConnection] = useState<Connection | null>(null);
  const [error, , reportError] = useNotice();
  const bootstrap = useMemo(() => ({}), []);
  const reconnect = useMailRefresh(mobile && !connection ? bootstrap : null, 5_000, async (signal) => {
    try {
      const server = await connect(true, signal);
      if (!signal.aborted) setConnection(server);
    } catch (reason) { if (!signal.aborted) reportError(reason); }
  });
  useEffect(() => {
    if (!mobile || connection) return;
    window.addEventListener(mobileMailResumed, reconnect);
    return () => window.removeEventListener(mobileMailResumed, reconnect);
  }, [mobile, connection, reconnect]);
  const brand = connection?.tenant?.brandName || document.querySelector('title[data-mail-brand]')?.getAttribute('data-mail-brand') || m.brand();
  const title = !mobile && parameters.get('view') === 'newsletters' ? m.newsletterAppTitle() : brand;
  useEffect(() => { document.title = title; }, [title]);
  useLayoutEffect(() => {
    const root = document.documentElement;
    root.dataset.mailColorMode = colorMode;
    return () => { delete root.dataset.mailColorMode; };
  }, [colorMode]);
  useEffect(() => {
    const update = (event: StorageEvent) => {
      if (event.key === mailAppearanceKey || event.key === null) setColorMode(readMailAppearance(legacyPopup));
    };
    window.addEventListener('storage', update);
    return () => window.removeEventListener('storage', update);
  }, [legacyPopup]);
  useEffect(() => {
    if (mobile) return;
    let live = true;
    void connect(linked).then((server) => { if (live) setConnection(server); }).catch((reason) => { if (live) reportError(reason); });
    return () => { live = false; };
  }, [linked, mobile]);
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
  if (!connection) return <SessionStatus message={error && mobile ? m.mobileSessionReconnecting() : error || m.loadingMail()}
    action={error ? m.reload() : undefined} activate={mobile ? reconnect : () => location.reload()} />;
  const search = new URLSearchParams(location.search);
  return <ChangeMailAppearance.Provider value={changeAppearance}><MailAppearance.Provider value={colorMode}><MailBrand.Provider value={{ name: brand, hasLogo: Boolean(connection.tenant?.appOrigin) }}>{(mobileFestapp() || search.get('festapp') === '1')
    ? <FestappMailSession connection={connection}
        organization={mobileFestapp() ? Number(search.get('organization')) : connection.tenant?.id ?? Number(search.get('organization'))} />
    : <DirectMailSession connection={connection} callback={callback} />}</MailBrand.Provider></MailAppearance.Provider></ChangeMailAppearance.Provider>;
}

function SessionStatus({ message, action, activate }: { message: string; action?: string; activate?: () => void }) {
  return <main className="login-wrap"><div className="panel login"><LanguagePicker /><h1><MailBrandLabel /></h1><p role="status">{message}</p>
    {action && <button onClick={activate}>{action}</button>}
    {mobileMailBridge() && <button onClick={() => postToMobile({ type: 'close' })}>{m.close()}</button>}
  </div></main>;
}

function FestappMailSession({ connection, organization }: {
  connection: Connection; organization: number;
}) {
  const mobile = mobileFestapp();
  const newsletterOnly = connection.organizations.some(({ id, newsletterOnly }) => id === organization && newsletterOnly);
  const newsletters = !mobile && (newsletterOnly || new URLSearchParams(location.search).get('view') === 'newsletters');
  const [offlineImages, setOfflineImages] = useState<boolean>();
  const relay = useMemo(() => festappSession(connection.organizations, organization, setOfflineImages),
    [connection, organization]);
  const [user, setUser] = useState<User | null>(null);
  const [unavailable, setUnavailable] = useState(false);
  const [reconnecting, setReconnecting] = useState(false);
  const api = useMemo(() => {
    if (!relay) return null;
    const token = () => relay.getToken().catch((error) => {
      if (!mobile || error instanceof FestappSessionDenied) setUnavailable(true);
      else setReconnecting(true);
      throw error;
    });
    return new MailApi(createClient(connection.origin, connection.publicKey, { accessToken: token }), token);
  }, [connection, mobile, relay]);

  const verify = useMailRefresh(unavailable ? null : api, 15_000, async (signal) => {
    if (!api || !relay) return;
    try {
      const token = await relay.getToken();
      if (signal.aborted) return;
      const { data, error } = await connection.client.auth.getUser(token);
      if (signal.aborted) return;
      if (error?.status === 401 || error?.status === 403 || error?.status === 404) throw new FestappSessionDenied();
      if (error) throw error;
      if (!data.user) throw new FestappSessionDenied();
      const assurance = await api.client.rpc('get_account_assurance_v1', newsletters ? { p_organization: organization } : {}).abortSignal(signal);
      if (signal.aborted) return;
      if (assurance.status === 401 || assurance.status === 403) throw new FestappSessionDenied();
      if (assurance.error) throw assurance.error;
      if (assurance.data !== 'allowed') throw new FestappSessionDenied();
      if (newsletters) {
        setUser(data.user);
        setReconnecting(false);
        return;
      }
      const context = await api.call<Context>('context', {}, signal);
      if (signal.aborted) return;
      const access = context.organizations.find((item) => item.id === organization && item.enabled);
      const hasMailbox = context.mailboxes.some((item) => item.organization === organization);
      const permitted = mobile
        ? hasMailbox && (mobile === 'ios' ? access?.mobileIos : access?.mobileAndroid) === true
        : hasMailbox || access?.admin;
      if (!access || !permitted) throw new FestappSessionDenied();
      setUser(data.user);
      setReconnecting(false);
    } catch (error) {
      if (signal.aborted) return;
      if (!mobile || error instanceof FestappSessionDenied ||
        (error instanceof MailError && error.translate === m.permissionDenied)) setUnavailable(true);
      else setReconnecting(true);
    }
  }, true, mobile ? 'foreground' : 'always');
  useEffect(() => {
    if (!mobile || unavailable) return;
    window.addEventListener(mobileMailResumed, verify);
    return () => window.removeEventListener(mobileMailResumed, verify);
  }, [mobile, unavailable, verify]);

  useEffect(() => {
    if (!mobile || unavailable) return;
    function receiveOfflineImages(event: Event) {
      if (event instanceof CustomEvent && typeof event.detail === 'boolean') setOfflineImages(event.detail);
    }
    window.addEventListener('festapp-mail:offline-images', receiveOfflineImages);
    return () => window.removeEventListener('festapp-mail:offline-images', receiveOfflineImages);
  }, [mobile, unavailable]);

  function exitFestappSession() {
    const here = new URL(location.href);
    here.searchParams.delete('festapp');
    here.searchParams.delete('theme');
    location.replace(here.toString());
  }

  useEffect(() => {
    if (mobile && unavailable) clearMobileMailStorage();
  }, [mobile, unavailable]);

  if ((!api || unavailable) && mobile) return <SessionStatus message={m.mobileSessionUnavailable()} action={m.reload()} activate={() => location.reload()} />;
  if (!api || unavailable) return <SessionStatus message={m.festappSessionUnavailable()} action={m.signIn()} activate={exitFestappSession} />;
  function signOut() {
    if (user) {
      clearRecoveries(user.id);
      clearDraftWorkspace(user.id);
    }
    if (mobile) {
      clearMobileMailStorage();
      postToMobile({ type: 'close' });
    } else {
      window.opener = null;
    }
    setUnavailable(true);
  }
  if (newsletters && user) return <NewsletterStudio key={user.id} api={api} userId={user.id} userEmail={user.email}
    organization={organization} tenant={connection.organizations.find(({ id }) => id === organization)}
    signOut={signOut} />;
  return <>
    {reconnecting && <SessionStatus message={m.mobileSessionReconnecting()} action={m.reload()} activate={verify} />}
    {!user && !reconnecting && <SessionStatus message={m.verifying()} />}
    {user && <div hidden={reconnecting}><Desk key={user.id} api={api} connection={connection} userId={user.id} tenant={connection.tenant?.id}
      offlineImages={offlineImages} configuredOrganizations={connection.organizations} signOut={signOut} /></div>}
  </>;
}

function DirectMailSession({ connection, callback }: { connection: Connection; callback: GoogleCallback | null }) {
  const [session, setSession] = useState<Session | null>();
  const callbackUsed = useRef(false);
  const [checked, setChecked] = useState<{ token: string; decision: string; organization?: number }>();
  const token = session?.access_token;
  const params = new URLSearchParams(location.search);
  const requestedPlatform = connection.organizations.find(({ id }) => id === positiveId(params.get('organization')));
  const [loginPlatform, setLoginPlatform] = useState<number>();
  const initialPlatform = initialLoginPlatform(connection.organizations, callback?.organization || requestedPlatform?.id,
    document.referrer, location.origin);
  const loginOrganization = connection.tenant?.id ?? loginPlatform ?? initialPlatform ?? 0;
  const accountPlatform = connection.shared
    ? connection.organizations.find(({ id }) => session?.user.email?.startsWith(id + '+'))
    : undefined;
  const scope = loginPlatform ?? requestedPlatform?.id ?? accountPlatform?.id;
  const scopedTenant = connection.tenant ?? connection.organizations.find(({ id }) => id === scope);
  const newsletterLink = params.get('view') === 'newsletters' &&
    (connection.tenant || !requestedPlatform || requestedPlatform.id === scopedTenant?.id);
  const newsletterOrganization = scopedTenant && (scopedTenant.newsletterOnly || newsletterLink)
    ? scopedTenant.id : undefined;
  const organization = newsletterOrganization ?? connection.tenant?.id;
  const currentIdentity = token && tokenIdentity(token);
  const sameScope = checked?.organization === organization;
  const assurance = sameScope && checked?.token === token ? checked?.decision : undefined;
  // Renewing MFA can rotate the token in place. Keep the existing Desk mounted
  // during the new server decision, and hide its data until that decision arrives.
  const checkingSameSession = !newsletterOrganization && !assurance && sameScope && checked?.decision === 'allowed'
    && Boolean(currentIdentity && currentIdentity === tokenIdentity(checked.token));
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
      if (live) setChecked({ token, organization, decision: !error && typeof data === 'string' ? data : 'unavailable' });
    });
    return () => { live = false; };
  }, [connection, organization, token]);

  function signOut() {
    if (session) { clearRecoveries(session.user.id); clearDraftWorkspace(session.user.id); }
    setLoginPlatform(undefined);
    void connection.client.auth.signOut({ scope: 'local' });
  }

  function selectLoginPlatform(id: number) {
    if (connection.shared && id !== loginOrganization) {
      // A link to a mailbox or campaign belongs to the platform it opened.
      history.replaceState(history.state, '', '/?organization=' + id);
    }
    setLoginPlatform(id);
  }

  if (session === undefined) return <SessionStatus message={m.verifying()} />;
  if (!session) return <Login connection={connection} callback={callbackUsed.current ? null : callback}
    organizationId={loginOrganization} setOrganizationId={selectLoginPlatform} />;
  if (assurance === 'passkey_enrollment_required') return <PasskeyEnrollment connection={connection} email={session.user.email ?? ''} signOut={signOut} />;
  if (assurance === 'passkey_required') return <PasskeyVerification connection={connection} userId={session.user.id} email={session.user.email ?? ''} signOut={signOut} />;
  if (assurance === 'mfa_required' || assurance === 'proof_required') return <Verification connection={connection} signOut={signOut} />;
  if (!assurance && !checkingSameSession) return <SessionStatus message={m.verifying()} />;
  if (assurance && assurance !== 'allowed') return <main className="login-wrap"><div className="panel login"><LanguagePicker /><h1><MailBrandLabel /></h1><p>{m.verificationRequired()}</p><button onClick={signOut}>{m.signOut()}</button></div></main>;
  if (newsletterOrganization) {
    return <NewsletterStudio key={session.user.id} api={api} userId={session.user.id} userEmail={session.user.email}
      organization={newsletterOrganization} tenant={scopedTenant} signOut={signOut} />;
  }
  return <>
    {checkingSameSession && <SessionStatus message={m.verifying()} />}
    <div hidden={checkingSameSession} style={{ display: checkingSameSession ? 'none' : 'contents' }}>
      <Desk key={currentIdentity || session.user.id} api={api} connection={connection} userId={session.user.id} tenant={connection.tenant?.id}
        loginPlatform={connection.shared ? loginPlatform : undefined} configuredOrganizations={connection.organizations} signOut={signOut} />
    </div>
  </>;
}
