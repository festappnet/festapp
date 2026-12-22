import type { JSONContent } from '@tiptap/react';
import { useContext, useEffect, useEffectEvent, useLayoutEffect, useRef, useState, type FormEvent, type MouseEvent, type ReactNode } from 'react';
import { LanguagePicker } from './LanguagePicker';
import { MailBrand } from './brand';
import { MailIcon } from './MailIcon';
import { NewsletterConfirmation } from './NewsletterConfirmation';
import { MessageFrame } from './MessageFrame';
import type { MailApi } from './api';
import { m } from './paraglide/messages.js';
import {
  NewsletterError, newsletterError, newsletterTestAvailabilityText, newsletterCommand, newsletterExclusionMask, newsletterUnits, positiveId,
  type Campaign, type Catalog, type Draft,
  type MessagePreview, type NewsletterUnit, type RecipientReview, type TestAvailability, uploadNewsletterPhoto,
} from './newsletterApi';
import { NewsletterContacts, NewsletterDelivery, NewsletterHistory } from './NewsletterRecords';
import { NewsletterRichEditor } from './NewsletterRichEditor';
import { NewsletterTemplatePicker, type NewsletterTemplate } from './NewsletterTemplatePicker';
import { listenToMailHistory } from './mailRoute';
import { newsletterHash, parseNewsletterHash, readNewsletterEntry, writeNewsletterEntry, type NewsletterEntry, type NewsletterRoute } from './newsletterRoute';


