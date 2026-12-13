import { mailStorage } from './mobileFestapp';
import type { Mailbox } from './api';

export type MailLocation = { mailboxId: string; folder: string };

function locationKey(userId: string, organization: number) {
  return `festapp-webmail-location:${userId}:${organization}`;
}

export function readMailLocation(userId: string, organization: number): MailLocation | null {
  try {
    const value = JSON.parse(mailStorage().getItem(locationKey(userId, organization)) ?? 'null');
    if (typeof value?.mailboxId === 'string' && typeof value.folder === 'string') return value;
  } catch { /* The browser may block storage or contain an invalid saved value. */ }
  return null;
}

export function saveMailLocation(userId: string, organization: number, position: MailLocation) {
  try { mailStorage().setItem(locationKey(userId, organization), JSON.stringify(position)); }
  catch { /* Navigation still works when storage is unavailable. */ }
}

export function resolveMailLocation(
  mailboxes: Pick<Mailbox, 'id' | 'folders'>[],
  standardFolders: readonly string[],
  current: MailLocation,
  saved: MailLocation | null,
): MailLocation {
  for (const position of [current, saved]) {
    const mailbox = position && mailboxes.find(({ id }) => id === position.mailboxId);
    if (!position || !mailbox) continue;
    if (standardFolders.includes(position.folder) || mailbox.folders?.includes(position.folder)) return position;
    return { mailboxId: mailbox.id, folder: 'inbox' };
  }

  return { mailboxId: mailboxes[0]?.id ?? '', folder: 'inbox' };
}
