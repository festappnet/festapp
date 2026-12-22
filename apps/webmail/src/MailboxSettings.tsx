import { absenceDraft, absenceFields } from './absence';
import { AbsenceSettings } from './AbsencePanel';
import { useEffect, useId, useRef, useState, type FormEvent } from 'react';
import { MailError, useNotice } from './notice';
import { m } from './paraglide/messages.js';
import { defaultSender, type Connection, type MailApi, type Mailbox, type ReplySenderMode, type Rule } from './api';
import { MailboxAliases } from './MailboxAliases';
import { MailboxExport } from './MailboxExport';
import { exportRpc } from './exportApi';
import type { MailboxSettingsSection } from './mailRoute';
import { SettingsNav } from './SettingsNav';
import { AppVersion } from './AppVersion';
import { SignatureSettings, type SignatureDraft } from './SignatureSettings';
import { signatureMarkup } from './markup';
import { SIGNATURE_HTML_BYTES } from './signature';
import type { MailImageSettings, RemoteImagePreference } from './mailImagePreferences';

export function MailboxSettings({ conversations, changeReadingMode, api, connection, mailbox, change, imageSettings, section, selectSection }: {
  conversations: boolean; changeReadingMode: (next: boolean) => void;
  section: MailboxSettingsSection; selectSection: (section: MailboxSettingsSection) => void; connection: Connection; api: MailApi; mailbox: Mailbox; change: () => Promise<void>; imageSettings: MailImageSettings;
}) {
  const readingModeLabel = useId();
  const imagePreferenceLabel = useId();
  const scrollArea = useRef<HTMLDivElement>(null);
  const [signature, setSignature] = useState<SignatureDraft>(() => ({
    text: mailbox.signature ?? '', html: mailbox.signatureHtml ?? null, photo: mailbox.signaturePhoto ?? null,
    custom: mailbox.signatureUseTemplate == null ? !!mailbox.signature || mailbox.signatureHtml != null : !mailbox.signatureUseTemplate,
  }));
  const [senderChoice, setSenderChoice] = useState<string>();
  const [replyChoice, setReplyChoice] = useState<ReplySenderMode>();
  const sender = senderChoice ?? defaultSender(mailbox);
  const replyMode = replyChoice ?? mailbox.replySenderMode ?? 'default';
  const [signatureChanged, setSignatureChanged] = useState(false);
  const [absence, setAbsence] = useState(() => absenceDraft(mailbox));
  const [notifyChoice, setNotify] = useState<boolean>();
  const [digestChoice, setUnreadDigest] = useState<boolean>();
  const [previewChoice, setExtendedPreview] = useState<boolean>();
  const notify = notifyChoice ?? mailbox.notify;
  const unreadDigest = digestChoice ?? mailbox.unreadDigest;
  const supportsExtendedPreview = typeof mailbox.extendedPreview === 'boolean';
  const extendedPreview = previewChoice ?? mailbox.extendedPreview ?? false;
  const [folders, setFolders] = useState((mailbox.folders ?? []).join(', '));
  const [labels, setLabels] = useState((mailbox.labels ?? []).join(', '));
  const [rules, setRules] = useState<Rule[]>(mailbox.rules ?? []);
  const [status, setStatus, reportStatus] = useNotice();
  const [busy, setBusy] = useState(false);
  const aliasesAvailable = mailbox.manage && mailbox.aliasLimit !== undefined && Array.isArray(mailbox.aliasDomains);
  const scope = section === 'aliases' || section === 'export' || mailbox.manage ? section : 'personal';
  const [exportAllowed, setExportAllowed] = useState<boolean>();
  useEffect(() => {
    scrollArea.current?.scrollTo(0, 0);
  }, [scope]);
  useEffect(() => {
    if (scope !== 'export') return;
    const controller = new AbortController();
    setExportAllowed(undefined);
    void exportRpc<boolean>(api, 'available', { organization: mailbox.organization, mailboxId: mailbox.id }, controller.signal)
      .then(allowed => { if (!controller.signal.aborted) setExportAllowed(allowed); })
      .catch(reason => { if (!controller.signal.aborted) reportStatus(reason); });
    return () => controller.abort();
  }, [api, mailbox.organization, mailbox.id, scope]);
  const [dirty, setDirty] = useState({ personal: false, shared: false, absence: false });
  function markDirty() {
    setStatus();
    if (scope !== 'export' && scope !== 'aliases') setDirty((previous) => ({ ...previous, [scope]: true }));
  }
  async function submit(event: FormEvent) {
    event.preventDefault();
    if (scope === 'export' || scope === 'aliases') return;
    setBusy(true);
    setStatus();
    try {
      const names = (value: string) => value.split(',').map((item) => item.trim()).filter(Boolean);
      // Never rewrite another manager's shared settings when saving a personal preference.
      const signatureFields = () => {
        if (!signatureChanged) return {};
        const html = signature.html === null ? null : signatureMarkup(signature.html);
        if (html !== null && new TextEncoder().encode(html).length > SIGNATURE_HTML_BYTES) throw new MailError(m.signatureTooLarge);
        return { signature: signature.text, signatureHtml: html, signaturePhoto: signature.photo, signatureUseTemplate: !signature.custom };
      };
      const fields = scope === 'absence' ? absenceFields(absence, mailbox) : scope === 'shared' ? {
        folders: names(folders), labels: names(labels),
        rules: rules.filter((rule) => rule.contains.trim() && (rule.folder || rule.label)),
      } : {
        ...signatureFields(),
        ...(notify !== mailbox.notify ? { notify } : {}),
        ...(senderChoice !== undefined && senderChoice !== mailbox.preferredSender ? { preferredSender: senderChoice } : {}),
        ...(replyChoice !== undefined && replyChoice !== (mailbox.replySenderMode ?? 'default') ? { replySenderMode: replyChoice } : {}),
        ...(typeof unreadDigest === 'boolean' && unreadDigest !== mailbox.unreadDigest ? { unreadDigest } : {}),
        ...(supportsExtendedPreview && extendedPreview !== mailbox.extendedPreview ? { extendedPreview } : {}),
      };
      await api.call('settings', { mailboxId: mailbox.id, ...fields });
      setDirty((previous) => ({ ...previous, [scope]: false }));
      await change();
      if (scope === 'personal') {
        setSignatureChanged(false);
        setSenderChoice(undefined);
        setReplyChoice(undefined);
        setNotify(undefined);
        setUnreadDigest(undefined);
        setExtendedPreview(undefined);
      }
      setStatus(m.settingsSaved);
    } catch (reason) { reportStatus(reason); }
    finally { setBusy(false); }
  }
  const sections: [MailboxSettingsSection, string][] = [['personal', m.personalMailboxSettings()]];
  if (aliasesAvailable) sections.push(['aliases', m.aliases()]);
  if (mailbox.manage) sections.push(['shared', m.sharedMailboxSettings()], ['absence', m.absenceTitle()]);
  sections.push(['export', m.mailExportTitle()]);
  function openSection(next: MailboxSettingsSection) {
    selectSection(next);
    setStatus();
  }
  const navigation = <SettingsNav title={m.mailboxSettings()} context={mailbox.address}
    sections={sections} value={scope} disabled={busy} select={openSection} />;
  if (scope === 'aliases') return <div className="panel settings mailbox-settings">
    {navigation}
    {aliasesAvailable ? <MailboxAliases api={api} mailbox={mailbox} change={change} />
      : <section className="settings-content">
        <h2>{m.aliases()}</h2>
        <p>{mailbox.manage ? m.aliasManagementUnavailable() : m.aliasManagementAccessRequired()}</p>
      </section>}
  </div>;
  if (scope === 'export') return <div className="panel settings mailbox-settings">
    {navigation}
    {exportAllowed ? <MailboxExport api={api} connection={connection} mailbox={mailbox} />
      : <section className="settings-content" aria-label={m.mailExportTitle()}>
        <h2>{m.mailExportTitle()}</h2>
        <p role="status">{status || (exportAllowed === false ? m.mailExportAccessRequired() : m.verifying())}</p>
      </section>}

  </div>;

  const fields = scope === 'absence' ? <AbsenceSettings mailbox={mailbox} draft={absence} change={setAbsence} />
      : scope === 'personal' ? <section className="settings-content" aria-label={m.personalMailboxSettings()}>
      <p className="help">{m.myMailboxHelp()}</p>
      <fieldset disabled={busy}><legend>{m.sendingSettings()}</legend>
        {mailbox.sendAs.length === 0 ? <p>{m.noSendingAddresses()}</p> : <>
          {mailbox.sendAs.length === 1 && mailbox.sendAs.includes(sender)
            ? <p className="mail-address"><strong>{m.defaultSenderAddress()}</strong> {sender}</p>
            : <label>{m.defaultSenderAddress()}
              <select value={sender} onChange={(event) => setSenderChoice(event.currentTarget.value)}>
                {!mailbox.sendAs.includes(sender) && <option value={sender} disabled>{m.senderUnavailable()}</option>}
                {mailbox.sendAs.map((email) => <option key={email}>{email}</option>)}
              </select>
            </label>}
          <fieldset><legend>{m.replySenderLabel()}</legend>
            <label className="check"><input type="radio" name="reply-sender" value="default"
              checked={replyMode === 'default'} onChange={() => setReplyChoice('default')} />{m.replyUseDefault()}</label>
            <label className="check"><input type="radio" name="reply-sender" value="delivered"
              checked={replyMode === 'delivered'} onChange={() => setReplyChoice('delivered')} />{m.replyUseDelivered()}</label>
          </fieldset>
          <p className="help">{m.sendingSettingsHelp()}</p>
        </>}
        {aliasesAvailable && <button type="button" onClick={() => openSection('aliases')}>{m.manageMailboxAliases()}</button>}
      </fieldset>
      <label><span id={readingModeLabel}>{m.readingMode()}</span>
        <select aria-labelledby={readingModeLabel} value={conversations ? 'conversations' : 'messages'} onChange={(event) => {
          event.stopPropagation();
          changeReadingMode(event.currentTarget.value === 'conversations');
        }}>
          <option value="conversations">{m.conversationMode()}</option>
          <option value="messages">{m.singleMessageMode()}</option>
        </select>
      </label>
      <p className="help">{m.readingModeScope()}</p>

      <fieldset><legend>{m.remoteImages()}</legend>
        <label><span id={imagePreferenceLabel}>{m.remoteImageLoading()}</span>
          <select aria-labelledby={imagePreferenceLabel} value={imageSettings.preference} onChange={(event) => {
            event.stopPropagation();
            imageSettings.change(event.currentTarget.value as RemoteImagePreference);
          }}>
            <option value="ask">{m.askBeforeLoadingImages()}</option>
            <option value="always">{m.alwaysLoadImages()}</option>
            <option value="never">{m.neverLoadImages()}</option>
          </select>
        </label>
        <p className="help">{m.remoteImagePreferenceScope()} {m.remoteImagePrivacy()}</p>
      </fieldset>
      <SignatureSettings mailbox={mailbox} value={signature} change={(patch) => {
        setSignature((current) => ({ ...current, ...patch }));
        setSignatureChanged(true);
        markDirty();
      }} />
      <fieldset><legend>{m.mailAlertPreferences()}</legend>
      <label className="check"><input type="checkbox" checked={notify} onChange={(event) => setNotify(event.target.checked)} />{m.notifications()}</label>
      {supportsExtendedPreview && <label className="check"><input type="checkbox" checked={extendedPreview} disabled={!notify}
        onChange={(event) => setExtendedPreview(event.target.checked)} />{m.extendedNotificationPreview()}</label>}
      </fieldset>
      {typeof unreadDigest === 'boolean' && <fieldset><legend>{m.mailDigest()}</legend>
        <label className="check"><input type="checkbox" checked={unreadDigest}
          onChange={(event) => setUnreadDigest(event.target.checked)} />{m.unreadDigest()}</label>
      </fieldset>}
    </section> : <section className="settings-content" aria-label={m.sharedMailboxSettings()}>
      <p className="help">{m.sharedMailboxHelp()}</p>
      <h2>{m.mailFolderLabels()}</h2>
      <div className="mailbox-folders">
        <label>{m.customFolders()}<input value={folders} onChange={(event) => setFolders(event.target.value)} /></label>
        <label>{m.labels()}<input value={labels} onChange={(event) => setLabels(event.target.value)} /></label>
      </div>
      <fieldset><legend>{m.rules()}</legend>{rules.map((rule, index) => {
        const changeRule = (replacement: Partial<Rule>) => setRules(rules.map((item, at) => at === index ? { ...item, ...replacement } : item));
        return <div key={index} className="rule"><label>{m.field()}<select value={rule.field} onChange={(event) => changeRule({ field: event.target.value as Rule['field'] })}><option value="from">{m.from()}</option><option value="subject">{m.subject()}</option></select></label>
          <label>{m.contains()}<input value={rule.contains} onChange={(event) => changeRule({ contains: event.target.value })} /></label>
          <label>{m.moveTo()}<input value={rule.folder ?? ''} onChange={(event) => changeRule({ folder: event.target.value })} /></label>
          <label>{m.addLabel()}<input value={rule.label ?? ''} onChange={(event) => changeRule({ label: event.target.value })} /></label>
          <button type="button" onClick={() => { markDirty(); setRules(rules.filter((_, at) => at !== index)); }}>{m.removeRule()}</button></div>;
      })}<button type="button" onClick={() => { markDirty(); setRules([...rules, { field: 'from', contains: '' }]); }}>{m.addRule()}</button></fieldset>
    </section>;

  return <form className="panel settings mailbox-settings" aria-label={m.mailboxSettings()} onSubmit={submit} onChange={markDirty}>
    <div className="mailbox-settings-scroll" ref={scrollArea}>
      {navigation}
      {fields}
      <AppVersion organization={mailbox.organization} />
    </div>
    <footer>
      <output aria-live="polite">{status} {Object.entries(dirty).some(([key, changed]) => changed && key !== scope) && m.sectionDraft()}</output>
      <button type="submit" className="primary" disabled={busy}>{busy ? m.saving() : m.saveSettings()}</button>
    </footer>
  </form>;
}
