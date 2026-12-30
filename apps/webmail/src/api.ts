import type { Absence } from './absence';
import type { Delivery } from './delivery';
import { MailError } from './notice';
import { replyContent, signatureMarkup, templateSignature, textMarkup } from './markup';
import type { SignatureProfile, SignatureTemplate } from './signature';
import { m } from './paraglide/messages.js';
import { getLocale } from './paraglide/runtime.js';
import { createClient, type SupabaseClient } from '@supabase/supabase-js';

export type Organization = { id: number; name: string; enabled: boolean; receive: boolean; admin: boolean; digestAgeHours?: number | null; digestIntervalHours?: number | null; mobileIos?: boolean; mobileAndroid?: boolean; mailboxQuotaBytes?: number; trashRetentionDays?: number; historyCutoff?: string | null; signatureTemplate?: SignatureTemplate };
export type ReplySenderMode = 'default' | 'delivered';
export type Mailbox = {
  id: string; organization: number; name: string; address: string; aliases: string[]; sendAs: string[];
  aliasLimit?: number; aliasDomains?: string[] | null;
  preferredSender?: string | null; effectiveSender?: string | null; replySenderMode?: ReplySenderMode;
  folders: string[]; labels: string[]; signature: string; notify: boolean; unreadDigest?: boolean | null; extendedPreview?: boolean; manage: boolean;
  absence?: Absence | null; absenceReplyAvailable?: boolean;
  vacation: string; rules: Rule[]; usedBytes?: number; hasImportedHistory?: boolean; transportDisabled?: boolean;
  signatureUseTemplate?: boolean | null; signatureHtml?: string | null; signaturePhoto?: string | null; signatureTemplate?: SignatureTemplate; signatureProfile?: SignatureProfile | null;
  navigationGroup?: 'main' | 'service' | 'archive';
};
export type Rule = { field: 'from' | 'subject'; contains: string; folder?: string; label?: string };
export type Attachment = { id: string; name: string; type: string; size: number; cid?: string };
export const MAX_ATTACHMENT_BYTES = 7 * 1024 * 1024;
export const MAX_ATTACHMENTS = 50;
export type MessageSender = { from: string; fromName?: string | null; sentByViewer?: boolean };
export type Message = MessageSender & {
  id: string; mailboxId: string; threadId?: string; direction?: 'incoming' | 'outgoing'; revision: number; folder: string;
  to: string[]; cc: string[]; bcc: string[]; replyTo?: string[];
  subject: string; text: string; html: string; attachments: Attachment[];
  labels: string[]; read: boolean; readByViewer?: boolean | null; starred: boolean; date?: string; status?: string;
  replyToId?: string; sendAt?: string; author?: string; archivedSource?: boolean;
  replied?: boolean; conversationRead?: boolean; conversationSuspicious?: boolean;
  spamVerdict?: 'suspicious' | 'spam';
  threadParticipants?: MessageSender[];
  threadSize?: number; preview?: string; summaryOnly?: boolean;
};
export type MailboxAddress = { address: string; primary: boolean; receive: boolean; send: boolean };
export type AdminData = {
  aliasLimit?: number;
  domains: { domain: string; receive: boolean; send: boolean }[];
  mailboxes: { id: string; name: string; address: string; aliases: string[];
    addresses?: MailboxAddress[];
    members: { userId: string; email?: string; manage: boolean; sendAs: string[] }[] }[];
};
export type AccountProfile = { name?: string | null; email?: string | null };
export type RecipientUnitRole = 'manager' | 'editor' | 'viewer' | 'member';
export type RecipientSuggestion = {
  name?: string | null; email: string; source: 'participant' | 'history';
  organizationAdmin?: boolean; units?: { title: string; role: RecipientUnitRole }[];
};
export type Context = { mailboxes: Mailbox[]; organizations: Organization[]; profile?: AccountProfile | null };
export type LoginOrganization = { id: number; name: string; brandName?: string; prefixEmail?: boolean; appOrigin?: string; mailOrigin?: string; newsletterOnly?: boolean; palette?: unknown; timeZone?: string; iosStoreUrl?: string; androidStoreUrl?: string; mailboxNoticeSender?: string; mailboxNoticeWrapper?: string; mailboxNoticeGuide?: { login: string; mailbox: string } };
type Config = { url: string; anonKey: string; organizations: LoginOrganization[]; shared?: true };

