import { MailSelect } from './MailSelect';
import { importNewsletterContacts, newsletterContactCsv, type NewsletterContactInput } from './newsletterContactsCsv';
import { useEffect, useRef, useState, type FormEvent, type ReactNode } from 'react';
import { newsletterCampaignDisplayState, newsletterCommand, newsletterError, type Campaign, type Catalog } from './newsletterApi';
import type { MailApi } from './api';
import { m } from './paraglide/messages.js';
import { getLocale } from './paraglide/runtime.js';
import { NewsletterConfirmation } from './NewsletterConfirmation';
import { MailIcon } from './MailIcon';

const states: Record<string, () => string> = {
  draft: m.folderDrafts, queued: m.deliveryQueued, pending: m.deliveryQueued, accepted: m.deliverySent,
  delivered: m.deliveryDelivered, retry: m.deliveryRetry, unknown: m.deliveryUnknown, failed: m.deliveryFailed,
  bounced: m.deliveryBounced, partial: m.deliveryPartial, scheduled: m.deliveryScheduled, suppressed: m.deliverySuppressed,
  sent: m.deliverySent, paused: m.deliveryPaused, stopped: m.newsletterStopped, skipped: m.newsletterSkipped,
  sending: m.newsletterSending, completed: m.newsletterCompleted, rejected: m.newsletterRejected,
  reject: m.newsletterRejected, rendering_failure: m.deliveryFailed, delay: m.newsletterDelayed,
  complaint: m.newsletterComplaint, complained: m.newsletterComplaint, expired: m.newsletterExpired,
  cancelled: m.newsletterStopped, waiting: m.deliveryQueued, bounce: m.deliveryBounced,
  dead: m.deliveryFailed, retry_wait: m.deliveryRetry, blocked: m.deliverySuppressed, unavailable: m.unavailable,
  open: m.newsletterOpened, click: m.newsletterClicked,
  delivery: m.deliveryDelivered, confirmed: m.deliveryDelivered, send: m.deliverySent,
  materialized: m.newsletterCompleted,
};

function newsletterState(value: string) { return states[value]?.() ?? value; }

function date(value: string | null | undefined) {
  if (!value) return '';
  const time = new Date(value);
  return Number.isNaN(time.valueOf()) ? '' : new Intl.DateTimeFormat(getLocale(), { dateStyle: 'medium', timeStyle: 'short' }).format(time);
}

function Badge({ state, label }: { state: string; label?: string }) {
  return <span className="newsletter-badge" data-state={state}>{label ?? newsletterState(state)}</span>;
}

function RecordTable({ title, headings, children }: { title: string; headings: string[]; children: ReactNode }) {
  return <div className="newsletter-table-scroll" role="region" aria-label={title} tabIndex={0}>
    <table className="newsletter-table" aria-label={title}>
      <thead><tr>{headings.map((label) => <th key={label} scope="col">{label}</th>)}</tr></thead>
      <tbody>{children}</tbody>
    </table>
  </div>;
}

function Pagination({ label, previous, next }: { label: string; previous?: () => void; next?: () => void }) {
  return <div className="newsletter-pagination">
    <span>{label}</span>
    <div className="newsletter-actions"><button disabled={!previous} onClick={previous}>{m.previous()}</button>
      <button disabled={!next} onClick={next}>{m.next()}</button></div>
  </div>;
}

function deliveredCount(campaign: Campaign) {
  return campaign.deliveredCount ?? campaign.counts.delivery ?? 0;
}

function displayCount(value: number) {
  return value.toLocaleString(getLocale(), { useGrouping: value >= 10_000 });
}

function recipientTotal(counts: Campaign['counts']) {
  return Object.values(counts).reduce((sum, total) => sum + total, 0);
}

type HistoryPage = { campaigns: Campaign[]; next: string | null };