export function NewsletterStudio({ api, userId, organization, signOut, mailAvailable }: {
  api: MailApi; userId: string; organization: number; signOut: () => void; mailAvailable: boolean;
}) {
  const [query] = useState(() => new URLSearchParams(location.search));
  const [units, setUnits] = useState<NewsletterUnit[]>();
  const [route, setRoute] = useState<NewsletterRoute>();
  const [failed, setFailed] = useState(false);
  const [locked, setLocked] = useState(false);
  const guard = useRef<() => 'busy' | 'dirty' | 'clean'>(undefined);
  const leavingDocument = useRef(false);
  const [discard, setDiscard] = useState<{ proceed: () => void }>();
  const onRestored = useRef<() => void>(undefined);
  const allowedEntry = useRef<NewsletterEntry>(undefined);
  const position = useRef<NewsletterEntry>(undefined);
  const afterTraversal = useRef<{ route: NewsletterRoute; replace: boolean }>(undefined);
  const mailQuery = new URLSearchParams({ organization: String(organization) });
  for (const key of ['festapp', 'theme']) {
    const value = query.get(key);
    if (value) mailQuery.set(key, value);
  }

  function navigate(next: NewsletterRoute, replace = false) {
    const old = position.current;
    const hash = newsletterHash(next);
    if (old?.hash === hash && location.hash === hash) return;
    const index = old ? old.position + Number(!replace) : 0;
    position.current = writeNewsletterEntry(next, {
      organization, userId, hash, position: index, parent: replace ? old?.parent : old?.hash,
      editorPosition: next.view === 'campaign' ? index : old?.editorPosition,
    }, replace || !old);
    setRoute(next);
  }

  function requestLeave(proceed: () => void) {
    const status = guard.current?.();
    if (status === 'busy') return;
    if (status === 'dirty') setDiscard({ proceed });
    else proceed();
  }

  useEffect(() => {
    if (!locked) return;
    // The browser owns confirmation when a tab closes or reloads.
    function warn(event: BeforeUnloadEvent) {
      if (leavingDocument.current) return;
      event.preventDefault();
      event.returnValue = '';
    }
    window.addEventListener('beforeunload', warn);
    return () => window.removeEventListener('beforeunload', warn);
  }, [locked]);

  function back(fallback: NewsletterRoute) {
    if (position.current?.parent === newsletterHash(fallback)) history.back();
    else requestLeave(() => navigate(fallback, true));
  }

  function completed(next: NewsletterRoute) {
    const current = position.current;
    const editorPosition = current?.editorPosition;
    // Replace the completed compose flow with its report. Back can return to
    // the screen that opened the editor, without reopening send confirmation.
    if (!current || editorPosition === undefined || current.position <= editorPosition) {
      navigate(next, true);
      return;
    }
    const destination = Math.max(0, editorPosition - 1);
    afterTraversal.current = { route: next, replace: editorPosition === 0 };
    history.go(destination - current.position);
  }

  const restore = useEffectEvent(() => {
    const next = parseNewsletterHash(location.hash);
    const entry = readNewsletterEntry(organization, userId);
    if (!next || !units?.some(({ id }) => id === next.unit)) return;
    if (afterTraversal.current) {
      position.current = entry;
      const action = afterTraversal.current;
      afterTraversal.current = undefined;
      navigate(action.route, action.replace);
      return;
    }
    const current = position.current;
    if (entry?.hash === current?.hash && entry?.position === current?.position) {
      const restored = onRestored.current;
      onRestored.current = undefined;
      restored?.();
      return;
    }
    const allowed = allowedEntry.current;
    allowedEntry.current = undefined;
    const approved = allowed && entry?.hash === allowed.hash && entry.position === allowed.position;
    const status = guard.current?.();
    if (!approved && current && route && (status === 'busy' || status === 'dirty')) {
      if (entry && current.position !== entry.position) {
        const steps = entry.position - current.position;
        onRestored.current = status === 'dirty' ? () => setDiscard({ proceed: () => {
          allowedEntry.current = entry;
          history.go(steps);
        } }) : undefined;
        history.go(-steps);
      } else {
        position.current = writeNewsletterEntry(route, current, true);
        if (status === 'dirty') setDiscard({ proceed: () => navigate(next, true) });
      }
      return;
    }
    position.current = entry ?? writeNewsletterEntry(next, {
      organization, userId, hash: newsletterHash(next), position: 0,
    }, true);
    setRoute(next);
  });
  useLayoutEffect(() => listenToMailHistory(() => restore(), 'newsletters'), []);

  useEffect(() => {
    const controller = new AbortController();
    void newsletterUnits(api, organization, controller.signal).then((rows) => {
      if (controller.signal.aborted) return;
      setUnits(rows);
      const explicitUnit = positiveId(query.get('unit'));
      const linked = parseNewsletterHash(location.hash);
      const unit = linked?.unit ?? explicitUnit ?? rows[0]?.id;
      if (!unit || !rows.some(({ id }) => id === unit)) return;
      const form = positiveId(query.get('form'));
      const initial: NewsletterRoute = linked ?? (form
        ? { unit, view: 'campaign', campaignId: crypto.randomUUID(), newDraft: true, form }
        : { unit, view: 'history' });
      const entry = linked && readNewsletterEntry(organization, userId);
      position.current = entry || writeNewsletterEntry(initial, {
        organization, userId, hash: newsletterHash(initial), position: 0,
        editorPosition: initial.view === 'campaign' ? 0 : undefined,
      }, true);
      setRoute(initial);
    }).catch(() => { if (!controller.signal.aborted) setFailed(true); });
    return () => controller.abort();
  }, [api, organization, query, userId]);

  return <div className="newsletter-studio">
    <header className="topbar">
      <h1><span className="newsletter-app-mark"><MailIcon name="newsletter" /></span>{m.newsletters()}</h1>
      <LanguagePicker />
      <button className="quiet" onClick={signOut} disabled={locked}>{m.signOut()}</button>
      {mailAvailable && <NewsletterAppSwitcher mailHref={'/?' + mailQuery} onMail={(event) => {
        if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey || !guard.current || guard.current() === 'clean') return;
        event.preventDefault();
        const href = event.currentTarget.href;
        requestLeave(() => {
          leavingDocument.current = true;
          location.assign(href);
        });
      }} />}
    </header>
    <main>
      {failed ? <p role="alert">{m.operationFailed()} <button onClick={() => location.reload()}>{m.reload()}</button></p>
        : !units ? <p role="status">{m.loading()}</p>
        : !route ? <p>{m.newsletterUnavailable()}</p>
        : <UnitCampaigns key={route.unit} api={api} route={route} navigate={navigate} back={back} completed={completed}
          guard={guard} lock={setLocked} requestLeave={requestLeave}
          organizerPicker={<label className="newsletter-unit">{m.newsletterOrganizer()}
            <select value={route.unit} disabled={locked} onChange={(event) => navigate({ unit: Number(event.target.value), view: 'history' })}>
              {units.map((row) => <option value={row.id} key={row.id}>{row.title}</option>)}
            </select>
          </label>} />}
    </main>
    {discard && <NewsletterConfirmation title={m.newsletterDiscard()} description={m.newsletterDiscardDescription()}
      action={m.newsletterDiscardAction()} onDismiss={() => setDiscard(undefined)} onConfirm={discard.proceed} />}
  </div>;
}

function NewsletterAppSwitcher({ mailHref, onMail }: { mailHref: string; onMail: (event: MouseEvent<HTMLAnchorElement>) => void }) {
  const menu = useRef<HTMLDetailsElement>(null);
  const trigger = useRef<HTMLElement>(null);
  const brand = useContext(MailBrand);

  useEffect(() => {
    function dismiss(event: PointerEvent) {
      if (menu.current?.open && event.target instanceof Node && !menu.current.contains(event.target)) menu.current.open = false;
    }
    document.addEventListener('pointerdown', dismiss);
    return () => document.removeEventListener('pointerdown', dismiss);
  }, []);

  return <details className="newsletter-app-switcher" ref={menu} onKeyDown={(event) => {
    if (event.key === 'Escape' && menu.current?.open) {
      event.preventDefault();
      menu.current.open = false;
      trigger.current?.focus();
    }
  }}>
    <summary ref={trigger} aria-label={m.newsletterApps()} title={m.newsletterApps()}>
      <MailIcon name="apps" /><span>{m.newsletterApps()}</span>
    </summary>
    <nav aria-label={m.newsletterApps()}>
      <span className="newsletter-app-option" aria-current="page"><MailIcon name="newsletter" />{m.newsletters()}</span>
      <a className="newsletter-app-option" href={mailHref} onClick={onMail}><MailIcon name="inbox" />{brand?.name || m.brand()}</a>
    </nav>
  </details>;
}