export async function connect(fromFestapp = false, signal?: AbortSignal) {
  const result = await fetch('/mail-api/config', { cache: 'no-store', signal });
  if (!result.ok) throw new MailError(m.configUnavailable);
  const config = await result.json() as Config;
  if (!config.url || !config.anonKey) throw new MailError(m.configMissing);
  const client = createClient(config.url, config.anonKey, fromFestapp ? {
    auth: { autoRefreshToken: false, persistSession: false, detectSessionInUrl: false },
  } : undefined);
  const tenant = config.shared ? undefined : config.organizations.find(({ mailOrigin }) => mailOrigin === location.origin);
  return { client, organizations: config.organizations, tenant, shared: config.shared, origin: config.url, publicKey: config.anonKey };
}

export type Connection = Awaited<ReturnType<typeof connect>>;
export function namespacedEmail(email: string, organization: LoginOrganization) {
  const normalized = email.trim().toLowerCase();
  const prefix = `${organization.id}+`;
  return organization.prefixEmail === false || normalized.startsWith(prefix) ? normalized : prefix + normalized;
}

export class MissingMailMessage extends MailError {
  constructor() { super(m.operationFailed); }
}

export function isEditableDraft(message: Message | null | undefined) {
  return message?.status === 'draft' && message.folder === 'drafts' && !message.archivedSource;
}

function sendLimitError(message: string, details: string | null) {
  let limit: { retryAfterSeconds?: number; ruleKey?: string } | null = null;
  try {
    limit = JSON.parse(details ?? 'null');
  } catch {
    // Older servers can return limits without structured details.
  }
  const rule = limit?.ruleKey;
  if (rule === 'email.payload.bytes') return new MailError(m.mailSendPayloadLimit);
  const reason = message === 'webmail_hourly_limit' ? m.mailSendMailboxLimit
    : typeof rule === 'string' && rule.startsWith('email.webmail.recipient.') ? m.mailSendRecipientLimit
    : rule === 'email.ordinary.organization.day' ? m.mailSendOrganizationLimit
    : typeof rule === 'string' && rule.startsWith('email.backlog.') ? m.mailSendQueueLimit
    : m.mailSendLimit;
  const seconds = limit?.retryAfterSeconds;
  if (typeof seconds !== 'number' || !Number.isSafeInteger(seconds) || seconds <= 0 || seconds > 2_147_483_647) {
    return new MailError(() => m.mailSendRetryLater({ reason: reason() }));
  }
  const retryAt = new Date(Math.ceil((Date.now() + seconds * 1000) / 60_000) * 60_000);
  return new MailError(() => m.mailSendRetryAt({
    reason: reason(),
    time: new Intl.DateTimeFormat(getLocale(), { dateStyle: 'medium', timeStyle: 'short' }).format(retryAt),
  }));
}

export class MailApi {
  constructor(readonly client: SupabaseClient, private readonly sessionToken?: () => Promise<string>) {}

  async call<T>(action: string, data: object = {}, signal?: AbortSignal) {
    const request = this.client.rpc('webmail', { p_action: action, p_data: data });
    const result = await (signal ? request.abortSignal(signal) : request);
    if (result.error) {
      if (action === 'send' && (result.error.message === 'webmail_hourly_limit'
        || (result.error.code === 'PT429' && result.error.message === 'abuse_limit_exceeded'))) {
        throw sendLimitError(result.error.message, result.error.details);
      }
      if (result.error.message === 'webmail_trash_changed') throw new MailError(m.trashSelectionChanged);
      if (action === 'get' && result.error.code === 'P0002') throw new MissingMailMessage();
      if (result.error.message === 'webmail_revision_conflict') throw new MailError(action === 'send' ? m.draftChanged : m.permissionsChanged);
      if (result.error.message === 'webmail_invalid_address') throw new MailError(m.invalidMailboxAddress);
      if (result.error.message === 'webmail_address_taken') throw new MailError(m.mailboxAddressTaken);
      if (result.error.message === 'webmail_address_domain_unavailable') throw new MailError(m.aliasDomainUnavailable);
      if (result.error.message === 'webmail_alias_limit') throw new MailError(m.mailboxAliasLimitReached);
      if (result.error.message === 'webmail_alias_missing') throw new MailError(m.aliasMissing);
      if (result.error.message === 'webmail_invalid_sender_settings') throw new MailError(m.senderUnavailable);
      if (result.error.message === 'webmail_send_denied') throw new MailError(m.senderUnavailable);
      if (result.error.code === '42501' || result.error.message === 'webmail_access_denied') throw new MailError(m.permissionDenied);
      if (result.error.code === '23505') throw new MailError(m.alreadyExists);
      if (result.error.code === '22023') throw new MailError(m.invalidInput);
      throw new MailError(m.operationFailed);
    }
    return result.data as T;
  }