export function NewsletterHistory({ api, unit, open, busy, active }: {
  api: MailApi; unit: number; active: boolean; open: (id: string) => void; busy: boolean;
}) {
  const [result, setResult] = useState<HistoryPage>();
  const [search, setSearch] = useState('');
  const [cursor, setCursor] = useState<string[]>([]);
  const [error, setError] = useState<unknown>();
  const [reload, setReload] = useState(0);
  const afterId = cursor.at(-1);

  useEffect(() => {
    if (!active) return;
    const controller = new AbortController();
    const timer = setTimeout(() => {
      void newsletterCommand<HistoryPage>(api, unit, 'history', { search, afterId }, controller.signal).then((page) => {
        if (!controller.signal.aborted) { setResult(page); setError(undefined); }
      }).catch((reason) => { if (!controller.signal.aborted) setError(reason); });
    }, search ? 180 : 0);
    return () => { controller.abort(); clearTimeout(timer); };
  }, [api, unit, search, afterId, reload, active]);

  return <section className="panel newsletter-card newsletter-records">
    <header className="newsletter-record-header"><h2>{m.newsletterHistory()}</h2>
      <button onClick={() => { setError(undefined); setReload(reload + 1); }}>{m.refresh()}</button>
    </header>
    <div className="newsletter-record-filters">
      <label>{m.newsletterHistorySearch()}<input type="search" value={search} maxLength={254}
        onChange={(event) => { setResult(undefined); setError(undefined); setCursor([]); setSearch(event.target.value); }} /></label>
    </div>
    {error != null && <p className="error notice" role="alert">{newsletterError(error)}</p>}
    {result ? <><RecordTable title={m.newsletterHistory()} headings={[
      m.newsletterTitle(), m.newsletterQueuedAt(), m.newsletterDeliveryState(), m.newsletterRecipientCount(), m.deliveryDelivered(),
    ]}>
      {result.campaigns.map((row) => <tr key={row.id}>
        <th scope="row"><button className="newsletter-row-link" disabled={busy} onClick={() => open(row.id)}>{row.title}</button></th>
        <td>{date(row.queuedAt) || '—'}</td><td><Badge state={newsletterCampaignDisplayState(row)} /></td>
        <td>{displayCount(recipientTotal(row.counts))}</td>
        <td>{displayCount(deliveredCount(row))}</td>
      </tr>)}
    </RecordTable>
    {result.campaigns.length === 0 && <p className="newsletter-record-empty">{m.newsletterHistoryEmpty()}</p>}</> :
      !error && <p role="status">{m.loading()}</p>}
    <Pagination label={m.newsletterPageNumber({ page: cursor.length + 1 })}
      previous={cursor.length ? () => { setResult(undefined); setError(undefined); setCursor(cursor.slice(0, -1)); } : undefined}
      next={result?.next ? () => { setCursor([...cursor, result.next!]); setError(undefined); setResult(undefined); } : undefined} />
  </section>;
}

type DeliveryRow = {
  id: string; recipient: string | null; state: string; state_at: string | null; order_symbol?: string | null;
  accepted_at?: string | null; delivered_at?: string | null; opened_at?: string | null; clicked_at?: string | null;
};
type DeliveryPage = { rows: DeliveryRow[]; next: string | null };
type DeliveryDetail = {
  message?: { state: string };
  attempts: { id: string; state: string; at: string | null; error?: string }[];
  events: { type: string; at: string }[];
};

