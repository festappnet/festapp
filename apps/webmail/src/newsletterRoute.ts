import { positiveId } from './newsletterApi';

export type NewsletterRoute =
  | { unit: number; view: 'history' | 'contacts' }
  | { unit: number; view: 'campaign' | 'review' | 'confirm'; campaignId: string; newDraft?: boolean; form?: number };

export type NewsletterEntry = {
  organization: number;
  userId: string;
  hash: string;
  position: number;
  parent?: string;
  editorPosition?: number;
};

const campaignIdPattern = /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i;

export function newsletterHash(route: NewsletterRoute) {
  const root = '#newsletters/' + route.unit + '/' + route.view;
  if (!('campaignId' in route)) return root;
  const params = new URLSearchParams();
  if (route.newDraft) params.set('new', '1');
  if (route.newDraft && route.form) params.set('form', String(route.form));
  return root + '/' + route.campaignId + (params.size ? '?' + params : '');
}

export function parseNewsletterHash(hash: string): NewsletterRoute | null {
  const match = /^#newsletters\/(\d+)\/(history|contacts|campaign|review|confirm)(?:\/([^/?#]+))?(?:\?([^#]*))?$/.exec(hash);
  if (!match) return null;
  const [, id, view, campaignId, search] = match;
  const unit = positiveId(id);
  if (!unit) return null;
  if (view === 'history' || view === 'contacts') return campaignId || search ? null : { unit, view };
  if (!campaignId || !campaignIdPattern.test(campaignId)) return null;
  if (view !== 'campaign' && view !== 'review' && view !== 'confirm') return null;
  const params = new URLSearchParams(search);
  const newDraft = view === 'campaign' && params.get('new') === '1';
  return { unit, view, campaignId, newDraft, form: newDraft ? positiveId(params.get('form')) : undefined };
}

export function readNewsletterEntry(organization: number, userId: string): NewsletterEntry | undefined {
  const entry: NewsletterEntry | undefined = history.state?.festappNewsletter;
  if (entry?.organization !== organization || entry.userId !== userId || entry.hash !== location.hash
      || !Number.isSafeInteger(entry.position) || entry.position < 0) return undefined;
  if (entry.editorPosition !== undefined && (!Number.isSafeInteger(entry.editorPosition)
      || entry.editorPosition < 0 || entry.editorPosition > entry.position)) return undefined;
  return entry;
}

export function writeNewsletterEntry(route: NewsletterRoute, entry: NewsletterEntry, replace: boolean) {
  const url = new URL(location.href);
  url.hash = newsletterHash(route);
  const state = { ...history.state, festappNewsletter: { ...entry, hash: url.hash } };
  if (replace) history.replaceState(state, '', url);
  else history.pushState(state, '', url);
  return state.festappNewsletter;
}
