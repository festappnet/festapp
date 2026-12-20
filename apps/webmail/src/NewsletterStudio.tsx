import { useContext, useEffect, useRef, useState, type FormEvent, type ReactNode } from 'react';
import { LanguagePicker } from './LanguagePicker';
import { MailBrand } from './brand';
import { MailIcon } from './MailIcon';
import { MessageFrame } from './MessageFrame';
import type { MailApi } from './api';
import { m } from './paraglide/messages.js';
import {
  newsletterError, newsletterCommand, newsletterExclusionMask, newsletterUnits, positiveId,
  type Campaign, type Catalog, type Composition, type Draft,
  type MessagePreview, type NewsletterUnit, type RecipientReview, uploadNewsletterPhoto,
} from './newsletterApi';
import { NewsletterContacts, NewsletterDelivery, NewsletterHistory } from './NewsletterRecords';

const templates = ['digest', 'feature', 'bulletin', 'classic', 'featured', 'gallery'] as const;
const editionNames = { digest: m.newsletterDigest, feature: m.newsletterFeature, bulletin: m.newsletterBulletin };
const templateNames = { ...editionNames, classic: m.newsletterClassic, featured: m.newsletterFeatured, gallery: m.newsletterGallery };
const presetNames: Record<string, () => string> = {
  invitation: m.newsletterInvitation, registrationReminder: m.newsletterReminder, information: m.newsletterInformation,
  program: m.newsletterProgram, practical: m.newsletterPractical, thanks: m.newsletterThanks,
};


export function NewsletterStudio({ api, organization, signOut }: { api: MailApi; organization: number; signOut: () => void }) {
  const query = new URLSearchParams(location.search);
  const initialUnit = positiveId(query.get('unit'));
  const initialForm = positiveId(query.get('form'));
  const [units, setUnits] = useState<NewsletterUnit[]>();
  const [unit, setUnit] = useState<number>();
  const [failed, setFailed] = useState(false);
  const [locked, setLocked] = useState(false);
  const mailQuery = new URLSearchParams({ organization: String(organization) });
  for (const key of ['festapp', 'theme']) {
    const value = query.get(key);
    if (value) mailQuery.set(key, value);
  }
  useEffect(() => {
    const controller = new AbortController();
    void newsletterUnits(api, organization, controller.signal).then((rows) => {
      if (controller.signal.aborted) return;
      setUnits(rows);
      setUnit(initialUnit === undefined ? rows[0]?.id : rows.find((row) => row.id === initialUnit)?.id);
    }).catch(() => { if (!controller.signal.aborted) setFailed(true); });
    return () => controller.abort();
  }, [api, organization, initialUnit]);
  return <div className="newsletter-studio">
    <header className="topbar">
      <h1><span className="newsletter-app-mark"><MailIcon name="newsletter" /></span>{m.newsletters()}</h1>
      <LanguagePicker />
      <button className="quiet" onClick={signOut} disabled={locked}>{m.signOut()}</button>
      <NewsletterAppSwitcher mailHref={'/?' + mailQuery} />
    </header>
    <main>
      {failed ? <p role="alert">{m.operationFailed()} <button onClick={() => location.reload()}>{m.reload()}</button></p>
        : !units ? <p role="status">{m.loading()}</p>
        : !unit ? <p>{m.newsletterUnavailable()}</p>
        : <UnitCampaigns key={unit} api={api} unit={unit} initialForm={unit === initialUnit ? initialForm : undefined} lock={setLocked}
          organizerPicker={<label className="newsletter-unit">{m.newsletterOrganizer()}
            <select value={unit} disabled={locked} onChange={(event) => setUnit(Number(event.target.value))}>
              {units.map((row) => <option value={row.id} key={row.id}>{row.title}</option>)}
            </select>
          </label>} />}
    </main>
  </div>;
}

function NewsletterAppSwitcher({ mailHref }: { mailHref: string }) {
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
      <a className="newsletter-app-option" href={mailHref}><MailIcon name="inbox" />{brand?.name || m.brand()}</a>
    </nav>
  </details>;
}

function emptyCampaign(catalog: Catalog, form?: number): Campaign {
  return {
    id: crypto.randomUUID(), title: '', revision: 0, state: 'draft', includeExternal: false,
    senderId: catalog.preferredSenderId, canStop: false, counts: {},
    formIds: form && catalog.forms.some((row) => row.id === form) ? [form] : [],
  };
}