function emptyCampaign(catalog: Catalog, id: string, form?: number): Campaign {
  return {
    id, title: '', revision: 0, state: 'draft', includeExternal: false,
    senderId: catalog.preferredSenderId, canStop: false, counts: {},
    formIds: form && catalog.forms.some((row) => row.id === form) ? [form] : [],
  };
}

function UnitCampaigns({ api, route, navigate, back, completed, guard, lock, requestLeave, organizerPicker }: {
  api: MailApi; route: NewsletterRoute; navigate: (next: NewsletterRoute, replace?: boolean) => void;
  back: (fallback: NewsletterRoute) => void; completed: (next: NewsletterRoute) => void;
  guard: { current: (() => 'busy' | 'dirty' | 'clean') | undefined };
  lock: (value: boolean) => void; requestLeave: (proceed: () => void) => void; organizerPicker: ReactNode;
}) {
  const { unit } = route;
  const historyView: NewsletterRoute = { unit, view: 'history' };
  const campaignRoute = 'campaignId' in route ? route : undefined;
  const routeId = campaignRoute?.campaignId;
  const newDraft = campaignRoute?.newDraft;
  const form = campaignRoute?.form;
  const contacts = route.view === 'contacts';
  const [loadingCampaign, setLoadingCampaign] = useState(false);
  const [catalog, setCatalog] = useState<Catalog>();
  const [campaign, setCampaign] = useState<Campaign>();
  const [draft, setDraft] = useState<Draft>({ subject: '', body: '' });
  const [dirty, setDirty] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<unknown>();
  const [notice, setNotice] = useState<() => string>();
  const [live, setLive] = useState<MessagePreview>();
  const [liveError, setLiveError] = useState<unknown>();
  const [livePending, setLivePending] = useState(false);
  const [preparedReview, setReview] = useState<RecipientReview>();
  const confirming = route.view === 'confirm';
  const review = route.view === 'review' || confirming ? preparedReview : undefined;
  const [excluded, setExcluded] = useState<Set<number>>(() => new Set());
  const [recipientSearch, setRecipientSearch] = useState('');
  const [recipientLimit, setRecipientLimit] = useState(50);
  const [editorPending, setEditorPending] = useState(false);
  const [templatesOpen, setTemplatesOpen] = useState(true);
  const [pendingConfirmation, setPendingConfirmation] = useState<
    { type: 'template'; template: NewsletterTemplate } | { type: 'stop' | 'deleteDraft' }
  >();
  const templatePhotos = useRef(new Map<string, string>());
  const testRequest = useRef<string>(undefined);
  const confirmation = useRef<string>(undefined);
  const inFlight = useRef(false);

  async function refresh() {
    const result = await newsletterCommand<Catalog>(api, unit, 'list');
    setCatalog(result);
    return result;
  }

  useEffect(() => {
    const controller = new AbortController();
    void newsletterCommand<Catalog>(api, unit, 'list', {}, controller.signal).then((result) => {
      if (controller.signal.aborted) return;
      setCatalog(result);
    }).catch((reason) => { if (!controller.signal.aborted) setError(reason); });
    return () => controller.abort();
  }, [api, unit]);
  useEffect(() => { lock(dirty || busy || editorPending); return () => lock(false); }, [dirty, busy, editorPending, lock]);
  const campaignId = campaign?.id;
  const senderId = campaign?.senderId;
  const formIds = campaign?.formIds;
  const draftOpen = campaign?.state === 'draft';
  const hasBody = draft.document ? richDocumentHasContent(draft.document) : Boolean(draft.body.trim());
  const canPreview = !draft.document || hasBody || Boolean(draft.subject.trim());
  const canSave = !editorPending && hasBody && Boolean(campaign?.formIds.length || campaign?.includeExternal);
  useEffect(() => {
    if (!campaignId || !draftOpen || !canPreview || review || contacts) return;
    const controller = new AbortController();
    setLivePending(true);
    setLiveError(undefined);
    const timer = setTimeout(() => {
      void newsletterCommand<{ preview: MessagePreview }>(api, unit, 'renderDraft', {
        campaignId, senderId, formIds, draft: draftPayload(draft, true),
      }, controller.signal).then(({ preview }) => {
        if (!controller.signal.aborted) setLive(preview);
      }).catch((reason) => { if (!controller.signal.aborted) setLiveError(reason); })
        .finally(() => { if (!controller.signal.aborted) setLivePending(false); });
    }, 350);
    return () => { clearTimeout(timer); controller.abort(); };
  }, [api, unit, campaignId, draftOpen, senderId, formIds, draft, review, contacts, canPreview]);

  async function run(task: () => Promise<void>) {
    if (inFlight.current) return;
    inFlight.current = true;
    setBusy(true);
    setError(undefined);
    setNotice(undefined);
    try { await task(); } catch (reason) { setError(reason); }
    finally { inFlight.current = false; setBusy(false); }
  }

  function reset(next?: Campaign, content?: Draft) {
    setPendingConfirmation(undefined);
    setCampaign(next);
    if (content && next?.state === 'draft' && !content.document) {
      setDraft({
        ...content, document: legacyNewsletterDocument(content), images: undefined, layout: undefined,
        action: content.composition ? content.action : undefined,
      });
    } else {
      setDraft(content ?? { subject: '', body: '', document: { type: 'doc', content: [{ type: 'paragraph' }] } });
    }
    setEditorPending(false);
    setTemplatesOpen(!content);
    setPendingConfirmation(undefined);
    setDirty(false);
    clearReview();
    setLive(undefined);
    testRequest.current = undefined;
    setError(undefined);
    setNotice(undefined);
  }
  const restoreCampaign = useEffectEvent(() => {
    if (!catalog?.available || routeId === campaign?.id) return;
    if (!routeId) {
      reset();
      setLoadingCampaign(false);
      return;
    }
    if (newDraft) {
      reset(emptyCampaign(catalog, routeId, form));
      setLoadingCampaign(false);
      return;
    }
    const controller = new AbortController();
    reset();
    setLoadingCampaign(true);
    void newsletterCommand<Campaign & { draft: Draft }>(api, unit, 'get', { campaignId: routeId }, controller.signal)
      .then((row) => { if (!controller.signal.aborted) reset(row, row.draft); })
      .catch((reason) => { if (!controller.signal.aborted) setError(reason); })
      .finally(() => { if (!controller.signal.aborted) setLoadingCampaign(false); });
    return () => controller.abort();
  });
  useEffect(() => restoreCampaign(), [api, unit, catalog?.available, routeId, newDraft, form]);

  const reviewUnavailable = useEffectEvent(() => {
    if (!campaignRoute || campaign?.id !== routeId || campaignRoute.view === 'campaign' || preparedReview) return;
    navigate({ ...campaignRoute, view: 'campaign' }, true);
  });
  useEffect(() => { reviewUnavailable(); }, [campaign?.id, routeId, route.view, preparedReview]);

  function clearReview() {
    setReview(undefined);
    setExcluded(new Set());
    setRecipientSearch('');
    setRecipientLimit(50);
    confirmation.current = undefined;
  }
  useLayoutEffect(() => {
    const status = () => inFlight.current ? 'busy' : dirty || editorPending ? 'dirty' : 'clean';
    guard.current = status;
    return () => { if (guard.current === status) guard.current = undefined; };
  }, [guard, dirty, editorPending]);
  function changeDraft(delta: Partial<Draft>) {
    setDraft((previous) => ({ ...previous, ...delta }));
    setDirty(true);
    if (preparedReview) clearReview();
  }
  function applyTemplate(template: NewsletterTemplate) {
    void run(async () => {
      const { photo } = template;
      let document = template.document;
      if (photo) {
        let url = templatePhotos.current.get(photo.path);
        if (!url) {
          const image = await fetch(photo.path, { signal: AbortSignal.timeout(15_000) });
          if (!image.ok) throw new Error('Newsletter template photo is unavailable');
          const file = new File([await image.blob()], 'newsletter.jpg', { type: 'image/jpeg' });
          url = await uploadNewsletterPhoto(api, unit, file);
          templatePhotos.current.set(photo.path, url);
        }
        document = {
          ...document,
          content: [{ type: 'image', attrs: { src: url, alt: photo.alt } }, ...(document.content ?? [])],
        };
      }
      changeDraft({
        document, body: template.body, images: undefined, layout: undefined, action: undefined,
        subject: template.subject || draft.subject,
        edition: template.id === 'blank' ? null : { style: template.id, heading: template.subject, sections: [] },
      });
      setTemplatesOpen(false);
    });
  }
  function changeCampaign(delta: Partial<Campaign>) {
    setCampaign((previous) => previous && { ...previous, ...delta });
    setDirty(true);
  }
  function open(id: string) {
    requestLeave(() => navigate({ unit, view: 'campaign', campaignId: id }));
  }
  function save(event: FormEvent) {
    event.preventDefault();
    if (!campaign || !canSave) return;
    const reviewRequested = (event.nativeEvent as SubmitEvent).submitter?.getAttribute('value') === 'review';
    void run(async () => {
      const saved = await newsletterCommand<Campaign>(api, unit, 'save', {
        campaignId: campaign.id, revision: campaign.revision, title: campaign.title || draft.subject.trim(), senderId: campaign.senderId,
        formIds: campaign.formIds, includeExternal: campaign.includeExternal, draft: draftPayload(draft),
      });
      setCampaign(saved);
      navigate({ unit, view: 'campaign', campaignId: saved.id }, true);
      setDirty(false);
      testRequest.current = undefined;
      setCatalog((previous) => previous && { ...previous, campaigns: [saved, ...previous.campaigns.filter((row) => row.id !== saved.id)] });
      clearReview();
      if (!reviewRequested) { setNotice(() => m.saved); return; }
      const next = await newsletterCommand<RecipientReview>(api, unit, 'preview', { campaignId: saved.id, revision: saved.revision });
      if (next.recipientList.length !== next.count) throw new Error('incomplete recipient list');
      setReview(next);
      navigate({ unit, view: 'review', campaignId: saved.id });
    });
  }
  const selected = review ? review.count - excluded.size : 0;
  const availability = review?.testAvailability;
  const canTest = availability ? availability.status === 'ready' : review?.testAvailable === true;
  const testNote = newsletterTestAvailabilityText(availability) || (!canTest ? m.newsletterTestUnverified() : '');
  const testRetryAt = availability?.status === 'daily_limit' ? availability.retryAt : null;
  useEffect(() => {
    if (busy || !campaignId || campaignId !== routeId || !testRetryAt) return;
    const deadline = Date.parse(testRetryAt);
    if (!Number.isFinite(deadline)) return;
    const controller = new AbortController();
    let timer: ReturnType<typeof setTimeout>;
    async function checkAvailability() {
      try {
        const { testAvailability } = await newsletterCommand<{ testAvailability?: TestAvailability }>(
          api, unit, 'status', { campaignId }, controller.signal,
        );
        if (controller.signal.aborted) return;
        if (testAvailability && (testAvailability.status !== 'daily_limit' || testAvailability.retryAt !== testRetryAt)) {
          setReview((previous) => previous?.testAvailability?.retryAt === testRetryAt
            ? { ...previous, testAvailability } : previous);
          return;
        }
      } catch {
        // Keep the last confirmed state while the status request is unavailable.
      }
      if (!controller.signal.aborted) timer = setTimeout(checkAvailability, 30_000);
    }
    timer = setTimeout(checkAvailability, Math.max(0, deadline - Date.now()) + 1000);
    return () => { clearTimeout(timer); controller.abort(); };
  }, [api, unit, busy, campaignId, routeId, testRetryAt]);
  function send() {
    if (!campaign || !review || selected < 1 || !confirming) return;
    confirmation.current ??= crypto.randomUUID();
    void run(async () => {
      const queued = await newsletterCommand<Campaign>(api, unit, 'confirm', {
        campaignId: campaign.id, revision: campaign.revision, requestId: confirmation.current,
        previewKey: review.previewKey, confirmedCount: selected,
        excludedRecipientMask: newsletterExclusionMask(review.count, excluded),
      });
      reset(queued);
      completed({ unit, view: 'campaign', campaignId: queued.id });
      setNotice(() => m.newsletterQueued);
      await refresh();
    });
  }
  function updateTestAvailability(testAvailability?: TestAvailability) {
    if (testAvailability) setReview((previous) => previous && { ...previous, testAvailability });
  }
  function refreshTestAvailability() {
    if (!campaign) return;
    void run(async () => {
      const result = await newsletterCommand<{ testAvailability?: TestAvailability }>(api, unit, 'status', { campaignId: campaign.id });
      updateTestAvailability(result.testAvailability);
    });
  }
  function test() {
    if (!campaign || dirty || !campaign.revision || !canTest) return;
    testRequest.current ??= crypto.randomUUID();
    void run(async () => {
      try {
        const result = await newsletterCommand<{ testAvailability?: TestAvailability }>(api, unit, 'test', {
          campaignId: campaign.id, revision: campaign.revision, requestId: testRequest.current,
        });
        testRequest.current = undefined;
        updateTestAvailability(result.testAvailability);
        setNotice(() => m.newsletterTestQueued);
      } catch (reason) {
        if (reason instanceof NewsletterError && reason.testAvailability) {
          updateTestAvailability(reason.testAvailability);
          return;
        }
        throw reason;
      }
    });
  }
  function confirmCampaignAction(action: 'stop' | 'deleteDraft') {
    if (!campaign) return;
    void run(async () => {
      if (action === 'stop') {
        setCampaign(await newsletterCommand<Campaign>(api, unit, action, { campaignId: campaign.id }));
      } else {
        try {
          await newsletterCommand(api, unit, action, { campaignId: campaign.id, revision: campaign.revision });
        } catch (reason) {
          if (!(reason instanceof NewsletterError) || reason.code !== 'newsletter_campaign_missing') throw reason;
        }
        reset();
        navigate(historyView, true);
        setNotice(() => m.newsletterDraftDeleted);
      }
      await refresh();
    });
  }

  const startingBlank = pendingConfirmation?.type === 'template' && pendingConfirmation.template.id === 'blank';
  const confirmationLabels = pendingConfirmation?.type === 'deleteDraft'
    ? { title: m.newsletterDeleteDraftQuestion(), description: m.newsletterDeleteDraftDescription(), action: m.newsletterDeleteDraft() }
    : pendingConfirmation?.type === 'stop'
      ? { title: m.newsletterStopQuestion(), description: m.newsletterStopConfirm(), action: m.newsletterStop() }
      : { title: m.newsletterReplaceTemplate(),
        description: startingBlank ? m.newsletterStartBlankDescription() : m.newsletterReplaceTemplateDescription(),
        action: startingBlank ? m.newsletterStartBlank() : m.newsletterReplaceTemplateAction() };

  return <>
    {error != null && <p className="error notice" role="alert">{newsletterError(error)}{' '}
      {!catalog && <button onClick={() => void run(async () => { await refresh(); })}>{m.refresh()}</button>}</p>}
    {notice && <p className="notice" role="status">{notice()}</p>}
    {!catalog ? !error && <p role="status">{m.loading()}</p> : !catalog.available ? <p>{m.newsletterUnavailable()}</p> :
      <div className="newsletter-workspace">
        <aside className="newsletter-sidebar">
          {organizerPicker}
          <button type="button" className="primary newsletter-new" disabled={busy} onClick={() => {
            requestLeave(() => navigate({ unit, view: 'campaign', campaignId: crypto.randomUUID(), newDraft: true }));
          }}><MailIcon name="compose" />{m.newsletterNew()}</button>
          <nav aria-label={m.newsletters()}>
            <button type="button" className="newsletter-folder" disabled={busy} aria-current={contacts ? 'page' : undefined} onClick={() => {
              requestLeave(() => navigate({ unit, view: 'contacts' }));
            }}><MailIcon name="people" />{m.newsletterContacts()}</button>
            <button type="button" className="newsletter-folder" disabled={busy}
              aria-current={route.view === 'history' || (route.view === 'campaign' && campaign && !draftOpen) ? 'page' : undefined} onClick={() => {
                requestLeave(() => navigate(historyView));
              }}><MailIcon name="sendingHistory" />{m.newsletterHistory()}</button>
          </nav>
          {catalog.campaigns.some((row) => row.state === 'draft') && <h2>{m.folderDrafts()}</h2>}
          {catalog.campaigns.filter((row) => row.state === 'draft').map((row) => <button type="button" className="newsletter-campaign" key={row.id} disabled={busy}
            aria-current={!contacts && campaign?.id === row.id ? 'page' : undefined}
            onClick={() => open(row.id)}>
            <strong>{row.title}</strong>
          </button>)}
        </aside>
        <div hidden={route.view !== 'history'}>
          <NewsletterHistory api={api} unit={unit} active={route.view === 'history'} busy={busy} open={open} />
        </div>
        {contacts ? <NewsletterContacts api={api} unit={unit} forms={catalog.forms} changed={refresh} />
          : !routeId ? null
          : loadingCampaign ? <p role="status">{m.loading()}</p>
          : !campaign || campaign.id !== routeId ? null
          : !draftOpen ? <NewsletterDelivery key={campaign.id} api={api} unit={unit} campaign={campaign} busy={busy} stop={() => setPendingConfirmation({ type: 'stop' })} back={() => back(historyView)} />
          : <div className="newsletter-compose">
            {review ? <section className="panel newsletter-card">
              <h2>{m.newsletterReview()}</h2>
              <p>{m.newsletterAudienceCount({ selected, total: review.count, limit: review.maxRecipients })}</p>
              {selected > review.maxRecipients && <p>{m.newsletterBatchCapacity()}</p>}
              <label>{m.newsletterSearchRecipients()}<input type="search" value={recipientSearch} maxLength={254}
                disabled={busy || confirming} onChange={(event) => { setRecipientSearch(event.target.value); setRecipientLimit(50); }} /></label>
              <div className="newsletter-recipients">{review.recipientList.map((address, index) => ({ address, index, name: review.recipientNames[index] }))
                .filter(({ address, name }) => (address + ' ' + (name ?? '')).toLowerCase().includes(recipientSearch.toLowerCase()))
                .slice(0, recipientLimit).map(({ address, name, index }) => <label className="newsletter-check" key={index}>
                  <input type="checkbox" checked={!excluded.has(index)} disabled={busy || confirming} onChange={(event) => {
                    const included = event.target.checked;
                    confirmation.current = undefined;
                    setExcluded((previous) => { const next = new Set(previous); if (included) next.delete(index); else next.add(index); return next; });
                  }} /><span>{name ? name + ' · ' : ''}{address}</span>
                </label>)}</div>
              {recipientLimit < review.count && <button disabled={busy || confirming} onClick={() => setRecipientLimit(recipientLimit + 50)}>{m.next()}</button>}
              {confirming && <p role="status">{m.newsletterSendConfirm({ count: selected })}</p>}
              {!confirming && testNote && <p role="status">{testNote}</p>}
              <div className="newsletter-actions">
                <button disabled={busy} onClick={() => back({ unit, view: confirming ? 'review' : 'campaign', campaignId: campaign.id })}>{confirming ? m.cancel() : m.newsletterBackToDraft()}</button>
                {!confirming && <button disabled={busy || !canTest} onClick={test}>{m.newsletterTest()}</button>}
                {!confirming && availability && !canTest && <button disabled={busy} onClick={refreshTestAvailability}>{m.newsletterRefreshTest()}</button>}
                <button className="primary" disabled={busy || selected < 1}
                  onClick={() => confirming ? send() : navigate({ unit, view: 'confirm', campaignId: campaign.id })}>{confirming ? m.newsletterConfirmSend() : m.send()}</button>
              </div>
            </section> : <form className="panel newsletter-card newsletter-editor" onSubmit={save}>
              <header className="newsletter-pane-title">
                <h2>{m.newsletterEditor()}</h2>
                <button type="button" className="quiet newsletter-jump" onClick={() => {
                  const preview = document.getElementById('newsletter-preview');
                  preview?.focus({ preventScroll: true });
                  preview?.scrollIntoView();
                }}>{m.newsletterPreview()}</button>
              </header>
              <fieldset disabled={busy} className="newsletter-fields">
                <label>{m.subject()}<input required maxLength={160} value={draft.subject} onChange={(event) => changeDraft({ subject: event.target.value })} /></label>
                <details className="newsletter-template-choice newsletter-delivery-settings">
                  <summary>{m.newsletterDeliverySettings()} <span>{campaign.formIds.length + Number(campaign.includeExternal)}</span></summary>
                <label>{m.newsletterSender()}<select value={campaign.senderId ?? ''} onChange={(event) => changeCampaign({ senderId: event.target.value || null })}>
                  <option value="">{catalog.defaultFrom}</option>
                  {campaign.senderId && !catalog.senders.some((row) => row.id === campaign.senderId) && <option value={campaign.senderId} disabled>{m.senderUnavailable()}</option>}
                  {catalog.senders.map((row) => <option value={row.id} key={row.id}>{row.address}</option>)}
                </select></label>
                <div className="newsletter-audience">
                  <strong>{m.newsletterAudience()}</strong>
                  <div className="newsletter-audience-options">
                  {catalog.forms.map((row) => <label key={row.id} className="newsletter-check">
                    <input type="checkbox" checked={campaign.formIds.includes(row.id)} onChange={(event) => changeCampaign({
                      formIds: event.target.checked ? [...campaign.formIds, row.id] : campaign.formIds.filter((id) => id !== row.id),
                    })} /><span>{row.occasionTitle} · {row.title}</span></label>)}
                  {campaign.formIds.filter((id) => !catalog.forms.some((row) => row.id === id)).map((id) => <label key={id} className="newsletter-check">
                    <input type="checkbox" checked onChange={() => changeCampaign({ formIds: campaign.formIds.filter((form) => form !== id) })} />
                    <span>{m.newsletterFormUnavailable()}</span></label>)}
                  <label className="newsletter-check"><input type="checkbox" checked={campaign.includeExternal}
                    onChange={(event) => changeCampaign({ includeExternal: event.target.checked })} />
                    <span>{m.newsletterExternal({ count: catalog.externalCount })}</span></label>
                  </div>
                </div>
                </details>
                {!draft.composition && <details className="newsletter-template-choice" open={templatesOpen} onToggle={(event) => setTemplatesOpen(event.currentTarget.open)}>
                  <summary>{m.newsletterTemplates()}</summary>
                  <NewsletterTemplatePicker selected={draft.edition?.style ?? 'blank'} disabled={busy || editorPending} onChoose={(template) => {
                    if (hasBody || (template.subject && draft.subject.trim())) setPendingConfirmation({ type: 'template', template });
                    else applyTemplate(template);
                  }} />
                </details>}
                {draft.document && <NewsletterRichEditor key={campaign.id} document={draft.document} disabled={busy}
                  upload={(file) => uploadNewsletterPhoto(api, unit, file)} onPendingChange={setEditorPending}
                  onChange={(document, body) => changeDraft({ document, body })} />}
                <div className="newsletter-actions newsletter-editor-actions">
                  <button className="quiet" type="button" onClick={() => back(historyView)}>{m.close()}</button>
                  {campaign.revision > 0 && <button className="quiet" type="button" disabled={editorPending}
                    onClick={() => setPendingConfirmation({ type: 'deleteDraft' })}>{m.newsletterDeleteDraft()}</button>}
                  <button type="submit" disabled={!canSave}>{m.newsletterSave()}</button>
                  <button className="primary" type="submit" value="review" disabled={!canSave}>{m.newsletterReview()}</button>
                </div>
              </fieldset>
            </form>}
            <section id="newsletter-preview" tabIndex={0} aria-labelledby="newsletter-preview-title" className="panel newsletter-card newsletter-preview">
              <header className="newsletter-pane-title"><h2 id="newsletter-preview-title">{m.newsletterPreview()}</h2></header>
              {!review && !canPreview && <p className="newsletter-preview-empty">{m.newsletterPreviewEmpty()}</p>}
              {!review && canPreview && liveError != null && <p className="newsletter-preview-status" role="alert">{newsletterError(liveError)}</p>}
              {!review && canPreview && !liveError && (livePending || !live) && <p className="newsletter-preview-status" role="status">{m.loading()}</p>}
              {(review?.preview ?? (canPreview && live)) && <Preview message={(review?.preview ?? live)!} />}
            </section>
          </div>}
      </div>}
    {pendingConfirmation && <NewsletterConfirmation {...confirmationLabels}
      onDismiss={() => setPendingConfirmation(undefined)} onConfirm={() => {
        if (pendingConfirmation.type === 'template') applyTemplate(pendingConfirmation.template);
        else confirmCampaignAction(pendingConfirmation.type);
      }} />}
  </>;
}

