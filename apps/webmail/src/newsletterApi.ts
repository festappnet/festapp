import type { JSONContent } from '@tiptap/react';
import { m } from './paraglide/messages.js';
import { getLocale } from './paraglide/runtime.js';
import { imageContentType } from './raster';
import type { MailApi } from './api';

export type NewsletterUnit = { id: number; title: string };
export type NewsletterPhoto = { url: string; alt: string };
export type NewsletterSection = { heading: string; body: string };
export type EditionStyle = 'digest' | 'feature' | 'bulletin';
export type Edition = { style: EditionStyle; heading: string; sections: NewsletterSection[] };
export type Composition = {
  kind: 'invitation' | 'information';
  preset?: string;
  occasionId?: number;
  heading: string;
  summary: string;
  when?: string;
  where?: string;
  note?: string;
  palette?: { primary: string; secondary: string };
};
export type Draft = {
  subject: string;
  body: string;
  document?: JSONContent;
  layout?: 'classic' | 'featured' | 'gallery';
  images?: NewsletterPhoto[];
  action?: { label: string; url: string };
  edition?: Edition | null;
  composition?: Composition;
};
export type Campaign = {
  id: string;
  title: string;
  revision: number;
  state: string;
  formIds: number[];
  includeExternal: boolean;
  senderId: string | null;
  canStop: boolean;
  counts: Record<string, number>;
  queuedAt?: string | null;
  deliveredCount?: number;
  testState?: string;
};
const finishedRecipientStates = new Set([
  'accepted', 'delivery', 'open', 'click', 'bounce', 'complaint', 'reject', 'rendering_failure',
  'post_action_failed', 'dead', 'suppressed', 'cancelled', 'expired', 'skipped',
]);
const activeRecipientStates = new Set(['waiting', 'pending', 'blocked', 'preparing', 'sending', 'retry_wait', 'delay']);

export function newsletterCampaignDisplayState({ state, counts }: Pick<Campaign, 'state' | 'counts'>) {
  // A queued campaign stays in that lifecycle state after its recipients finish.
  if (state !== 'queued') return state;
  const reported = Object.keys(counts).filter((recipientState) => counts[recipientState] > 0);
  if (!reported.length) return state;

  const unfinished = reported.filter((recipientState) => !finishedRecipientStates.has(recipientState));
  if (!unfinished.length) return 'completed';
  if (!unfinished.every((recipientState) => activeRecipientStates.has(recipientState))) return 'unknown';
  if (unfinished.length < reported.length || unfinished.some((recipientState) =>
    recipientState === 'preparing' || recipientState === 'sending' || recipientState === 'delay')) return 'sending';
  return state;
}

export type Catalog = {
  available: boolean;
  campaigns: Campaign[];
  forms: { id: number; title: string; occasionTitle: string }[];
  senders: { id: string; address: string }[];
  preferredSenderId: string | null;
  defaultFrom: string;
  externalCount: number;
  compositionKinds: Composition['kind'][];
  compositionTargets: { kind: Composition['kind']; occasionId: number; title: string; url: string | null }[];
};
export type MessagePreview = { html: string; text: string; subject: string; from: string; replyTo: string; imageSources: string[] };
export type TestAvailability = {
  status: 'ready' | 'unverified' | 'daily_limit' | 'capacity';
  limit: number;
  remaining: number;
  retryAt: string | null;
};
export type RecipientReview = {
  preview: MessagePreview;
  recipientList: string[];
  recipientNames: (string | null)[];
  count: number;
  maxRecipients: number;
  previewKey: string;
  testAvailable: boolean;
  testAvailability?: TestAvailability;
};

export class NewsletterError extends Error {
  constructor(readonly code: string, readonly testAvailability?: TestAvailability) { super(code); }
}

export function newsletterUrl(organization: number, unit?: number, form?: number) {
  const params = new URLSearchParams({ view: 'newsletters', organization: String(organization) });
  const current = new URLSearchParams(location.search);
  for (const key of ['festapp', 'theme']) {
    const value = current.get(key);
    if (value) params.set(key, value);
  }
  if (unit) params.set('unit', String(unit));
  if (form) params.set('form', String(form));
  return '/?' + params;
}

export function positiveId(value: string | null) {
  const id = Number(value);
  return Number.isSafeInteger(id) && id > 0 ? id : undefined;
}

export async function newsletterUnits(api: MailApi, organization: number, signal: AbortSignal) {
  const result = await api.client.rpc('get_operator_access_v1', { p_organization: organization }).abortSignal(signal);
  if (result.error) {
    if (result.error.code === '42501') return [];
    throw result.error;
  }
  const units: NewsletterUnit[] = result.data.units;
  const allowed = await Promise.all(units.map(async (unit) => {
    const { data, error } = await api.client.rpc('can_open_unit_newsletters', { p_unit: unit.id }).abortSignal(signal);
    if (error) throw error;
    return data === true;
  }));
  return units.filter((_, index) => allowed[index]);
}