function UnitCampaigns({ api, unit, initialForm, lock, organizerPicker }: {
  api: MailApi; unit: number; initialForm?: number; lock: (value: boolean) => void; organizerPicker: ReactNode;
}) {
  const [catalog, setCatalog] = useState<Catalog>();
  const [campaign, setCampaign] = useState<Campaign>();
  const [draft, setDraft] = useState<Draft>({ subject: '', body: '' });
  const [dirty, setDirty] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<unknown>();
  const [notice, setNotice] = useState<() => string>();
  const [contacts, setContacts] = useState(false);
  const [keepHistory, setKeepHistory] = useState(false);
  const [live, setLive] = useState<MessagePreview>();
  const [liveError, setLiveError] = useState<unknown>();
  const [livePending, setLivePending] = useState(false);
  const [review, setReview] = useState<RecipientReview>();
  const [excluded, setExcluded] = useState<Set<number>>(() => new Set());
  const [recipientSearch, setRecipientSearch] = useState('');
  const [recipientLimit, setRecipientLimit] = useState(50);
  const [confirming, setConfirming] = useState(false);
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
      if (initialForm) reset(emptyCampaign(result, initialForm));
    }).catch((reason) => { if (!controller.signal.aborted) setError(reason); });
    return () => controller.abort();
  }, [api, unit, initialForm]);
  useEffect(() => { lock(dirty || busy); return () => lock(false); }, [dirty, busy, lock]);
  useEffect(() => {
    if (!dirty && !busy) return;
    const warn = (event: BeforeUnloadEvent) => { event.preventDefault(); event.returnValue = ''; };
    window.addEventListener('beforeunload', warn);
    return () => window.removeEventListener('beforeunload', warn);
  }, [dirty, busy]);

  const campaignId = campaign?.id;
  const senderId = campaign?.senderId;
  const formIds = campaign?.formIds;
  const draftOpen = campaign?.state === 'draft';
  useEffect(() => {
    if (!campaignId || !draftOpen || review || contacts) return;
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
  }, [api, unit, campaignId, draftOpen, senderId, formIds, draft, review, contacts]);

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
    setCampaign(next);
    setDraft(content ?? { subject: '', body: '', edition: { style: 'digest', heading: '', sections: [] } });
    setDirty(false);
    clearReview();
    setLive(undefined);
    testRequest.current = undefined;
    setError(undefined);
    setNotice(undefined);
  }
  function clearReview() {
    setReview(undefined);
    setExcluded(new Set());
    setRecipientSearch('');
    setRecipientLimit(50);
    setConfirming(false);
    confirmation.current = undefined;
  }
  function canLeave() { return !dirty || window.confirm(m.newsletterDiscard()); }
  function changeDraft(delta: Partial<Draft>) {
    setDraft((previous) => ({ ...previous, ...delta }));
    setDirty(true);
  }
  function changeCampaign(delta: Partial<Campaign>) {
    setCampaign((previous) => previous && { ...previous, ...delta });
    setDirty(true);
  }
  function open(id: string) {
    void run(async () => {
      const row = await newsletterCommand<Campaign & { draft: Draft }>(api, unit, 'get', { campaignId: id });
      reset(row, row.draft);
    });
  }
  function save(event: FormEvent) {
    event.preventDefault();
    if (!campaign) return;
    const reviewRequested = (event.nativeEvent as SubmitEvent).submitter?.getAttribute('value') === 'review';
    void run(async () => {
      const saved = await newsletterCommand<Campaign>(api, unit, 'save', {
        campaignId: campaign.id, revision: campaign.revision, title: campaign.title, senderId: campaign.senderId,
        formIds: campaign.formIds, includeExternal: campaign.includeExternal, draft: draftPayload(draft),
      });
      setCampaign(saved);
      setDirty(false);
      testRequest.current = undefined;
      setCatalog((previous) => previous && { ...previous, campaigns: [saved, ...previous.campaigns.filter((row) => row.id !== saved.id)] });
      if (!reviewRequested) { setNotice(() => m.saved); return; }
      clearReview();
      const next = await newsletterCommand<RecipientReview>(api, unit, 'preview', { campaignId: saved.id, revision: saved.revision });
      if (next.recipientList.length !== next.count) throw new Error('incomplete recipient list');
      setReview(next);
    });
  }
  const selected = review ? review.count - excluded.size : 0;
  function send() {
    if (!campaign || !review || selected < 1 || selected > review.maxRecipients || !confirming) return;
    confirmation.current ??= crypto.randomUUID();
    void run(async () => {
      const queued = await newsletterCommand<Campaign>(api, unit, 'confirm', {
        campaignId: campaign.id, revision: campaign.revision, requestId: confirmation.current,
        previewKey: review.previewKey, confirmedCount: selected,
        excludedRecipientMask: newsletterExclusionMask(review.count, excluded),
      });
      reset(queued);
      setNotice(() => m.newsletterQueued);
      await refresh();
    });
  }
  function test() {
    if (!campaign || dirty || !campaign.revision) return;
    testRequest.current ??= crypto.randomUUID();
    void run(async () => {
      await newsletterCommand(api, unit, 'test', { campaignId: campaign.id, revision: campaign.revision, requestId: testRequest.current });
      setNotice(() => m.newsletterTestQueued);
    });
  }
  function stop() {
    if (!campaign || !window.confirm(m.newsletterStopConfirm())) return;
    void run(async () => {
      setCampaign(await newsletterCommand<Campaign>(api, unit, 'stop', { campaignId: campaign.id }));
      await refresh();
    });
  }

  return <>
    {error != null && <p className="error notice" role="alert">{newsletterError(error)}{' '}
      {!catalog && <button onClick={() => void run(async () => { await refresh(); })}>{m.refresh()}</button>}</p>}
    {notice && <p className="notice" role="status">{notice()}</p>}
    {!catalog ? !error && <p role="status">{m.loading()}</p> : !catalog.available ? <p>{m.newsletterUnavailable()}</p> :
      <div className="newsletter-workspace">
        <aside className="newsletter-sidebar">
          {organizerPicker}
          <button type="button" className="primary newsletter-new" disabled={busy} onClick={() => {
            if (canLeave()) { reset(emptyCampaign(catalog)); setContacts(false); setKeepHistory(false); }
          }}><MailIcon name="compose" />{m.newsletterNew()}</button>
          <nav aria-label={m.newsletters()}>
            <button type="button" className="newsletter-folder" disabled={busy} aria-current={contacts ? 'page' : undefined} onClick={() => {
              if (canLeave()) { reset(); setContacts(true); setKeepHistory(false); }
            }}><MailIcon name="people" />{m.newsletterContacts()}</button>
            <button type="button" className="newsletter-folder" disabled={busy}
              aria-current={!contacts && !draftOpen ? 'page' : undefined} onClick={() => {
                if (canLeave()) { reset(); setContacts(false); }
              }}><MailIcon name="history" />{m.newsletterHistory()}</button>
          </nav>
          {catalog.campaigns.some((row) => row.state === 'draft') && <h2>{m.folderDrafts()}</h2>}
          {catalog.campaigns.filter((row) => row.state === 'draft').map((row) => <button type="button" className="newsletter-campaign" key={row.id} disabled={busy}
            aria-current={!contacts && campaign?.id === row.id ? 'page' : undefined}
            onClick={() => { if (!busy && canLeave()) { setContacts(false); setKeepHistory(false); open(row.id); } }}>
            <strong>{row.title}</strong>
          </button>)}
        </aside>
        {!contacts && (!campaign || keepHistory) && <div hidden={Boolean(campaign)}>
          <NewsletterHistory api={api} unit={unit} busy={busy} open={(id) => { setKeepHistory(true); open(id); }} />
        </div>}
        {contacts ? <NewsletterContacts api={api} unit={unit} forms={catalog.forms} changed={refresh} />
          : !campaign ? null
          : !draftOpen ? <NewsletterDelivery key={campaign.id} api={api} unit={unit} campaign={campaign} busy={busy} stop={stop} back={() => reset()} />
          : <div className="newsletter-compose">
            {review ? <section className="panel newsletter-card">
              <h2>{m.newsletterReview()}</h2>
              <p>{m.newsletterAudienceCount({ selected, total: review.count, limit: review.maxRecipients })}</p>
              <label>{m.newsletterSearchRecipients()}<input type="search" value={recipientSearch} maxLength={254}
                disabled={busy || confirming} onChange={(event) => { setRecipientSearch(event.target.value); setRecipientLimit(50); }} /></label>
              <div className="newsletter-recipients">{review.recipientList.map((address, index) => ({ address, index, name: review.recipientNames[index] }))
                .filter(({ address, name }) => (address + ' ' + (name ?? '')).toLowerCase().includes(recipientSearch.toLowerCase()))
                .slice(0, recipientLimit).map(({ address, name, index }) => <label className="newsletter-check" key={index}>
                  <input type="checkbox" checked={!excluded.has(index)} disabled={busy || confirming} onChange={(event) => {
                    const included = event.target.checked;
                    setExcluded((previous) => { const next = new Set(previous); if (included) next.delete(index); else next.add(index); return next; });
                  }} /><span>{name ? name + ' · ' : ''}{address}</span>
                </label>)}</div>
              {recipientLimit < review.count && <button disabled={busy || confirming} onClick={() => setRecipientLimit(recipientLimit + 50)}>{m.next()}</button>}
              {confirming && <p role="status">{m.newsletterSendConfirm({ count: selected })}</p>}
              <div className="newsletter-actions">
                <button disabled={busy} onClick={() => confirming ? setConfirming(false) : clearReview()}>{confirming ? m.cancel() : m.newsletterBackToDraft()}</button>
                {!confirming && review.testAvailable && <button disabled={busy} onClick={test}>{m.newsletterTest()}</button>}
                <button className="primary" disabled={busy || selected < 1 || selected > review.maxRecipients}
                  onClick={() => confirming ? send() : setConfirming(true)}>{confirming ? m.newsletterConfirmSend() : m.send()}</button>
              </div>
            </section> : <form className="panel newsletter-card newsletter-editor" onSubmit={save}>
              <header className="newsletter-pane-title">
                <h2>{m.newsletterEditor()}</h2>
                <a className="newsletter-jump" href="#newsletter-preview">{m.newsletterPreview()}</a>
              </header>
              <fieldset disabled={busy} className="newsletter-fields">
                <label>{m.newsletterTitle()}<input required maxLength={160} value={campaign.title} onChange={(event) => changeCampaign({ title: event.target.value })} /></label>
                <label>{m.newsletterSender()}<select value={campaign.senderId ?? ''} onChange={(event) => changeCampaign({ senderId: event.target.value || null })}>
                  <option value="">{catalog.defaultFrom}</option>
                  {campaign.senderId && !catalog.senders.some((row) => row.id === campaign.senderId) && <option value={campaign.senderId} disabled>{m.senderUnavailable()}</option>}
                  {catalog.senders.map((row) => <option value={row.id} key={row.id}>{row.address}</option>)}
                </select></label>
                <details className="newsletter-audience" open>
                  <summary>{m.newsletterAudience()} <span>{campaign.formIds.length + Number(campaign.includeExternal)}</span></summary>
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
                </details>
                <label>{m.subject()}<input required maxLength={160} value={draft.subject} onChange={(event) => changeDraft({ subject: event.target.value })} /></label>
                <TemplateEditor catalog={catalog} draft={draft} existingComposition={Boolean(campaign.revision && draft.composition)} change={changeDraft} />
                {draft.edition && <label>{m.newsletterHeading()}<input required maxLength={120} value={draft.edition.heading}
                  onChange={(event) => changeDraft({ edition: { ...draft.edition!, heading: event.target.value } })} /></label>}
                <label>{draft.edition ? m.newsletterIntro() : m.newsletterBody()}<textarea required rows={7} maxLength={12000} value={draft.body}
                  onChange={(event) => changeDraft({ body: event.target.value })} /></label>
                {draft.edition && <EditionSections edition={draft.edition} change={(edition) => changeDraft({ edition })} />}
                {(draft.edition || draft.layout === 'featured' || draft.layout === 'gallery' || draft.composition) &&
                  <PhotoFields draft={draft} change={changeDraft} upload={(file, index) => void run(async () => {
                    const photo = await uploadNewsletterPhoto(api, unit, file);
                    const images = [...(draft.images ?? [])];
                    images[index] = { url: photo, alt: images[index]?.alt ?? '' };
                    changeDraft({ images });
                  })} />}
                <label className="newsletter-check"><input type="checkbox" disabled={draft.composition?.kind === 'invitation'} checked={Boolean(draft.action)}
                  onChange={(event) => changeDraft({ action: event.target.checked ? { label: '', url: '' } : undefined })} /><span>{m.newsletterAddAction()}</span></label>
                {draft.action && <div className="newsletter-pair">
                  <label>{m.newsletterActionLabel()}<input required maxLength={80} value={draft.action.label}
                    onChange={(event) => changeDraft({ action: { ...draft.action!, label: event.target.value } })} /></label>
                  {draft.composition ? <label>{m.newsletterActionUrl()}<select required value={draft.action.url}
                    onChange={(event) => changeDraft({ action: { ...draft.action!, url: event.target.value } })}>
                    <option value=""> {m.newsletterChooseLink()}</option>
                    {catalog.compositionTargets.filter((row) => row.occasionId === draft.composition?.occasionId && row.kind === draft.composition?.kind && row.url)
                      .map((row) => <option key={row.url} value={row.url!}>{row.title}</option>)}
                  </select></label> : <label>{m.newsletterActionUrl()}<input required type="url" maxLength={2048} value={draft.action.url}
                    onChange={(event) => changeDraft({ action: { ...draft.action!, url: event.target.value } })} /></label>}
                </div>}
                <div className="newsletter-actions newsletter-editor-actions">
                  <button className="quiet" type="button" onClick={() => { if (canLeave()) reset(); }}>{m.close()}</button>
                  <button type="submit" disabled={!campaign.formIds.length && !campaign.includeExternal}>{m.newsletterSave()}</button>
                  <button className="primary" type="submit" value="review" disabled={!campaign.formIds.length && !campaign.includeExternal}>{m.newsletterReview()}</button>
                </div>
              </fieldset>
            </form>}
            <section id="newsletter-preview" tabIndex={0} aria-labelledby="newsletter-preview-title" className="panel newsletter-card newsletter-preview">
              <header className="newsletter-pane-title"><h2 id="newsletter-preview-title">{m.newsletterPreview()}</h2></header>
              {!review && liveError != null && <p className="newsletter-preview-status" role="alert">{newsletterError(liveError)}</p>}
              {!review && !liveError && (livePending || !live) && <p className="newsletter-preview-status" role="status">{m.loading()}</p>}
              {(review?.preview ?? live) && <Preview message={(review?.preview ?? live)!} />}
            </section>
          </div>}
      </div>}
  </>;
}

