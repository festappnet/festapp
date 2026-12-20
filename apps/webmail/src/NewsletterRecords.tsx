import { importNewsletterContacts, newsletterContactCsv, type NewsletterContactInput } from './newsletterContactsCsv';
import { useEffect, useRef, useState, type FormEvent } from 'react';
import { newsletterCommand, newsletterError, type Campaign } from './newsletterApi';
import type { MailApi } from './api';
import { m } from './paraglide/messages.js';
import { getLocale } from './paraglide/runtime.js';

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
  delivery: m.deliveryDelivered, send: m.deliverySent,
  materialized: m.newsletterCompleted,
};

export function newsletterState(value: string) { return states[value]?.() ?? value; }

function date(value: string | null | undefined) {
  if (!value) return '';
  const time = new Date(value);
  return Number.isNaN(time.valueOf()) ? '' : new Intl.DateTimeFormat(getLocale(), { dateStyle: 'medium', timeStyle: 'short' }).format(time);
}

type DeliveryRow = { id: string; recipient: string | null; state: string; state_at: string; opened_at?: string; clicked_at?: string };
type DeliveryPage = { rows: DeliveryRow[]; next: string | null };
type DeliveryDetail = {
  attempts: { id: string; state: string; at: string; error?: string }[];
  events: { type: string; at: string }[];
};