  async accessToken() {
    if (this.sessionToken) return await this.sessionToken();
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

  async delivery(mailboxId: string, messageId: string, signal: AbortSignal): Promise<Delivery> {
    const result = await fetch(`/mail-api/files/${mailboxId}/${messageId}/delivery`, {
      headers: { authorization: `Bearer ${await this.accessToken()}` }, signal,
    });
    if (!result.ok) throw new MailError(m.unavailable);
    return await result.json() as Delivery;
  }

  async attachment(mailboxId: string, messageId: string, attachmentId: string, inline = false, preview?: { signal: AbortSignal; limit: number }) {
    const result = await fetch(`/mail-api/files/${mailboxId}/${messageId}/${attachmentId}${inline ? '?inline=1' : ''}`, {
      headers: { authorization: `Bearer ${await this.accessToken()}` }, signal: preview?.signal,
    });
    if (!result.ok) throw new MailError(m.downloadFailed);
    if (!preview) return await result.blob();
    if (Number(result.headers.get('content-length')) > preview.limit) {
      await result.body?.cancel().catch(() => undefined);
      throw new MailError(m.previewTooLarge);
    }
    const reader = result.body?.getReader();
    if (!reader) throw new MailError(m.previewUnavailable);
    const parts: ArrayBuffer[] = [];
    let bytes = 0;
    try {
      for (;;) {
        const { done, value } = await reader.read();
        if (done) break;
        bytes += value.byteLength;
        if (bytes > preview.limit) throw new MailError(m.previewTooLarge);
        parts.push(new Uint8Array(value).buffer);
      }
    } finally { await reader.cancel().catch(() => undefined); }
    return new Blob(parts);
  }

  async copyAttachments(source: Message) {
    if (source.attachments.length > MAX_ATTACHMENTS ||
        source.attachments.reduce((total, file) => total + file.size, 0) > MAX_ATTACHMENT_BYTES) {
      throw new MailError(m.attachmentLimit);
    }
    const copies = new Map<string, Attachment>();
    for (const original of source.attachments) {
      const inline = Boolean(original.cid && /^image\/(png|jpeg|gif|webp)$/i.test(original.type));
      const bytes = await this.attachment(source.mailboxId, source.id, original.id, inline);
      const copy = await this.upload(source.mailboxId, new File([bytes], original.name, { type: bytes.type }), inline);
      copies.set(original.id, copy);
    }
    return copies;
  }
}

export function addresses(value: string) {
  return [...new Set(value.split(/[\s,;]+/).map((part) => part.trim()).filter(Boolean))];
}

export function mailboxSignature(mailbox: Mailbox) {
  const text = mailbox.signature || '';
  const useTemplate = mailbox.signatureUseTemplate ?? (mailbox.signatureHtml == null && !text);
  if (useTemplate && mailbox.signatureTemplate && mailbox.signatureTemplate !== 'off' && mailbox.signatureProfile) {
    return templateSignature(mailbox.signatureTemplate, mailbox.signatureProfile, mailbox.address, mailbox.signaturePhoto);
  }
  return { text, html: mailbox.signatureHtml ? signatureMarkup(mailbox.signatureHtml) : text ? textMarkup(text) : '' };
}

export function defaultSender(mailbox: Mailbox): string {
  if (mailbox.effectiveSender && mailbox.sendAs.includes(mailbox.effectiveSender)) return mailbox.effectiveSender;
  // Older backends supply only the ordered sendAs list.
  return mailbox.sendAs.includes(mailbox.address) ? mailbox.address : mailbox.sendAs[0] ?? '';
}

export function usesDeliverySender(mailbox: Mailbox, message: Message): boolean {
  return mailbox.replySenderMode === 'delivered' && mailbox.id === message.mailboxId
    && (message.status === 'received' || message.status === 'imported');
}

export function replySender(mailbox: Mailbox, message: Message, delivery?: Delivery): string {
  const recipient = delivery?.recipient?.trim().toLowerCase();
  if (usesDeliverySender(mailbox, message) && recipient && mailbox.sendAs.includes(recipient)) return recipient;
  return defaultSender(mailbox);
}

export async function replyDelivery(api: Pick<MailApi, 'delivery'>, mailboxId: string, messageId: string, waitMs = 300) {
  const controller = new AbortController();
  let cancelTimeout = () => {};
  try {
    return await Promise.race([
      api.delivery(mailboxId, messageId, controller.signal).catch(() => undefined),
      new Promise<undefined>((resolve) => {
        const timer = setTimeout(resolve, waitMs);
        cancelTimeout = () => clearTimeout(timer);
      }),
    ]);
  } finally {
    cancelTimeout();
    controller.abort();
  }
}

export function blankDraft(mailbox: Mailbox, signature = mailboxSignature(mailbox)): Message {
  return { id: crypto.randomUUID(), mailboxId: mailbox.id, revision: 0, folder: 'drafts',
    from: defaultSender(mailbox), to: [], cc: [], bcc: [], subject: '', text: signature.text,
    html: signature.html ? '<p></p>' + signature.html : '', attachments: [], labels: [], read: true, starred: false };
}

export function importedDraft(mailbox: Mailbox, source: Message): Message {
  return { ...blankDraft(mailbox), to: source.to, cc: source.cc, bcc: source.bcc,
    subject: source.subject, text: source.text, html: source.html };
}

export function visibleBcc(message: Message) {
  return message.folder === 'sent' && message.status !== 'received' ? message.bcc : [];
}

export function replyRecipients(mailbox: Mailbox, message: Message) {
  const own = new Set([mailbox.address, ...mailbox.aliases, ...mailbox.sendAs].map((address) => address.toLowerCase()));
  const seen = new Set(own);
  const visibleRecipients = (addresses: string[]) => addresses.filter((address) => {
    const key = address.toLowerCase();
    if (!key || seen.has(key)) return false;
    seen.add(key);
    return true;
  });
  const recipients = own.has(message.from.toLowerCase()) ? message.to : message.replyTo?.length ? message.replyTo : [message.from];
  const to = visibleRecipients(recipients);
  const cc = visibleRecipients([...message.to, ...message.cc]);
  return { to, cc };
}

function forwardContent(signature: { html: string; text: string }, original: Message) {
  const name = original.fromName?.trim();
  const sender = name && name !== original.from ? `${name} <${original.from}>` : original.from;
  const date = original.date ? new Date(original.date) : null;
  const sent = date && Number.isFinite(date.getTime()) ? new Intl.DateTimeFormat(getLocale(), {
    year: 'numeric', month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit', timeZoneName: 'short',
  }).format(date) : '';
  const headers = [m.forwardAttribution(), `${m.from()}: ${sender}`,
    ...(sent ? [`${m.forwardDate()}: ${sent}`] : []), `${m.subject()}: ${original.subject}`,
    ...(original.to.length ? [`${m.to()}: ${original.to.join(', ')}`] : []),
    ...(original.cc.length ? [`${m.cc()}: ${original.cc.join(', ')}`] : []),
  ].join('\n');
  return {
    html: `<p></p>${signature.html}<blockquote>${textMarkup(headers)}${original.html || textMarkup(original.text)}</blockquote>`,
    text: [signature.text, headers, original.text].filter(Boolean).join('\n\n'),
  };
}

export function replyDraft(mailbox: Mailbox, message: Message, mode: 'reply' | 'all' | 'forward', delivery?: Delivery): Message {
  const signature = mailboxSignature(mailbox);
  const draft = blankDraft(mailbox, signature);
  const targets = replyRecipients(mailbox, message);
  const to = mode === 'forward' ? [] : targets.to;
  const cc = mode === 'all' ? targets.cc : [];
  const prefix = mode === 'forward' ? 'Fwd' : 'Re';
  return { ...draft, from: mode === 'forward' ? draft.from : replySender(mailbox, message, delivery), to, cc, subject: new RegExp(`^${prefix}:`, 'i').test(message.subject) ? message.subject : `${prefix}: ${message.subject}`,
    replyToId: mode === 'forward' ? undefined : message.id, threadId: mode === 'forward' ? undefined : message.threadId,
    ...(mode === 'forward'
      ? forwardContent(signature, message)
      : replyContent(signature, m.replyAttribution({ sender: message.from }), message)),
  };
}