function draftPayload(draft: Draft, live = false): Draft {
  const { action, images, edition, composition } = draft;
  const photos = images?.filter((photo) => photo.url) ?? [];
  const layout = edition ? 'gallery' : composition ? photos.length ? 'featured' : 'classic' : draft.layout ?? 'classic';
  return { ...draft, edition: edition ?? null, layout, images: photos, action: live && (!action?.label.trim() || !action.url.trim()) ? undefined : action };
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
      <MessageFrame html={message.html} text={message.text} imageSettings={imageSettings} />
    </div></div>
    <details className="newsletter-preview-text"><summary>{m.newsletterPlainText()}</summary><pre>{message.text}</pre></details>
  </>;
}

function TemplateEditor({ catalog, draft, change, existingComposition }: {
  catalog: Catalog; draft: Draft; change: (delta: Partial<Draft>) => void; existingComposition: boolean;
}) {
  const chosen = draft.composition ? draft.composition.preset ?? draft.composition.kind : draft.edition?.style ?? draft.layout ?? 'classic';
  function choose(template: typeof templates[number]) {
    if (template === 'classic' || template === 'featured' || template === 'gallery') {
      change({ edition: null, composition: undefined, layout: template, images: draft.images?.slice(0, template === 'classic' ? 0 : template === 'featured' ? 1 : 3) });
      return;
    }
    change({ edition: { heading: draft.edition?.heading || draft.subject, sections: draft.edition?.sections ?? [], style: template }, composition: undefined });
  }
  const composition = draft.composition;
  function chooseComposition(preset: string) {
    const kind = preset === 'invitation' || preset === 'registrationReminder' ? 'invitation' : 'information';
    change({
      composition: { heading: draft.edition?.heading || draft.subject, summary: '', ...composition, kind, preset, occasionId: composition?.kind === kind ? composition.occasionId : undefined },
      edition: null, images: draft.images?.slice(0, 1),
      action: kind === 'invitation' ? { label: draft.action?.label || m.newsletterInvitation(), url: composition?.kind === kind ? draft.action?.url ?? '' : '' } : undefined,
    });
  }
  return <fieldset className="newsletter-templates"><legend>{m.newsletterTemplates()}</legend>
    {!existingComposition && <div className="newsletter-template-grid">
      {templates.map((template) => <button type="button" key={template} data-template={template}
        aria-pressed={chosen === template} onClick={() => choose(template)}>
        <span className="newsletter-template-art" aria-hidden="true"><i /><i /><i /></span>{templateNames[template]()}
      </button>)}
    </div>}
    {(catalog.compositionKinds.length > 0 || composition) && <label>{m.newsletterEventTemplates()}<select value={composition ? chosen : ''}
      onChange={(event) => { if (event.target.value) chooseComposition(event.target.value); }}>
      <option value="" disabled>{m.newsletterChooseTemplate()}</option>
      {Object.entries(presetNames).map(([preset, label]) => <option key={preset} value={preset}>{label()}</option>)}
    </select></label>}
    {composition && <>
      <label>{m.newsletterEvent()}<select required value={composition.occasionId ?? ''}
        onChange={(event) => change({ composition: { ...composition, occasionId: positiveId(event.target.value) },
          action: draft.action && { ...draft.action, url: '' } })}>
        <option value="" disabled>{m.newsletterChooseEvent()}</option>
        {[...new Map(catalog.compositionTargets.filter((row) => row.kind === composition.kind).map((row) => [row.occasionId, row])).values()]
          .map((row) => <option value={row.occasionId} key={row.occasionId}>{row.title}</option>)}
      </select></label>
      {(['heading', 'summary', 'when', 'where', 'note'] as const).map((key) => <label key={key}>{
        { heading: m.newsletterHeading, summary: m.newsletterSummary, when: m.newsletterWhen, where: m.newsletterWhere, note: m.newsletterNote }[key]()
      }<input required={key === 'heading' || key === 'summary' || (composition.kind === 'invitation' && key !== 'note')}
        maxLength={{ heading: 100, summary: 140, when: 100, where: 160, note: 300 }[key]} value={composition[key] ?? ''}
        onChange={(event) => change({ composition: { ...composition, [key]: event.target.value } })} /></label>)}
    </>}
  </fieldset>;
}

