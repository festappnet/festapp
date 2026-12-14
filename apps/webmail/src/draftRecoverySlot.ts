import { mailStorage } from './mobileFestapp';

type RecoveryStorage = Pick<ReturnType<typeof mailStorage>, 'getItem' | 'setItem' | 'removeItem'>;

export function openDraftRecoverySlot(key: string, storage: RecoveryStorage = mailStorage()) {
  let owned: string | null = null;
  try { owned = storage.getItem(key); } catch { /* An unavailable store must not prevent composing. */ }

  function replace(next: string | null) {
    // Another tab may have left a newer backup while this editor was saving.
    if (storage.getItem(key) !== owned) return false;
    if (next === null) storage.removeItem(key);
    else storage.setItem(key, next);
    owned = next;
    return true;
  }

  return { initial: owned, write: (value: string) => replace(value), clear: () => replace(null) };
}