export async function newsletterCommand<T>(api: MailApi, unitId: number, action: string,
  input: object = {}, signal?: AbortSignal): Promise<T> {
  const { data, error } = await api.client.functions.invoke<T>('newsletter', {
    headers: { Authorization: 'Bearer ' + await api.accessToken() },
    body: { ...input, unitId, action, workspace: 'mail' },
    signal,
  });
  if (error) {
    const response: unknown = error.context;
    const body = response instanceof Response ? await response.json().catch(() => null) : null;
    throw new NewsletterError(typeof body?.code === 'string' ? body.code : 'newsletter_command_failed', body?.testAvailability);
  }
  if (data === null) throw new NewsletterError('newsletter_command_failed');
  return data;
}

export function newsletterExclusionMask(total: number, excluded: ReadonlySet<number>) {
  if (!excluded.size) return undefined;
  const mask = new Uint8Array(Math.ceil(total / 8));
  for (const index of excluded) mask[index >> 3] |= 1 << (index % 8);
  return Array.from(mask, (byte) => byte.toString(16).padStart(2, '0')).join('');
}

export function newsletterTestAvailabilityText(availability?: TestAvailability) {
  switch (availability?.status) {
    case 'ready': return m.newsletterTestsRemaining({ remaining: availability.remaining, limit: availability.limit });
    case 'unverified': return m.newsletterTestUnverified();
    case 'daily_limit': {
      const retryAt = availability.retryAt ? new Date(availability.retryAt) : null;
      return retryAt && Number.isFinite(retryAt.getTime())
        ? m.newsletterTestRetryAt({ time: new Intl.DateTimeFormat(getLocale(), { dateStyle: 'medium', timeStyle: 'short' })
          .format(new Date(Math.ceil(retryAt.getTime() / 60_000) * 60_000)) })
        : m.newsletterTestLimit();
    }
    case 'capacity': return m.newsletterTestCapacity();
    default: return '';
  }
}

export function newsletterError(error: unknown) {
  if (error instanceof NewsletterError && error.testAvailability) return newsletterTestAvailabilityText(error.testAvailability);
  const code = error instanceof NewsletterError ? error.code : '';
  if (code === 'newsletter_stale_draft' || code === 'newsletter_stale_preview' || code === 'newsletter_contacts_changed') return m.newsletterStale();
  if (code === 'newsletter_forbidden' || code === 'newsletter_unavailable' || code === 'newsletter_moved') return m.permissionDenied();
  if (code === 'newsletter_test_in_progress') return m.newsletterTestInProgress();
  if (code === 'newsletter_test_address_unverified') return m.newsletterTestUnverified();
  if (code === 'newsletter_test_limit') return m.newsletterTestLimit();
  if (code === 'newsletter_send_budget') return m.newsletterTestCapacity();
  if (code === 'newsletter_invalid_image') return m.newsletterPhotoRejected();
  if (code.startsWith('newsletter_invalid') || code.startsWith('newsletter_composition')) return m.invalidInput();
  return m.operationFailed();
}


export async function uploadNewsletterPhoto(api: MailApi, unit: number, file: File) {
  if (!file.size || file.size > 20_000_000) throw new NewsletterError('newsletter_invalid_image');
  const mime = imageContentType(new Uint8Array(await file.slice(0, 12).arrayBuffer()));
  if (!mime) throw new NewsletterError('newsletter_invalid_image');
  // The image service binds each organizer to exactly one storage project.
  // Resolve its authorized project before uploading, including imported organizers.
  const projects = ['default', 'a', 'slunovrat'] as const;
  const access = await Promise.all(projects.map((project) => api.client.rpc('get_image_project_access_v1', {
    p_project: project, p_occasion: null, p_unit: unit,
  }).abortSignal(AbortSignal.timeout(8_000))));
  const permitted = projects.filter((_, index) => !access[index].error && access[index].data === true);
  if (permitted.length !== 1) throw new NewsletterError('newsletter_invalid_image');
  const body = new FormData();
  body.set('file', new Blob([file], { type: mime }), 'banner.' + mime.slice(6).replace('jpeg', 'jpg'));
  body.set('projectId', permitted[0]);
  body.set('unitId', String(unit));
  body.set('profile', 'banner');
  const result = await fetch('https://image-api.festapp.net/upload', {
    method: 'POST', headers: { Authorization: 'Bearer ' + await api.accessToken() }, body,
    signal: AbortSignal.timeout(45_000),
  });
  const reply = result.ok ? await result.json() : null;
  if (typeof reply?.url !== 'string' || !/^https:\/\/(?:a\.)?img\.festapp\.net\/images\/[a-zA-Z0-9._/-]+$/.test(reply.url)) {
    throw new NewsletterError('newsletter_invalid_image');
  }
  return reply.url as string;
}