export function NewsletterDelivery({ api, unit, campaign, busy, stop, back }: {
  api: MailApi; unit: number; campaign: Campaign; busy: boolean; stop: () => void; back: () => void;
}) {
  const [status, setStatus] = useState(campaign);
  const [page, setPage] = useState<DeliveryPage>();
  const [cursor, setCursor] = useState<string[]>([]);
  const [search, setSearch] = useState('');
  const [filter, setFilter] = useState('');
  const [updated, setUpdated] = useState(0);
  const [detail, setDetail] = useState<DeliveryDetail>();
  const [selected, setSelected] = useState<DeliveryRow>();
  const [error, setError] = useState<unknown>();
  const [detailError, setDetailError] = useState<unknown>();
  const [detailVersion, setDetailVersion] = useState(0);
  const afterId = cursor.at(-1);
  const campaignId = campaign.id;
  const selectedId = selected?.id;
  const selectedRow = page?.rows.find((row) => row.id === selectedId) ?? selected;
  const selectedStateAt = selectedRow?.state_at;
  const selectedOpenedAt = selectedRow?.opened_at;
  const selectedClickedAt = selectedRow?.clicked_at;

  useEffect(() => { setStatus(campaign); }, [campaign]);
  useEffect(() => {
    const controller = new AbortController();
    let running = false;
    setError(undefined);
    async function refresh(initial = false) {
      if ((!initial && document.hidden) || running) return;
      running = true;
      try {
        const [result, summary] = await Promise.all([
          newsletterCommand<DeliveryPage>(api, unit, 'deliveryPage', { campaignId, afterId, search, state: filter || undefined }, controller.signal),
          newsletterCommand<Campaign>(api, unit, 'status', { campaignId }, controller.signal),
        ]);
        if (!controller.signal.aborted) { setPage(result); setStatus(summary); setError(undefined); }
      } catch (reason) { if (!controller.signal.aborted) setError(reason); }
      finally { running = false; }
    }
    const start = setTimeout(() => { void refresh(true); }, search ? 180 : 0);
    const timer = setInterval(() => { void refresh(); }, 15000);
    return () => { controller.abort(); clearTimeout(start); clearInterval(timer); };
  }, [api, unit, campaignId, afterId, search, filter, updated, campaign.state]);

  useEffect(() => {
    if (!selectedId) return;
    const controller = new AbortController();
    void newsletterCommand<DeliveryDetail>(api, unit, 'deliveryDetail', {
      campaignId, recipientId: selectedId,
    }, controller.signal).then((data) => {
      if (!controller.signal.aborted) { setDetail(data); setDetailError(undefined); }
    }).catch((reason) => { if (!controller.signal.aborted) setDetailError(reason); });
    return () => controller.abort();
  }, [selectedId, selectedStateAt, selectedOpenedAt, selectedClickedAt, campaignId, api, unit, detailVersion]);

  function openRecipient(row: DeliveryRow) {
    if (row.id === selectedId) return;
    setDetail(undefined); setDetailError(undefined); setSelected(row);
  }
  function changeFilter(value: string) {
    setPage(undefined); setCursor([]); setFilter(value); setSelected(undefined);
  }
  const metrics = [['confirmed', deliveredCount(status)],
    ...Object.entries(status.counts).filter(([state]) => !['delivery', 'open', 'click'].includes(state))] as const;

  return <section className="panel newsletter-card newsletter-records">
    <header className="newsletter-record-header">
      <div>
        <button className="newsletter-row-link newsletter-record-back" onClick={back}><MailIcon name="back" />{m.newsletterBackToHistory()}</button>
        <h2>{status.title}</h2>
        <div className="newsletter-record-meta"><Badge state={newsletterCampaignDisplayState(status)} />
          {status.queuedAt && <span>{m.newsletterQueuedAt()} · {date(status.queuedAt)}</span>}</div>
      </div>
      <div className="newsletter-actions">
        <button onClick={() => { setUpdated(updated + 1); setDetailVersion(detailVersion + 1); }}>{m.refresh()}</button>
        {status.canStop && <button disabled={busy} onClick={stop}>{m.newsletterStop()}</button>}
      </div>
    </header>
    <div className="newsletter-metrics">
      <div><strong>{displayCount(recipientTotal(status.counts))}</strong><span>{m.newsletterRecipientTotal()}</span></div>
      {metrics.map(([state, total]) => <button key={state} aria-pressed={filter === state}
        onClick={() => changeFilter(filter === state ? '' : state)}>
        <strong>{displayCount(total)}</strong><span>{newsletterState(state)}</span>
      </button>)}
    </div>
    <h3>{m.newsletterDelivery()}</h3>
    <div className="newsletter-record-filters">
      <label>{m.newsletterSearchRecipients()}<input type="search" maxLength={254} value={search} placeholder={m.newsletterSearchEmail()}
        onChange={(event) => { setPage(undefined); setCursor([]); setSelected(undefined); setSearch(event.target.value); }} /></label>
      <label>{m.newsletterDeliveryState()}<MailSelect label={m.newsletterDeliveryState()} value={filter} onChange={changeFilter}
        options={[
          { value: '', label: m.newsletterAllStates() },
          ...[...new Set([...metrics.map(([state]) => state), ...(filter ? [filter] : []), 'open', 'click'])]
            .map((state) => ({ value: state, label: newsletterState(state) })),
        ]} /></label>
    </div>
    {error != null && <p className="error notice" role="alert">{newsletterError(error)}</p>}
    {page ? <><RecordTable title={m.newsletterDelivery()} headings={[
      m.newsletterSubscriber(), m.newsletterDeliveryState(), m.deliveryDelivered(), m.newsletterLastChange(),
    ]}>
      {page.rows.map((row) => <tr key={row.id} data-selected={selectedId === row.id}>
        <th scope="row"><button className="newsletter-row-link" aria-haspopup="dialog" onClick={() => openRecipient(row)}>
          {row.recipient ?? m.newsletterAddressUnavailable()}</button>
          {row.order_symbol && <small>{m.newsletterOrderSymbol({ symbol: row.order_symbol })}</small>}
        </th>
        <td><Badge state={row.state} /></td>
        <td>{date(row.delivered_at) || '—'}</td><td>{date(row.state_at) || '—'}</td>
      </tr>)}
    </RecordTable>
    {page.rows.length === 0 && <p className="newsletter-record-empty">{m.newsletterNoRecipients()}</p>}</> :
      !error && <p role="status">{m.loading()}</p>}
    <Pagination label={m.newsletterPageNumber({ page: cursor.length + 1 })}
      previous={cursor.length ? () => { setPage(undefined); setSelected(undefined); setCursor(cursor.slice(0, -1)); } : undefined}
      next={page?.next ? () => { setCursor([...cursor, page.next!]); setSelected(undefined); setPage(undefined); } : undefined} />
    {selectedRow && <RecordDialog title={selectedRow.recipient ?? m.newsletterAddressUnavailable()} close={() => setSelected(undefined)}>
      <Badge state={detail?.message?.state ?? selectedRow.state} />
      <dl className="newsletter-record-data">
        {([
          [m.deliverySent(), selectedRow.accepted_at], [m.deliveryDelivered(), selectedRow.delivered_at],
          [m.newsletterOpened(), selectedRow.opened_at], [m.newsletterClicked(), selectedRow.clicked_at],
        ] as const).filter(([, value]) => value).map(([label, value]) => <div key={label}><dt>{label}</dt><dd>{date(value)}</dd></div>)}
      </dl>
      {detailError != null && <p className="error notice" role="alert">{newsletterError(detailError)}</p>}
      {detail ? <>
        <Timeline title={m.newsletterEvents()} entries={detail.events.map((row) => ({ state: row.type, at: row.at }))} />
        <Timeline title={m.newsletterAttempts()} entries={detail.attempts} />
      </> : !detailError && <p role="status">{m.loading()}</p>}
    </RecordDialog>}
  </section>;
}

