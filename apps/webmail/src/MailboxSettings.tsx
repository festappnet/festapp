import { absenceDraft, absenceFields } from './absence';
import { AbsenceSettings } from './AbsencePanel';
import { useId, useState, type FormEvent } from 'react';
import { MailError, useNotice } from './notice';
import { m } from './paraglide/messages.js';
import type { MailApi, Mailbox, Rule } from './api';
import { SettingsNav } from './SettingsNav';
import { AppVersion } from './AppVersion';
import { SignatureSettings, type SignatureDraft } from './SignatureSettings';
import { signatureMarkup } from './markup';
import { SIGNATURE_HTML_BYTES } from './signature';
import type { MailImageSettings, RemoteImagePreference } from './mailImagePreferences';

export function MailboxSettings({ api, mailbox, change, imageSettings, openAbsence }: {
  openAbsence?: boolean; api: MailApi; mailbox: Mailbox; change: () => Promise<void>; imageSettings: MailImageSettings;
}) {
  const imagePreferenceLabel = useId();
  const [signature, setSignature] = useState<SignatureDraft>(() => ({
    text: mailbox.signature ?? '', html: mailbox.signatureHtml ?? null, photo: mailbox.signaturePhoto ?? null,
    custom: mailbox.signatureUseTemplate == null ? !!mailbox.signature || mailbox.signatureHtml != null : !mailbox.signatureUseTemplate,
  }));
  const [signatureChanged, setSignatureChanged] = useState(false);
  const [absence, setAbsence] = useState(() => absenceDraft(mailbox));
  const [notify, setNotify] = useState(mailbox.notify);
  const [unreadDigest, setUnreadDigest] = useState(mailbox.unreadDigest);
  const supportsExtendedPreview = typeof mailbox.extendedPreview === 'boolean';
  const [extendedPreview, setExtendedPreview] = useState(mailbox.extendedPreview ?? false);
  const [folders, setFolders] = useState((mailbox.folders ?? []).join(', '));
  const [labels, setLabels] = useState((mailbox.labels ?? []).join(', '));
  const [rules, setRules] = useState<Rule[]>(mailbox.rules ?? []);
  const [status, setStatus, reportStatus] = useNotice();
  const [busy, setBusy] = useState(false);
  const [selectedScope, setScope] = useState<'personal' | 'shared' | 'absence'>(openAbsence ? 'absence' : 'personal');
  const scope = mailbox.manage ? selectedScope : 'personal';
  const [dirty, setDirty] = useState({ personal: false, shared: false, absence: false });
  function markDirty() {
    setStatus();
    setDirty((previous) => ({ ...previous, [scope]: true }));
  }
  async function submit(event: FormEvent) {
    event.preventDefault();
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
        ...signatureFields(), notify,
        ...(typeof unreadDigest === 'boolean' && unreadDigest !== mailbox.unreadDigest ? { unreadDigest } : {}),
        ...(supportsExtendedPreview ? { extendedPreview } : {}),
      };
      await api.call('settings', { mailboxId: mailbox.id, ...fields });
      setDirty((previous) => ({ ...previous, [scope]: false }));
      if (scope === 'personal') setSignatureChanged(false);
      await change();
      setStatus(m.settingsSaved);
    } catch (reason) { reportStatus(reason); }
    finally { setBusy(false); }
  }
  return <form className="panel settings mailbox-settings" aria-label={m.mailboxSettings()} onSubmit={submit} onChange={markDirty}>
    <SettingsNav title={m.mailboxSettings()} context={mailbox.address}
      sections={mailbox.manage ? [['personal', m.personalMailboxSettings()], ['shared', m.sharedMailboxSettings()], ['absence', m.absenceTitle()]] : []}
      value={scope} disabled={busy} select={(next) => { setScope(next); setStatus(); }} />
    {scope === 'absence' ? <AbsenceSettings mailbox={mailbox} draft={absence} change={setAbsence} />
      : scope === 'personal' ? <section className="settings-content" aria-label={m.personalMailboxSettings()}>
      <p className="help">{m.myMailboxHelp()}</p>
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
    </section>}
    <AppVersion organization={mailbox.organization} />
    <footer>
      <output aria-live="polite">{status} {Object.entries(dirty).some(([key, changed]) => changed && key !== scope) && m.sectionDraft()}</output>
      <button type="submit" className="primary" disabled={busy}>{busy ? m.saving() : m.saveSettings()}</button>
    </footer>
  </form>;
}