export function NewsletterDelivery({ api, unit, campaign, busy, stop }: {
  api: MailApi; unit: number; campaign: Campaign; busy: boolean; stop: () => void;
}) {
  const [status, setStatus] = useState(campaign);
  const [page, setPage] = useState<DeliveryPage>();
  const [cursor, setCursor] = useState<string[]>([]);
  const [search, setSearch] = useState('');
  const [filter, setFilter] = useState('');
  const [updated, setUpdated] = useState(0);
  const [detail, setDetail] = useState<{ row: DeliveryRow; data: DeliveryDetail }>();
  const [selected, setSelected] = useState<DeliveryRow>();
  const [error, setError] = useState<unknown>();
  const afterId = cursor.at(-1);
  const campaignId = campaign.id;

  useEffect(() => { setStatus(campaign); }, [campaign]);
  useEffect(() => {
    const controller = new AbortController();
    setError(undefined);
    async function refresh() {
      if (document.hidden) return;
      try {
        const [result, summary] = await Promise.all([
          newsletterCommand<DeliveryPage>(api, unit, 'deliveryPage', { campaignId, afterId, search, state: filter || undefined }, controller.signal),
          newsletterCommand<Campaign>(api, unit, 'status', { campaignId }, controller.signal),
        ]);
        if (!controller.signal.aborted) { setPage(result); setStatus(summary); setError(undefined); }
      } catch (reason) { if (!controller.signal.aborted) setError(reason); }
    }
    void refresh();
    const timer = setInterval(() => { void refresh(); }, 15000);
    return () => { controller.abort(); clearInterval(timer); };
  }, [api, unit, campaignId, afterId, search, filter, updated, campaign.state]);
  useEffect(() => {
    if (!selected) return;
    const controller = new AbortController();
    void newsletterCommand<DeliveryDetail>(api, unit, 'deliveryDetail', {
      campaignId, recipientId: selected.id,
    }, controller.signal).then((data) => {
      if (!controller.signal.aborted) setDetail({ row: selected, data });
    }).catch((reason) => { if (!controller.signal.aborted) setError(reason); });
    return () => controller.abort();
  }, [selected, campaignId, api, unit]);

  return <section className="panel newsletter-card">
    <h2>{status.title}</h2><p>{newsletterState(status.state)}</p>
    <div className="newsletter-actions">
      <button onClick={() => setUpdated(updated + 1)}>{m.refresh()}</button>
      {status.canStop && <button disabled={busy} onClick={stop}>{m.newsletterStop()}</button>}
    </div>
    <h3>{m.newsletterDelivery()}</h3>
    <dl className="newsletter-counts">{Object.entries(status.counts).map(([state, total]) => <div key={state}><dd>{total}</dd><dt>{newsletterState(state)}</dt></div>)}</dl>
    <div className="newsletter-pair">
      <label>{m.newsletterSearchRecipients()}<input type="search" maxLength={254} value={search}
        onChange={(event) => { setPage(undefined); setCursor([]); setSearch(event.target.value); }} /></label>
      <label>{m.newsletterDeliveryState()}<select value={filter}
        onChange={(event) => { setPage(undefined); setCursor([]); setFilter(event.target.value); }}>
        <option value="">{m.newsletterAllStates()}</option>
        {[...new Set([...Object.keys(status.counts), 'open', 'click'])].map((state) => <option value={state} key={state}>{
          state === 'open' ? m.newsletterOpened() : state === 'click' ? m.newsletterClicked() : newsletterState(state)
        }</option>)}
      </select></label>
    </div>
    {error != null && <p className="error notice" role="alert">{newsletterError(error)}</p>}
    {page ? <ul className="newsletter-rows">{page.rows.map((row) => <li key={row.id}><button onClick={() => { setDetail(undefined); setSelected(row); }}>
      <span>{row.recipient ?? m.newsletterAddressUnavailable()}</span><strong>{newsletterState(row.state)}</strong><small>{date(row.state_at)}</small>
    </button></li>)}</ul> : !error && <p role="status">{m.loading()}</p>}
    {page?.rows.length === 0 && <p>{m.newsletterNoRecipients()}</p>}
    <div className="newsletter-actions">
      <button disabled={!cursor.length} onClick={() => { setPage(undefined); setCursor(cursor.slice(0, -1)); }}>{m.previous()}</button>
      <button disabled={!page?.next} onClick={() => { setCursor([...cursor, page!.next!]); setPage(undefined); }}>{m.next()}</button>
    </div>
    {selected && <section className="newsletter-section">
      <div className="newsletter-actions"><h3>{selected.recipient ?? m.newsletterAddressUnavailable()}</h3>
        <button onClick={() => { setSelected(undefined); setDetail(undefined); }}>{m.close()}</button></div>
      {selected.opened_at && <p>{m.newsletterOpened()} · {date(selected.opened_at)}</p>}
      {selected.clicked_at && <p>{m.newsletterClicked()} · {date(selected.clicked_at)}</p>}
      {detail ? <>
        <h4>{m.newsletterAttempts()}</h4>
        <ul>{detail.data.attempts.map((row) => <li key={row.id}>
          {newsletterState(row.state)} · {date(row.at)}{row.error ? ' · ' + row.error : ''}
        </li>)}</ul>
        <h4>{m.newsletterEvents()}</h4>
        <ul>{detail.data.events.map((row, index) => <li key={index}>{newsletterState(row.type)} · {date(row.at)}</li>)}</ul>
      </> : !error && <p role="status">{m.loading()}</p>}
    </section>}
  </section>;
}

