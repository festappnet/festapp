import { useEffect, useId, useRef, useState, type FormEvent } from 'react';
import type { Connection, MailApi, Mailbox } from './api';
import { confirmExportPasskey, confirmExportTotp, downloadMailExport, exportRpc, type ExportChallenge, type ExportJob } from './exportApi';
import { MailError, useNotice } from './notice';
import { getLocale } from './paraglide/runtime.js';
import { m } from './paraglide/messages.js';
import { offersPasskey } from './passkey';

type Confirmation = { purpose: 'create' | 'download'; info: ExportChallenge; job?: ExportJob };
const storageFolders = () => new Map([
  ['inbox', m.folderInbox()], ['sent', m.folderSent()], ['archive', m.folderArchive()], ['spam', m.folderSpam()], ['trash', m.folderTrash()],
]);

export function MailboxExport({ api, connection, mailbox }: { api: MailApi; connection: Connection; mailbox: Mailbox }) {
  const heading = useId();
  const title = useRef<HTMLHeadingElement>(null);
  const review = useRef<HTMLButtonElement>(null);
  const download = useRef<HTMLButtonElement>(null);
  const restoreFocus = useRef(false);
  const activeRequest = useRef<AbortController | null>(null);
  const [notice, setNotice, report] = useNotice();
  const [busy, setBusy] = useState(false);
  const [jobs, setJobs] = useState<ExportJob[]>([]);
  const [confirmation, setConfirmation] = useState<Confirmation>();
  const [passkey, setPasskey] = useState(false);
  const [totp, setTotp] = useState(false);
  const [code, setCode] = useState('');
  const [ready, setReady] = useState<string>();
  const [from, setFrom] = useState('');
  const [to, setTo] = useState('');
  const [customFolders, setCustomFolders] = useState<string[]>();
  const standard = storageFolders();
  const folderLabels = new Map([...standard, ...(customFolders ?? []).map(folder => [folder, folder] as const)]);
  const [folders, setFolders] = useState<string[]>([]);
  const parameters = { organization: mailbox.organization, mailboxId: mailbox.id };
  const labels = (selection: string[]) => selection.map(folder => folderLabels.get(folder) ?? folder).join(', ');
  const age = (value: string) => new Date(value).toLocaleString(getLocale());
  const day = (value: string) => new Date(value + 'T00:00:00Z').toLocaleDateString(getLocale(), { timeZone: 'UTC' });

  useEffect(() => {
    const poll = new AbortController();
    let timer: ReturnType<typeof setTimeout>;
    async function refresh() {
      try {
        const list = await exportRpc<ExportJob[]>(api, 'list', { organization: mailbox.organization, mailboxId: mailbox.id }, poll.signal);
        if (!poll.signal.aborted) setJobs(list);
      } catch (reason) { if (!poll.signal.aborted) report(reason); }
      if (!poll.signal.aborted) timer = setTimeout(() => void refresh(), 5000);
    }
    void exportRpc<string[]>(api, 'folders', { organization: mailbox.organization, mailboxId: mailbox.id }, poll.signal)
      .then(available => {
        if (poll.signal.aborted) return;
        const builtIn = storageFolders();
        setCustomFolders(available.filter(folder => !builtIn.has(folder)));
        setFolders(available.filter(folder => folder !== 'spam' && folder !== 'trash'));
      })
      .catch(reason => { if (!poll.signal.aborted) report(reason); });
    void refresh();
    return () => { poll.abort(); clearTimeout(timer); activeRequest.current?.abort(); };
  }, [api, mailbox.id, mailbox.organization]);

  useEffect(() => {
    if (confirmation) title.current?.focus();
    else if (ready) download.current?.focus();
    else if (restoreFocus.current) review.current?.focus();
    restoreFocus.current = false;
  }, [confirmation?.info.challenge, ready]);

  function cancelConfirmation() {
    activeRequest.current?.abort();
    activeRequest.current = null;
    if (confirmation) {
      void exportRpc(api, 'cancel_proof', { challenge: confirmation.info.challenge }).catch(() => undefined);
    }
    setBusy(false);
    setCode('');
    restoreFocus.current = true;
    setConfirmation(undefined);
    setNotice(m.mailExportCancelled);
  }

  async function run(action: (signal: AbortSignal) => Promise<void>) {
    if (activeRequest.current) return;
    const controller = new AbortController();
    activeRequest.current = controller;
    setBusy(true);
    setNotice();
    try { await action(controller.signal); }
    catch (reason) {
      if (!controller.signal.aborted) {
        if (reason instanceof DOMException && ['AbortError', 'NotAllowedError'].includes(reason.name)) setNotice(m.mailExportCancelled);
        else report(reason);
      }
    } finally {
      if (activeRequest.current === controller) {
        activeRequest.current = null;
        setBusy(false);
      }
    }
  }

  async function prompt(purpose: Confirmation['purpose'], signal: AbortSignal, job?: ExportJob) {
    setReady(undefined);
    const info = await exportRpc<ExportChallenge & { verified?: boolean }>(api,
      purpose === 'create' ? 'begin_create' : 'begin_download', { ...parameters,
        ...(job ? { exportId: job.id } : { scope: { folders, from: from || null, to: to || null } }) }, signal);
    if (info.verified && job) { setReady(job.id); return; }
    const [available, factors] = await Promise.all([
      offersPasskey(connection, info.accountOrganization), api.client === connection.client ? api.client.auth.mfa.listFactors() : null,
    ]);
    if (signal.aborted) return;
    setPasskey(available);
    setTotp(Boolean(factors?.data?.totp.some(factor => factor.status === 'verified')));
    setCode('');
    setConfirmation({ purpose, info, job });
  }

  async function confirm(method: 'passkey' | 'totp', signal: AbortSignal) {
    if (!confirmation) return;
    const { info, job } = confirmation;
    if (Date.parse(info.expiresAt) <= Date.now()) {
      setConfirmation(undefined);
      throw new MailError(m.mailExportFreshProof);
    }
    if (method === 'passkey') await confirmExportPasskey(api, connection, info, signal);
    else await confirmExportTotp(api, info, code, signal);
    if (signal.aborted) return;
    if (job) setReady(job.id);
    else {
      const created = await exportRpc<ExportJob>(api, 'create', { ...parameters, challenge: info.challenge }, signal);
      setJobs(previous => [created, ...previous.filter(item => item.id !== created.id)]);
    }
    setConfirmation(undefined);
    setCode('');
  }

  const stateLabel = {
    queued: m.mailExportPreparing, running: m.mailExportPreparing, ready: m.mailExportReady,
    partial: m.mailExportPartial, failed: m.mailExportFailed, expired: m.mailExportExpired,
  };
  const canCreate = folders.length > 0 && !jobs.some(job => ['queued', 'running'].includes(job.state));

  return <section className="settings-content mail-export" aria-labelledby={heading}>
    <h2 id={heading}>{m.mailExportTitle()}</h2>
    <p>{mailbox.address || mailbox.name}</p>
    <p className="help">{m.mailExportIntro()} <a href={getLocale() === 'cs' ? '/mail-export-cs.html' : '/mail-export-en.html'} target="_blank" rel="noreferrer">{m.mailExportHelp()}</a></p>
    {confirmation ? <div>
      <h3 ref={title} tabIndex={-1}>{m.mailExportConfirm()}</h3>
      <p>{mailbox.address || mailbox.name} · {m.mailExportCount({ count: confirmation.info.total })}</p>
      <p>{labels(confirmation.info.scope.folders)}</p>
      <p>{confirmation.info.scope.from && m.mailExportFrom() + ' ' + day(confirmation.info.scope.from)} {confirmation.info.scope.to && m.mailExportTo() + ' ' + day(confirmation.info.scope.to)}</p>
      {passkey && <button className="primary" type="button" disabled={busy} onClick={() => void run(signal => confirm('passkey', signal))}>{m.mailExportPasskey()}</button>}
      {totp && <form className="actions" onSubmit={(event: FormEvent) => { event.preventDefault(); void run(signal => confirm('totp', signal)); }}>
        <label>{m.verificationCode()}<input disabled={busy} value={code} onChange={(event) => setCode(event.target.value)} inputMode="numeric" autoComplete="one-time-code" pattern="[0-9]{6}" required /></label>
        <button type="submit" disabled={busy}>{m.verify()}</button>
      </form>}
      {!passkey && !totp && <p>{m.mailExportNoMethod()}</p>}
      <button type="button" onClick={cancelConfirmation}>{m.cancel()}</button>
    </div> : <form onSubmit={event => { event.preventDefault(); void run(signal => prompt('create', signal)); }}>
      <fieldset disabled={busy || !customFolders}><legend>{m.mailExportFolders()}</legend>
        {[...folderLabels].map(([folder, label]) => <label key={folder} className="check"><input type="checkbox" checked={folders.includes(folder)}
          onChange={event => setFolders(event.target.checked ? [...folders, folder] : folders.filter(item => item !== folder))} />{label}</label>)}
      </fieldset>
      <div className="actions">
        <label>{m.mailExportFrom()}<input disabled={busy} type="date" value={from} max={to || undefined} onChange={event => setFrom(event.target.value)} /></label>
        <label>{m.mailExportTo()}<input disabled={busy} type="date" value={to} min={from || undefined} onChange={event => setTo(event.target.value)} /></label>
      </div>
      <button ref={review} type="submit" disabled={busy || !canCreate}>{m.mailExportReview()}</button>
    </form>}
    <output role="status">{notice}</output>
    {!!jobs.length && <section aria-label={m.mailExportHistory()}>
      <h3>{m.mailExportHistory()}</h3>
      <ul className="settings-list">{jobs.map(job => {
        const downloadable = job.state === 'ready' || job.state === 'partial';
        return <li key={job.id}><div>
          <strong>{stateLabel[job.state]()}</strong> · <time dateTime={job.createdAt}>{age(job.createdAt)}</time>
          <p>{labels(job.scope.folders)}</p>
          {job.counts && <p>{m.mailExportSummary(job.counts)} {m.mailExportExceptions({ skipped: job.counts.skipped, missingAttachments: job.counts.missingAttachments })}</p>}
          {downloadable && <p>{m.mailExportAvailable({ time: age(job.expiresAt) })}</p>}
          {job.failure === 'too_large' && <p>{m.mailExportTooLarge()}</p>}
          {(downloadable || job.state === 'queued' || job.state === 'running') && <div className="actions">
            {downloadable && (ready === job.id
              ? <button ref={download} className="primary" type="button" disabled={busy || !!confirmation} onClick={() => void run(async signal => {
                setReady(undefined);
                await downloadMailExport(api, mailbox, job.id, signal);
              })}>{m.mailExportDownload()}</button>
              : <button type="button" disabled={busy || !!confirmation} onClick={() => void run(signal => prompt('download', signal, job))}>{m.mailExportPrepareDownload()}</button>)}
            <button type="button" disabled={busy || !!confirmation} onClick={() => void run(async signal => {
              await exportRpc(api, 'cancel', { ...parameters, exportId: job.id }, signal);
              setJobs(previous => previous.map(item => item.id === job.id ? { ...item, state: 'expired' } : item));
              if (ready === job.id) setReady(undefined);
            })}>{m.mailExportDiscard()}</button>
          </div>}
        </div></li>;
      })}</ul>
    </section>}
  </section>;
}
