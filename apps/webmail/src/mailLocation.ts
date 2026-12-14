import { mailStorage } from './mobileFestapp';
import type { Mailbox } from './api';

// PostgreSQL text cannot contain a NUL, so a custom folder cannot shadow this view.
export const ALL_MAIL_FOLDER = '\0all-mail';
export const OLDER_MAIL_FOLDER = '\0older-mail';

export type MailLocation = { mailboxId: string; folder: string; explicitFolder?: boolean };

export function mailboxOpeningFolder(mailbox?: Pick<Mailbox, 'hasImportedHistory'>, hasHistoryCutoff = false): string {
  return !hasHistoryCutoff && mailbox?.hasImportedHistory ? ALL_MAIL_FOLDER : 'inbox';
}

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

export function readLastMailOrganization(userId: string): number | null {
  try {
    const value = Number(mailStorage().getItem(`festapp-webmail-organization:${userId}`));
    return Number.isSafeInteger(value) && value > 0 ? value : null;
  } catch { return null; }
}

export function saveMailLocation(userId: string, organization: number, position: MailLocation) {
  try {
    const storage = mailStorage();
    storage.setItem(locationKey(userId, organization), JSON.stringify(position));
    storage.setItem(`festapp-webmail-organization:${userId}`, String(organization));
  }
  catch { /* Navigation still works when storage is unavailable. */ }
}

export function resolveMailLocation(
  mailboxes: Pick<Mailbox, 'id' | 'folders' | 'hasImportedHistory'>[],
  standardFolders: readonly string[],
  current: MailLocation,
  saved: MailLocation | null,
  hasHistoryCutoff = false,
): MailLocation {
  for (const position of [current, saved]) {
    const mailbox = position && mailboxes.find(({ id }) => id === position.mailboxId);
    if (!position || !mailbox) continue;
    const defaultFolder = mailboxOpeningFolder(mailbox, hasHistoryCutoff);
    // Previous releases saved the default Inbox as if the user had selected it.
    if (position === saved && position.folder === 'inbox' && !position.explicitFolder && defaultFolder !== 'inbox') {
      return { mailboxId: mailbox.id, folder: defaultFolder };
    }
    if (standardFolders.includes(position.folder) || mailbox.folders?.includes(position.folder)) return position;
    return { mailboxId: mailbox.id, folder: defaultFolder };
  }

  return { mailboxId: mailboxes[0]?.id ?? '', folder: mailboxOpeningFolder(mailboxes[0], hasHistoryCutoff) };
}
