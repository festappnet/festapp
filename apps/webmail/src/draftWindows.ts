import type { Message } from './api';

export type DraftMode = 'docked' | 'minimized' | 'expanded';
export type OpenDraftMode = Exclude<DraftMode, 'minimized'>;
export type DraftWindow = { initial: Message; mode: DraftMode; restoreMode: OpenDraftMode };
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
  return changeDraftMode([...windows, { initial, mode: 'docked', restoreMode: 'docked' }], key, 'docked');
}
