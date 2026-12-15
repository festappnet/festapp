import { mailStorage } from './mobileFestapp';
import type { Mailbox } from './api';

// PostgreSQL text cannot contain a NUL, so a custom folder cannot shadow this view.
export const ALL_MAIL_FOLDER = '\0all-mail';
export const OLDER_MAIL_FOLDER = '\0older-mail';

export type MailEdition = 'current' | 'previous';
export type MailLocation = { mailboxId: string; folder: string; edition?: MailEdition };

export function mailboxGroup({ navigationGroup, transportDisabled }: Pick<Mailbox, 'navigationGroup' | 'transportDisabled'>) {
  return navigationGroup ?? (transportDisabled ? 'archive' : 'main');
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
  mailboxes: Pick<Mailbox, 'id' | 'folders' | 'navigationGroup' | 'transportDisabled'>[],
  standardFolders: readonly string[],
  current: MailLocation,
  saved: MailLocation | null,
  hasHistoryCutoff = false,
): MailLocation {
  for (const position of [current, saved]) {
    const mailbox = position && mailboxes.find(({ id }) => id === position.mailboxId);
    if (!position || !mailbox) continue;
    if (position.folder === ALL_MAIL_FOLDER || position.folder === OLDER_MAIL_FOLDER) return {
      mailboxId: mailbox.id, folder: 'inbox',
      ...(position.folder === OLDER_MAIL_FOLDER && hasHistoryCutoff ? { edition: 'previous' } : {}),
    };
    if (standardFolders.includes(position.folder) || mailbox.folders?.includes(position.folder)) return position;
    return { mailboxId: mailbox.id, folder: 'inbox' };
  }

  const firstMailbox = mailboxes.find((mailbox) => mailboxGroup(mailbox) === 'main') ?? mailboxes[0];
  return { mailboxId: firstMailbox?.id ?? '', folder: 'inbox' };
}