function EditionSections({ edition, change }: {
  edition: NonNullable<Draft['edition']>; change: (edition: NonNullable<Draft['edition']>) => void;
}) {
  const { sections } = edition;
  return <fieldset className="newsletter-sections"><legend>{m.newsletterSections()}</legend>
    {sections.map((section, index) => <div className="newsletter-section" key={index}>
      <label>{m.newsletterHeading()}<input value={section.heading} required maxLength={120}
        onChange={(event) => change({ ...edition, sections: sections.map((row, i) => i === index ? { ...row, heading: event.target.value } : row) })} /></label>
      <label>{m.newsletterBody()}<textarea value={section.body} required rows={4} maxLength={1200}
        onChange={(event) => change({ ...edition, sections: sections.map((row, i) => i === index ? { ...row, body: event.target.value } : row) })} /></label>
      <button type="button" onClick={() => change({ ...edition, sections: sections.filter((_, i) => i !== index) })}>{m.newsletterRemoveSection()}</button>
    </div>)}
    {sections.length < 6 && <button type="button" onClick={() => change({ ...edition, sections: [...sections, { heading: '', body: '' }] })}>{m.newsletterAddSection()}</button>}
  </fieldset>;
}

function PhotoFields({ draft, change, upload }: {
  draft: Draft; change: (delta: Partial<Draft>) => void; upload: (file: File, index: number) => void;
}) {
  const images = draft.images ?? [];
  const max = draft.edition || draft.layout === 'gallery' ? 3 : 1;
  return <fieldset className="newsletter-sections"><legend>{m.newsletterPhotos()}</legend>
    {images.map((photo, index) => <div className="newsletter-section" key={index}>
      <label>{m.newsletterPhotoUrl()}<input type="url" value={photo.url} maxLength={512} required onChange={(event) =>
        change({ images: images.map((row, i) => i === index ? { ...row, url: event.target.value } : row) })} /></label>
      <label>{m.newsletterAlt()}<input required={Boolean(draft.edition || draft.composition)} maxLength={160} value={photo.alt} onChange={(event) =>
        change({ images: images.map((row, i) => i === index ? { ...row, alt: event.target.value } : row) })} /></label>
      <button type="button" onClick={() => change({ images: images.filter((_, i) => i !== index) })}>{m.newsletterRemovePhoto()}</button>
    </div>)}
    {images.length < max && <div className="newsletter-actions">
      <label>{m.newsletterUploadPhoto()}<input type="file" accept="image/png,image/jpeg,image/gif,image/webp" onChange={(event) => {
        const file = event.target.files?.[0];
        event.target.value = '';
        if (file) upload(file, images.length);
      }} /></label>
      <button type="button" onClick={() => change({ images: [...images, { url: '', alt: '' }] })}>{m.newsletterAddPhotoLink()}</button>
    </div>}
  </fieldset>;
}