function draftPayload(draft: Draft, live = false): Draft {
  const { action, images, edition, composition } = draft;
  const photos = draft.document ? [] : images?.filter((photo) => photo.url) ?? [];
  const layout = draft.document ? 'classic' : edition ? 'gallery' : composition ? photos.length ? 'featured' : 'classic' : draft.layout ?? 'classic';
  return { ...draft, edition: edition ?? null, layout, images: photos, action: live && (!action?.label.trim() || !action.url.trim()) ? undefined : action };
}

function richDocumentHasContent(node: JSONContent): boolean {
  return Boolean(node.text?.trim() || (node.type === 'image' && node.attrs?.src && typeof node.attrs.alt === 'string' && node.attrs.alt.trim()) || node.content?.some(richDocumentHasContent));
}

function legacyNewsletterDocument(draft: Draft): JSONContent {
  const block = (type: 'paragraph' | 'heading', text: string, level?: number): JSONContent => ({
    type,
    ...(level && { attrs: { level } }),
    content: text.split('\n').flatMap((line, index) => [
      ...(index ? [{ type: 'hardBreak' }] : []),
      ...(line ? [{ type: 'text', text: line }] : []),
    ]),
  });
  const body = draft.body.split(/\n{2,}/).filter(Boolean).map((text) => block('paragraph', text));
  const images = (draft.images ?? []).filter((photo) => photo.url).map(({ url, alt }) =>
    ({ type: 'image', attrs: { src: url, alt } }));
  const sections = draft.edition?.sections.flatMap(({ heading, body }) =>
    [...(heading ? [block('heading', heading, 2)] : []), ...(body ? [block('paragraph', body)] : [])]) ?? [];
  const heading = draft.composition?.heading ?? draft.edition?.heading;
  const title = heading ? [block('heading', heading, 1)] : [];
  const eventDetails = [draft.composition?.summary, draft.composition?.when, draft.composition?.where]
    .filter((text): text is string => Boolean(text)).map(text => block('paragraph', text));
  const note = draft.composition?.note ? [block('paragraph', draft.composition.note)] : [];
  const action: JSONContent[] = draft.action && !draft.composition ? [{
    type: 'paragraph', content: [{ type: 'text', text: draft.action.label, marks: [{ type: 'link', attrs: { href: draft.action.url } }] }],
  }] : [];
  const content = [...title, ...images, ...eventDetails, ...body, ...sections, ...note, ...action];
  return { type: 'doc', content: content.length ? content : [{ type: 'paragraph' }] };
}

function Preview({ message }: { message: MessagePreview }) {
  const [compact, setCompact] = useState(false);
  const [imagePreference, setImagePreference] = useState<'ask' | 'always' | 'never'>('ask');
  const imageSettings = { preference: imagePreference, change: setImagePreference };
  return <>
    <div className="newsletter-envelope">
      <strong>{message.subject}</strong>
      <p className="newsletter-from">{message.from}</p>
      <button type="button" aria-pressed={compact} onClick={() => setCompact(!compact)}>{m.newsletterMobilePreview()}</button>
    </div>
    <div className="newsletter-preview-stage"><div className={compact ? 'newsletter-preview-compact' : undefined}>
      <MessageFrame html={message.html} text={message.text} imageSettings={imageSettings} trustedImageUrls={message.imageSources} />
    </div></div>
    <details className="newsletter-preview-text"><summary>{m.newsletterPlainText()}</summary><pre>{message.text}</pre></details>
  </>;
}
