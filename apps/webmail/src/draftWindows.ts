import type { Message } from './api';
import { mailStorage } from './mobileFestapp';

export type DraftMode = 'docked' | 'minimized' | 'expanded';
export type OpenDraftMode = Exclude<DraftMode, 'minimized'>;
export type DraftWindow = { initial: Message; mode: DraftMode; restoreMode: OpenDraftMode; blank?: boolean };
export const MAX_DRAFT_WINDOWS = 4;

export function draftKey(message: Message) {
  return `${message.mailboxId}/${message.id}`;
}

export function changeDraftMode(windows: DraftWindow[], key: string, mode: DraftMode) {
  const selected = windows.find(({ initial }) => draftKey(initial) === key);
  if (!selected) return windows;
  return windows.map((window): DraftWindow => {
    if (window === selected) return { ...window, mode, restoreMode: mode === 'minimized' ? window.restoreMode : mode };
    if (mode === 'minimized' || window.initial.mailboxId !== selected.initial.mailboxId || window.mode === 'minimized') return window;
    return { ...window, mode: 'minimized' };
  });
}

export function openDraftWindow(windows: DraftWindow[], initial: Message) {
  const key = draftKey(initial);
  const existing = windows.find((window) => draftKey(window.initial) === key);
  if (existing) return changeDraftMode(windows, key, existing.restoreMode);
  if (windows.length >= MAX_DRAFT_WINDOWS) return windows;
  return changeDraftMode([...windows, { initial, mode: 'docked', restoreMode: 'docked', blank: initial.revision === 0 }], key, 'docked');
}

export type SavedDraftWindow = Pick<DraftWindow, 'mode' | 'restoreMode' | 'blank'> & Pick<Message, 'id' | 'mailboxId'>;
type DraftWorkspace = { windows: SavedDraftWindow[]; owner: string };
const uuid = (value: unknown): value is string => typeof value === 'string' &&
  /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/iu.test(value);
const workspaceKey = (userId: string) => `festapp-mail/draft-windows/${userId}`;
const openedMode = (mode: unknown): mode is OpenDraftMode => mode === 'docked' || mode === 'expanded';

export function readDraftWorkspace(userId: string): DraftWorkspace {
  try {
    const saved = JSON.parse(mailStorage().getItem(workspaceKey(userId)) ?? 'null');
    if (!Array.isArray(saved?.windows)) return { windows: [], owner: '' };
    const seen = new Set<string>();
    const windows: SavedDraftWindow[] = [];
    for (const window of saved.windows.slice(0, MAX_DRAFT_WINDOWS)) {
      if (!uuid(window?.id) || !uuid(window.mailboxId) ||
        !(openedMode(window.mode) || window.mode === 'minimized') || !openedMode(window.restoreMode)) continue;
      const key = `${window.mailboxId}/${window.id}`;
      if (seen.has(key)) continue;
      seen.add(key);
      windows.push({ id: window.id, mailboxId: window.mailboxId, mode: window.mode, restoreMode: window.restoreMode,
        blank: window.blank === true });
    }
    return { windows, owner: uuid(saved.owner) ? saved.owner : '' };
  } catch { return { windows: [], owner: '' }; }
}

export function saveDraftWorkspace(userId: string, windows: DraftWindow[], owner: string) {
  try {
    if (!windows.length) { mailStorage().removeItem(workspaceKey(userId)); return; }
    const items: SavedDraftWindow[] = windows.map(({ initial, mode, restoreMode, blank }) =>
      ({ id: initial.id, mailboxId: initial.mailboxId, mode, restoreMode, blank }));
    mailStorage().setItem(workspaceKey(userId), JSON.stringify({ windows: items, owner }));
  } catch { /* Draft content still uses the normal recovery and server autosave. */ }
}

export function clearDraftWorkspace(userId: string) {
  try { mailStorage().removeItem(workspaceKey(userId)); }
  catch { /* Storage is optional. */ }
}

export function mergeDraftWorkspace(current: DraftWindow[], restored: DraftWindow[]) {
  const keys = new Set(current.map(({ initial }) => draftKey(initial)));
  const active = new Set(current.filter(({ mode }) => mode !== 'minimized').map(({ initial }) => initial.mailboxId));
  const pending = restored.filter(({ initial }) => !keys.has(draftKey(initial))).map((window): DraftWindow => {
    if (window.mode === 'minimized') return window;
    if (active.has(window.initial.mailboxId)) return { ...window, mode: 'minimized' };
    active.add(window.initial.mailboxId);
    return window;
  });
  return [...current, ...pending].slice(0, MAX_DRAFT_WINDOWS);
}
