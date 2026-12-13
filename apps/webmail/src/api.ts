import { MailError } from './notice';
import { m } from './paraglide/messages.js';
import { createClient, type SupabaseClient } from '@supabase/supabase-js';

export type Organization = { id: number; name: string; enabled: boolean; receive: boolean; admin: boolean; mobileIos?: boolean; mobileAndroid?: boolean; mailboxQuotaBytes?: number; trashRetentionDays?: number };
export type Mailbox = {
  id: string; organization: number; name: string; address: string; aliases: string[]; sendAs: string[];
  folders: string[]; labels: string[]; signature: string; notify: boolean; manage: boolean;
  vacation: string; rules: Rule[]; usedBytes?: number;
};
export type Rule = { field: 'from' | 'subject'; contains: string; folder?: string; label?: string };
export type Attachment = { id: string; name: string; type: string; size: number; cid?: string };
export type Message = {
  id: string; mailboxId: string; threadId?: string; revision: number; folder: string;
  from: string; to: string[]; cc: string[]; bcc: string[]; replyTo?: string[];
  subject: string; text: string; html: string; attachments: Attachment[];
  labels: string[]; read: boolean; starred: boolean; date?: string; status?: string;
  replyToId?: string; sendAt?: string; author?: string; archivedSource?: boolean;
};
export type AdminData = {
  domains: { domain: string; receive: boolean; send: boolean }[];
  mailboxes: { id: string; name: string; address: string; aliases: string[];
    members: { userId: string; email?: string; manage: boolean; sendAs: string[] }[] }[];
};
export type Context = { mailboxes: Mailbox[]; organizations: Organization[] };
type LoginOrganization = { id: number; name: string; prefixEmail?: boolean };
type Config = { url: string; anonKey: string; organizations: LoginOrganization[] };

export async function connect() {
  const result = await fetch('/mail-api/config', { cache: 'no-store' });
  if (!result.ok) throw new MailError(m.configUnavailable);
  const config = await result.json() as Config;
  if (!config.url || !config.anonKey) throw new MailError(m.configMissing);
  return { client: createClient(config.url, config.anonKey), organizations: config.organizations, origin: config.url };
}

export type Connection = Awaited<ReturnType<typeof connect>>;
export function namespacedEmail(email: string, organization: LoginOrganization) {
  const normalized = email.trim().toLowerCase();
  const prefix = `${organization.id}+`;
  return organization.prefixEmail === false || normalized.startsWith(prefix) ? normalized : prefix + normalized;
}

export class MailApi {
  constructor(readonly client: SupabaseClient) {}

  async call<T>(action: string, data: object = {}) {
    const result = await this.client.rpc('webmail', { p_action: action, p_data: data });
    if (result.error) {
      if (result.error.message === 'webmail_revision_conflict') throw new MailError(m.permissionsChanged);
      if (result.error.code === '42501') throw new MailError(m.permissionDenied);
      if (result.error.code === '23505') throw new MailError(m.alreadyExists);
      if (result.error.code === '22023') throw new MailError(m.invalidInput);
      throw new MailError(m.operationFailed);
    }
    return result.data as T;
  }

  async accessToken() {
    const { data: { session } } = await this.client.auth.getSession();
    if (!session) throw new MailError(m.sessionExpired);
    return session.access_token;
  }

  async upload(mailboxId: string, file: File, inline: boolean) {
    const url = new URLSearchParams({ name: file.name, inline: inline ? '1' : '0' });
    const result = await fetch(`/mail-api/files/${mailboxId}?${url}`, {
      method: 'POST', headers: { authorization: `Bearer ${await this.accessToken()}` }, body: file,
    });
    if (!result.ok) {
      const errors: Record<number, () => string> = {
        400: m.uploadIncomplete, 401: m.sessionExpired, 403: m.accessDenied,
        413: m.uploadLimit, 415: m.uploadImage, 503: m.unavailable,
      };
      throw new MailError(errors[result.status] ?? m.uploadFailed);
    }
    return await result.json() as Attachment;
  }

  async attachment(mailboxId: string, messageId: string, attachmentId: string, inline = false) {
    const result = await fetch(`/mail-api/files/${mailboxId}/${messageId}/${attachmentId}${inline ? '?inline=1' : ''}`, {
      headers: { authorization: `Bearer ${await this.accessToken()}` },
    });
    if (!result.ok) throw new MailError(m.downloadFailed);
    return await result.blob();
  }
}

export function addresses(value: string) {
  return [...new Set(value.split(/[\s,;]+/).map((part) => part.trim()).filter(Boolean))];
}

export function blankDraft(mailbox: Mailbox): Message {
  return { id: crypto.randomUUID(), mailboxId: mailbox.id, revision: 0, folder: 'drafts',
    from: mailbox.sendAs[0] ?? '', to: [], cc: [], bcc: [], subject: '', text: mailbox.signature || '',
    html: '', attachments: [], labels: [], read: true, starred: false };
}

export function importedDraft(mailbox: Mailbox, source: Message): Message {
  return { ...blankDraft(mailbox), to: source.to, cc: source.cc, bcc: source.bcc,
    subject: source.subject, text: source.text, html: source.html };
}

export function replyDraft(mailbox: Mailbox, message: Message, mode: 'reply' | 'all' | 'forward'): Message {
  const draft = blankDraft(mailbox);
  const own = new Set([mailbox.address, ...mailbox.aliases, ...mailbox.sendAs].map((address) => address.toLowerCase()));
  const recipients = message.replyTo?.length ? message.replyTo : [message.from];
  const to = mode === 'forward' ? [] : [...new Set(recipients)].filter((address) => !own.has(address.toLowerCase()));
  const cc = mode === 'all' ? [...new Set([...message.to, ...message.cc])].filter((address) =>
    !own.has(address.toLowerCase()) && !to.some((target) => target.toLowerCase() === address.toLowerCase())) : [];
  const prefix = mode === 'forward' ? 'Fwd' : 'Re';
  return { ...draft, to, cc, subject: new RegExp(`^${prefix}:`, 'i').test(message.subject) ? message.subject : `${prefix}: ${message.subject}`,
    replyToId: mode === 'forward' ? undefined : message.id, threadId: mode === 'forward' ? undefined : message.threadId,
    text: `${mailbox.signature || ''}\n\n${m.replyAttribution({ sender: message.from })}\n${message.text || ''}`,
  };
}