function Timeline({ title, entries }: { title: string; entries: { state: string; at: string | null; error?: string }[] }) {
  return <section className="newsletter-timeline">
    <h4>{title}</h4>
    {entries.length ? <ol>{entries.map((row, index) => <li key={index}>
      <strong>{newsletterState(row.state)}</strong>{row.at && <time dateTime={row.at}>{date(row.at)}</time>}
      {row.error && <p>{row.error}</p>}
    </li>)}</ol> : <p>{m.newsletterNoActivity()}</p>}
  </section>;
}

function RecordDialog({ title, close, children }: { title: string; close: () => void; children: ReactNode }) {
  const dialog = useRef<HTMLDialogElement>(null);
  useEffect(() => {
    const element = dialog.current;
    element?.showModal();
    return () => element?.close();
  }, []);
  return <dialog ref={dialog} className="newsletter-record-dialog" aria-label={title}
    onCancel={(event) => { event.preventDefault(); close(); }}>
    <header><h3>{title}</h3><button type="button" aria-label={m.close()} autoFocus onClick={close}><MailIcon name="close" /></button></header>
    <div>{children}</div>
  </dialog>;
}

type Contact = { id: string; email: string; firstName: string | null; lastName: string | null; source?: string; consentedAt: string };
type ContactList = { contacts: Contact[]; total: number; organizerRevision?: number };
export function NewsletterContacts({ api, unit, forms, changed }: {
  api: MailApi; unit: number; forms: Catalog['forms']; changed: () => Promise<unknown>;
}) {
  const [result, setResult] = useState<ContactList>();
  const [search, setSearch] = useState('');
  const [formId, setFormId] = useState<number>();
  const [offset, setOffset] = useState(0);
  const [reload, setReload] = useState(0);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<unknown>();
  const [selected, setSelected] = useState<Contact>();
  const [confirmRemoval, setConfirmRemoval] = useState(false);
  const [editing, setEditing] = useState<Contact>();
  const [importing, setImporting] = useState(false);
  const [addresses, setAddresses] = useState('');
  const [source, setSource] = useState('');
  const [consentDate, setConsentDate] = useState('');
  const [attested, setAttested] = useState(false);
  const inFlight = useRef(false);

  useEffect(() => {
    const controller = new AbortController();
    const timer = setTimeout(() => {
      void newsletterCommand<ContactList>(api, unit, 'contacts', { search, offset, formId }, controller.signal).then((rows) => {
        if (!controller.signal.aborted) { setResult(rows); setError(undefined); }
      }).catch((reason) => { if (!controller.signal.aborted) setError(reason); });
    }, search ? 180 : 0);
    return () => { clearTimeout(timer); controller.abort(); };
  }, [api, unit, search, offset, formId, reload]);

  async function run(task: () => Promise<void>) {
    if (inFlight.current) return;
    inFlight.current = true;
    setBusy(true);
    setError(undefined);
    try { await task(); } catch (reason) { setError(reason); }
    finally { setBusy(false); inFlight.current = false; }
  }

  async function save(data: { contacts?: NewsletterContactInput[]; updates?: object[]; removals?: string[] }) {
    if (result?.organizerRevision === undefined) return;
    await newsletterCommand(api, unit, 'saveContacts', {
      organizerRevision: result.organizerRevision, contacts: [], updates: [], removals: [], consentConfirmed: attested, ...data,
    });
    setReload(reload + 1);
    await changed();
  }
  function importContacts(event: FormEvent) {
    event.preventDefault();
    if (!attested) return;
    void run(async () => {
      await save({ contacts: importNewsletterContacts(addresses, source, consentDate) });
      setAddresses(''); setSource(''); setConsentDate(''); setAttested(false); setImporting(false); setOffset(0);
    });
  }
  function exportContacts() {
    if (result?.organizerRevision === undefined) return;
    void run(async () => {
      const rows: (Contact & { source: string })[] = [];
      let cursor: { afterId: string; asOf: string } | undefined;
      do {
        const page = await newsletterCommand<{ contacts: (Contact & { source: string })[]; asOf: string }>(api, unit, 'exportContacts', {
          organizerRevision: result.organizerRevision, ...cursor,
        });
        rows.push(...page.contacts);
        cursor = page.contacts.length === 100 ? { afterId: page.contacts[99].id, asOf: page.asOf } : undefined;
      } while (cursor);
      const url = URL.createObjectURL(new Blob(['\ufeff', newsletterContactCsv(rows)], { type: 'text/csv;charset=utf-8' }));
      const link = document.createElement('a');
      link.href = url; link.download = 'newsletter-contacts.csv'; link.click();
      setTimeout(() => URL.revokeObjectURL(url), 1000);
    });
  }

  const form = forms.find((row) => row.id === formId);
  const sourceName = form ? [form.occasionTitle, form.title].join(' · ') : m.newsletterExternalSource();
  const closeContact = () => { setSelected(undefined); setEditing(undefined); setConfirmRemoval(false); };

  return <section className="panel newsletter-card newsletter-records">
    <header className="newsletter-record-header">
      <div><h2>{m.newsletterContacts()}</h2>
        {result && <p>{m.newsletterSubscriberCount({ count: displayCount(result.total) })}</p>}</div>
      <div className="newsletter-actions">
        {!formId && <>
          <button className="primary" disabled={busy || !result} onClick={() => setImporting(!importing)}>{m.newsletterImport()}</button>
          <button disabled={busy || !result} onClick={exportContacts}><MailIcon name="download" />{m.newsletterExport()}</button>
        </>}
        <button disabled={busy} onClick={() => setReload(reload + 1)}>{m.refresh()}</button>
      </div>
    </header>
    <div className="newsletter-record-filters">
      <label>{m.newsletterContactSearch()}<input type="search" value={search} maxLength={254}
        placeholder={formId ? m.newsletterSearchEmail() : m.newsletterSearchContact()} disabled={busy}
        onChange={(event) => { setResult(undefined); setError(undefined); setOffset(0); setSearch(event.target.value); }} /></label>
      <label>{m.newsletterContactSource()}<MailSelect label={m.newsletterContactSource()} disabled={busy} value={formId ?? ''}
        onChange={(value) => {
          setResult(undefined); setError(undefined); setOffset(0); setSearch(''); setImporting(false);
          setFormId(value ? Number(value) : undefined);
        }}
        options={[
          { value: '', label: m.newsletterExternalSource() },
          ...forms.map((row) => ({ value: row.id, label: `${row.occasionTitle} · ${row.title}` })),
        ]} /></label>
    </div>
    {error != null && <p className="error notice" role="alert">{newsletterError(error)}</p>}
    {importing && <form onSubmit={importContacts} className="newsletter-section"><fieldset disabled={busy} className="newsletter-fields">
      <label>{m.newsletterImportFile()}<input type="file" accept=".csv,.tsv,.txt,text/csv,text/tab-separated-values,text/plain"
        onChange={(event) => {
          const file = event.target.files?.[0];
          event.target.value = '';
          if (file) void run(async () => {
            if (file.size > 120000) throw new Error('oversize file');
            setAddresses(await file.text());
          });
        }} /></label>
      <label>{m.newsletterImportAddresses()}<textarea required maxLength={120000} rows={6} value={addresses} onChange={(event) => setAddresses(event.target.value)} /></label>
      <label>{m.newsletterConsentSource()}<input maxLength={200} value={source} onChange={(event) => setSource(event.target.value)} /></label>
      <label>{m.newsletterConsentDate()}<input type="datetime-local" value={consentDate} onChange={(event) => setConsentDate(event.target.value)} /></label>
      <label className="newsletter-check"><input required type="checkbox" checked={attested} onChange={(event) => setAttested(event.target.checked)} />
        <span>{m.newsletterConsentAttestation()}</span></label>
      <button className="primary" type="submit">{m.newsletterImport()}</button>
    </fieldset></form>}
    {result ? <><RecordTable title={m.newsletterContacts()} headings={[
      m.newsletterSubscriber(), ...(formId ? [] : [m.newsletterContactName()]), m.newsletterContactSource(), m.newsletterConsentDate(),
    ]}>
      {result.contacts.map((row) => <tr key={row.id}>
        <th scope="row"><button className="newsletter-row-link" aria-haspopup="dialog" disabled={busy}
          onClick={() => { setError(undefined); setSelected(row); }}>{row.email}</button></th>
        {!formId && <td>{[row.firstName, row.lastName].filter(Boolean).join(' ') || '—'}</td>}
        <td>{row.source || sourceName}</td><td>{date(row.consentedAt) || '—'}</td>
      </tr>)}
    </RecordTable>
    {result.total === 0 && <p className="newsletter-record-empty">{m.newsletterNoRecipients()}</p>}</> : !error && <p role="status">{m.loading()}</p>}
    <Pagination label={result?.contacts.length ? m.newsletterContactRange({
      first: displayCount(offset + 1), last: displayCount(offset + result.contacts.length),
      total: displayCount(result.total),
    }) : ''}
      previous={offset && !busy ? () => { setResult(undefined); setOffset(Math.max(0, offset - 100)); } : undefined}
      next={result && offset + 100 < result.total && !busy ? () => { setResult(undefined); setOffset(offset + 100); } : undefined} />
    {selected && <RecordDialog title={selected.email} close={closeContact}>
      {error != null && <p className="error notice" role="alert">{newsletterError(error)}</p>}
      <Badge state="subscribed" label={m.newsletterContactActive()} />
      <dl className="newsletter-record-data">
        {!formId && <div><dt>{m.newsletterContactName()}</dt><dd>{[selected.firstName, selected.lastName].filter(Boolean).join(' ') || '—'}</dd></div>}
        <div><dt>{m.newsletterContactSource()}</dt><dd>{sourceName}</dd></div>
        {selected.source && <div><dt>{m.newsletterConsentSource()}</dt><dd>{selected.source}</dd></div>}
        <div><dt>{m.newsletterConsentDate()}</dt><dd>{date(selected.consentedAt) || '—'}</dd></div>
      </dl>
      {!formId && !editing && <div className="newsletter-actions">
        <button disabled={busy} onClick={() => setEditing(selected)}>{m.newsletterEditContact()}</button>
        <button disabled={busy} onClick={() => setConfirmRemoval(true)}>{m.newsletterRemoveContact()}</button>
        {confirmRemoval && <NewsletterConfirmation title={m.newsletterRemoveContactQuestion()}
          description={m.newsletterRemoveContactConfirm({ address: selected.email })}
          action={m.newsletterRemoveContact()} onDismiss={() => setConfirmRemoval(false)}
          onConfirm={() => void run(async () => {
            await save({ removals: [selected.id] });
            if (result?.contacts.length === 1 && offset) setOffset(Math.max(0, offset - 100));
            closeContact();
          })} />}
      </div>}
      {editing && <form className="newsletter-section" onSubmit={(event) => {
        event.preventDefault();
        void run(async () => { await save({ updates: [{
          contactId: selected.id, firstName: editing.firstName || null, lastName: editing.lastName || null,
          previousFirstName: selected.firstName, previousLastName: selected.lastName,
        }] }); setSelected((current) => current?.id === editing.id ? editing : current); setEditing(undefined); });
      }}>
        <fieldset className="newsletter-fields" disabled={busy}>
          <div className="newsletter-pair">
            <label>{m.newsletterFirstName()}<input maxLength={100} value={editing.firstName ?? ''} onChange={(event) => setEditing({ ...editing, firstName: event.target.value })} /></label>
            <label>{m.newsletterLastName()}<input maxLength={100} value={editing.lastName ?? ''} onChange={(event) => setEditing({ ...editing, lastName: event.target.value })} /></label>
          </div>
          <div className="newsletter-actions"><button type="button" onClick={() => setEditing(undefined)}>{m.cancel()}</button>
            <button type="submit" className="primary">{m.newsletterUpdateContact()}</button></div>
        </fieldset>
      </form>}
    </RecordDialog>}
  </section>;
}
