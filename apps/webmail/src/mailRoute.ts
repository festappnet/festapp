import type { MailLocation } from './mailLocation';
import type { MessageFilterState } from './MessageFilters';

export type MailboxSettingsSection = 'personal' | 'shared' | 'absence' | 'aliases' | 'export';

export type MailRoute = MailLocation & {
  organization: number;
  view: 'mail' | 'settings' | 'admin';
  settingsSection?: MailboxSettingsSection;
  page: number;
  filters: Omit<MessageFilterState, 'edition'>;
  message?: string;
  owner?: string;
  conversation?: boolean;
  query: string;
  scope: 'all' | 'current';
};

const uuid = /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i;

function day(value: string | null) {
  if (!value || !/^\d{4}-\d{2}-\d{2}$/.test(value)) return '';
  const date = new Date(value + 'T00:00:00Z');
  return Number.isFinite(date.valueOf()) && date.toISOString().startsWith(value) ? value : '';
}

// The Worker, OAuth callback and Festapp relay keep their existing paths and query strings.
// Search text belongs to this account's browser entry only. A shared result opens directly
// in the mailbox that owns the message, even if the recipient can't see the original list.
export function mailHash(route: MailRoute) {
  const params = new URLSearchParams();
  if (route.view !== 'mail') params.set('view', route.view);
  else if (route.message) params.set('message', route.message);
  if (route.view === 'settings' && route.settingsSection && route.settingsSection !== 'personal') {
    params.set('section', route.settingsSection);
  }
  if (route.page && !route.query) params.set('page', String(route.page + 1));
  if (route.edition) params.set('edition', route.edition);
  if (route.filters.unread) params.set('unread', '1');
  if (route.filters.hasAttachments) params.set('attachments', '1');
  if (route.filters.after) params.set('after', route.filters.after);
  if (route.filters.before) params.set('before', route.filters.before);
  const owner = route.owner || route.mailboxId;
  const folder = owner === route.mailboxId ? route.folder : 'inbox';
  return `#mail/${route.organization}/${owner}/${encodeURIComponent(folder)}${params.size ? '?' + params : ''}`;
}

export function parseMailHash(hash: string, tenant?: number): MailRoute | null {
  const match = /^#mail\/(\d+)\/([^/]+)\/([^/?#]+)(?:\?([^#]*))?$/.exec(hash);
  if (!match) return null;
  const organization = Number(match[1]);
  if (!Number.isSafeInteger(organization) || organization <= 0 || (tenant && tenant !== organization) || !uuid.test(match[2])) return null;
  let folder: string;
  try { folder = decodeURIComponent(match[3]); } catch { return null; }
  if (folder.includes('\0')) return null;
  const params = new URLSearchParams(match[4]);
  const view = params.get('view');
  const section = params.get('section');
  const message = params.get('message');
  const edition = params.get('edition');
  const page = Number(params.get('page'));
  return {
    organization, mailboxId: match[2], folder,
    view: view === 'admin' || view === 'settings' ? view : 'mail',
    ...(view === 'settings' && (section === 'shared' || section === 'absence' || section === 'aliases' || section === 'export') ? { settingsSection: section } : {}),
    message: !view && message && uuid.test(message) ? message : undefined,
    edition: edition === 'current' || edition === 'previous' ? edition : undefined,
    page: Number.isInteger(page) && page > 0 && page <= 1_000_000 ? page - 1 : 0,
    filters: {
      unread: params.get('unread') === '1', hasAttachments: params.get('attachments') === '1',
      after: day(params.get('after')), before: day(params.get('before')),
    },
    query: '', scope: 'all',
  };
}

export function readMailRoute(userId: string, tenant?: number): MailRoute | null {
  const route = parseMailHash(location.hash, tenant);
  const saved = history.state?.festappMail;
  if (!route || saved?.userId !== userId || saved.hash !== location.hash) return route;
  if (route.message && saved.conversation === true) route.conversation = true;
  if (!saved.query || typeof saved.query !== 'string' || typeof saved.folder !== 'string' || !uuid.test(saved.mailboxId)) return route;
  return { ...route, query: saved.query, scope: saved.scope === 'current' ? 'current' : 'all',
    mailboxId: saved.mailboxId, folder: saved.folder,
    page: Number.isSafeInteger(saved.page) && saved.page >= 0 ? saved.page : 0,
    owner: route.message ? route.mailboxId : undefined };
}

export function writeMailRoute(route: MailRoute, userId: string, replace: boolean) {
  const hash = mailHash(route);
  const previous = history.state?.festappMail;
  const url = new URL(location.href);
  url.hash = hash;
  for (const key of ['mailbox', 'message', 'thread', 'view', 'action']) url.searchParams.delete(key);
  const entry = {
    userId, hash, query: route.query, scope: route.query ? route.scope : 'all',
    mailboxId: route.mailboxId, folder: route.folder, page: route.page, conversation: Boolean(route.message && route.conversation),
  };
  if (url.href === location.href && Object.entries(entry).every(([key, value]) => previous?.[key] === value)) return;
  const fromList = route.message && previous?.userId === userId && previous.hash === location.hash &&
    (replace ? previous.fromList : previous.hash === mailHash({ ...route, message: undefined, owner: undefined }));
  const state = { ...history.state, festappMail: { ...entry, fromList: !!fromList } };
  if (replace) history.replaceState(state, '', url);
  else history.pushState(state, '', url);
}

// Register in the root layout before Expo's popstate listener. Otherwise the
// router remounts the workspace, dropping its state during traversal.
let workspace: { matches: () => boolean; restore: () => void } | undefined;

export function installMailHistory() {
  const restore = (event: PopStateEvent) => {
    if (!workspace?.matches()) return;
    event.stopImmediatePropagation();
    workspace.restore();
  };
  window.addEventListener('popstate', restore, true);
  return () => window.removeEventListener('popstate', restore, true);
}

export function listenToMailHistory(restore: () => void, namespace = 'mail') {
  const path = location.pathname;
  const search = location.search;
  workspace = {
    matches: () => location.pathname === path && location.hash.startsWith('#' + namespace + '/')
      && (namespace === 'mail' || location.search === search),
    restore,
  };
  return () => { if (workspace?.restore === restore) workspace = undefined; };
}