type Contact = { id: string; email: string; firstName: string | null; lastName: string | null; source: string; consentedAt: string };
type ContactList = { contacts: Contact[]; total: number; organizerRevision: number };
export function NewsletterContacts({ api, unit, changed }: {
  api: MailApi; unit: number; changed: () => Promise<unknown>;
}) {
  const [result, setResult] = useState<ContactList>();
  const [search, setSearch] = useState('');
  const [offset, setOffset] = useState(0);
  const [reload, setReload] = useState(0);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<unknown>();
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
      void newsletterCommand<ContactList>(api, unit, 'contacts', { search, offset }, controller.signal).then((rows) => {
        if (!controller.signal.aborted) { setResult(rows); setError(undefined); }
      }).catch((reason) => { if (!controller.signal.aborted) setError(reason); });
    }, search ? 180 : 0);
    return () => { clearTimeout(timer); controller.abort(); };
  }, [api, unit, search, offset, reload]);

  async function run(task: () => Promise<void>) {
    if (inFlight.current) return;
    inFlight.current = true;
    setBusy(true);
    setError(undefined);
    try { await task(); } catch (reason) { setError(reason); }
    finally { setBusy(false); inFlight.current = false; }
  }

  async function save(data: { contacts?: NewsletterContactInput[]; updates?: object[]; removals?: string[] }) {
    if (!result) return;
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
    if (!result) return;
    void run(async () => {
      const rows: Contact[] = [];
      let cursor: { afterId: string; asOf: string } | undefined;
      do {
        const page = await newsletterCommand<{ contacts: Contact[]; asOf: string }>(api, unit, 'exportContacts', {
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

  return <section className="panel newsletter-card">
    <h2>{m.newsletterContacts()}</h2>
    <div className="newsletter-actions">
      <button className="primary" disabled={busy || !result} onClick={() => setImporting(!importing)}>{m.newsletterImport()}</button>
      <button disabled={busy || !result} onClick={exportContacts}>{m.newsletterExport()}</button>
      <button disabled={busy} onClick={() => setReload(reload + 1)}>{m.refresh()}</button>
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
    <label>{m.newsletterSearchRecipients()}<input type="search" value={search} maxLength={254}
      onChange={(event) => { setResult(undefined); setOffset(0); setSearch(event.target.value); }} /></label>
    {result ? <ul className="newsletter-rows">{result.contacts.map((row) => <li key={row.id}>
      <div className="newsletter-contact">
        <div><strong>{row.email}</strong><p>{[row.firstName, row.lastName].filter(Boolean).join(' ')}</p><small>{row.source} · {date(row.consentedAt)}</small></div>
        <div className="newsletter-actions">
          <button disabled={busy} onClick={() => setEditing(row)}>{m.newsletterEditContact()}</button>
          <button disabled={busy} onClick={() => {
            if (window.confirm(m.newsletterRemoveContactConfirm({ address: row.email }))) void run(async () => {
              await save({ removals: [row.id] }); if (result.contacts.length === 1 && offset) setOffset(Math.max(0, offset - 100));
            });
          }}>{m.newsletterRemoveContact()}</button>
        </div>
      </div>
      {editing?.id === row.id && <form className="newsletter-section" onSubmit={(event) => {
        event.preventDefault();
        void run(async () => { await save({ updates: [{
          contactId: row.id, firstName: editing.firstName || null, lastName: editing.lastName || null,
          previousFirstName: row.firstName, previousLastName: row.lastName,
        }] }); setEditing(undefined); });
      }}>
        <fieldset className="newsletter-fields" disabled={busy}>
          <div className="newsletter-pair">
            <label>{m.newsletterFirstName()}<input maxLength={100} value={editing.firstName ?? ''} onChange={(event) => setEditing({ ...editing, firstName: event.target.value })} /></label>
            <label>{m.newsletterLastName()}<input maxLength={100} value={editing.lastName ?? ''} onChange={(event) => setEditing({ ...editing, lastName: event.target.value })} /></label>
          </div>
          <div className="newsletter-actions"><button type="button" onClick={() => setEditing(undefined)}>{m.cancel()}</button>
            <button type="submit" className="primary">{m.newsletterSave()}</button></div>
        </fieldset>
      </form>}
    </li>)}</ul> : !error && <p role="status">{m.loading()}</p>}
    {result?.total === 0 && <p>{m.newsletterNoRecipients()}</p>}
    <div className="newsletter-actions">
      <button disabled={!offset || busy} onClick={() => { setResult(undefined); setOffset(Math.max(0, offset - 100)); }}>{m.previous()}</button>
      <button disabled={!result || offset + 100 >= result.total || busy} onClick={() => { setResult(undefined); setOffset(offset + 100); }}>{m.next()}</button>
    </div>
  </section>;
}
