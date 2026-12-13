import { MailError, useNotice } from './notice';
import { m } from './paraglide/messages.js';
import { Image } from '@tiptap/extension-image';
import { EditorContent, useEditor } from '@tiptap/react';
import StarterKit from '@tiptap/starter-kit';
import { useEffect, useId, useLayoutEffect, useRef, useState, type FormEvent } from 'react';
import { MAX_ATTACHMENT_BYTES, MAX_ATTACHMENTS, type MailApi, type Mailbox, type Message } from './api';
import { asDataUrl, composedMarkup, mailMarkup, textMarkup } from './markup';
import { RecipientInput } from './RecipientInput';
import type { DraftMode, OpenDraftMode } from './draftWindows';
import { parseRecipients, recipientFields, recipientIssue, validRecipient, type RecipientField, type RecipientIssue } from './recipients';

const LocalImage = Image.extend({
  addAttributes() {
    return { ...this.parent?.(), attachmentId: {
      default: null,
      parseHTML: (element: HTMLElement) => element.getAttribute('data-attachment-id'),
      renderHTML: (attributes: { attachmentId?: string }) => attributes.attachmentId ? { 'data-attachment-id': attributes.attachmentId } : {},
    } };
  },
});

type Conflict = { conflict: true; current: Message | null };
type Props = {
  api: MailApi; mailbox: Mailbox; initial: Message; userId: string; close: () => void;
  mode: DraftMode; restoreMode: OpenDraftMode; modal: boolean; visible: boolean; modeChanged: (mode: DraftMode) => void;
  dockSide: 'left' | 'right'; moveDock: () => void;
};
const recoveryEpochs = new Map<string, number>();
const noRecipientQueries = { to: '', cc: '', bcc: '' };

export function recoveryKey(userId: string, mailboxId: string, id: string) {
  return `festapp-mail/recovery/${userId}/${mailboxId}/${id}`;
}

function readRecovery(key: string) {
  try { return JSON.parse(localStorage.getItem(key) || 'null') as Message | null; }
  catch { return null; }
}

export function recoveries(userId: string, mailboxId: string) {
  const prefix = recoveryKey(userId, mailboxId, '');
  return Object.keys(localStorage).filter((key) => key.startsWith(prefix)).map(readRecovery)
    .filter((message): message is Message => Boolean(message?.id && message.mailboxId === mailboxId));
}

export function clearRecoveries(userId: string) {
  recoveryEpochs.set(userId, (recoveryEpochs.get(userId) ?? 0) + 1);
  const prefix = `festapp-mail/recovery/${userId}/`;
  for (const key of Object.keys(localStorage)) if (key.startsWith(prefix)) localStorage.removeItem(key);
}

export function Composer({ api, mailbox, initial, userId, close, mode, restoreMode, modal, visible, modeChanged, dockSide, moveDock }: Props) {
  const key = recoveryKey(userId, mailbox.id, initial.id);
  const [restored] = useState(() => readRecovery(key));
  const [draft, setDraft] = useState(restored ?? initial);
  const latest = useRef(draft);
  const revision = useRef(draft.revision);
  const [status, setStatus] = useNotice(restored ? m.restored : undefined);
  const [error, setError, reportError] = useNotice();
  const [conflict, setConflict] = useState<Message | null>(null);
  const [missingDraft, setMissingDraft] = useState(false);
  const [uploading, setUploading] = useState(false);
  const [sending, setSending] = useState(false);
  const [closing, setClosing] = useState(false);
  const [scheduled, setScheduled] = useState('');
  const [recipientQueries, setRecipientQueries] = useState(noRecipientQueries);
  const currentQueries = useRef(noRecipientQueries);
  const [recipientIssues, setRecipientIssues] = useState<Partial<Record<RecipientField, RecipientIssue>>>({});
  const recipientInputs = useRef<Partial<Record<RecipientField, HTMLInputElement | null>>>({});
  const [extraRecipients, setExtraRecipients] = useState(Boolean(draft.cc.length || draft.bcc.length));
  const pending = useRef<Promise<void> | null>(null);
  const dirty = useRef(Boolean(restored));
  const uploadAction = useRef<(files: File[], inline: boolean) => Promise<void>>(async () => {});
  const imagePreviews = useRef(new Map<string, string>());
  const fileInput = useRef<HTMLInputElement>(null);
  const imageInput = useRef<HTMLInputElement>(null);
  const headingId = useId();
  const bodyId = useId();
  const heading = useRef<HTMLHeadingElement>(null);
  const restore = useRef<HTMLButtonElement>(null);
  const lastBodyFocus = useRef<HTMLElement | null>(null);
  const minimized = mode === 'minimized';
  const title = draft.subject || m.newMessage();
  const canSendFrom = mailbox.sendAs.includes(draft.from);
  const mounted = useRef(false);
  const [recoveryEpoch] = useState(() => recoveryEpochs.get(userId) ?? 0);

  useLayoutEffect(() => {
    mounted.current = true;
    return () => { mounted.current = false; };
  }, []);

  function isActive() {
    return mounted.current && (recoveryEpochs.get(userId) ?? 0) === recoveryEpoch;
  }

  useLayoutEffect(() => {
    if (!visible || minimized) return;
    const previous = lastBodyFocus.current;
    const target = previous?.isConnected && !previous.matches(':disabled') ? previous :
      initial.subject || initial.text ? heading.current : recipientInputs.current.to;
    target?.focus({ preventScroll: true });
  }, [visible, minimized, modal, initial.subject, initial.text]);

  function update(partial: Partial<Message>) {
    if (!isActive()) return;
    const next = { ...latest.current, ...partial, revision: revision.current };
    latest.current = next;
    dirty.current = true;
    try { localStorage.setItem(key, JSON.stringify(next)); }
    catch { setError(m.backupFailed); }
    setDraft(next);
    setStatus(m.pendingSave);
  }

  function changeRecipientQuery(field: RecipientField, text: string) {
    const next = { ...currentQueries.current, [field]: text };
    currentQueries.current = next;
    setRecipientQueries(next);
    setRecipientIssues((current) => current[field] ? { ...current, [field]: undefined } : current);
  }

  function addRecipients(field: RecipientField, text: string) {
    if (!isActive()) return false;
    const addresses = parseRecipients(text);
    const issue = addresses ? recipientIssue(recipientFields.flatMap((item) => latest.current[item]), addresses) : 'invalid';
    if (!addresses || issue) {
      setRecipientIssues((current) => ({ ...current, [field]: issue }));
      return false;
    }
    changeRecipientQuery(field, '');
    update({ [field]: [...latest.current[field], ...addresses] });
    return true;
  }

  function finishRecipientQueries() {
    for (const field of recipientFields) {
      const current = currentQueries.current[field];
      if (current.trim() && !addRecipients(field, current)) {
        if (minimized) modeChanged(restoreMode);
        requestAnimationFrame(() => recipientInputs.current[field]?.focus());
        return false;
      }
    }
    return true;
  }

  function recipientEditor(field: RecipientField, label: string) {
    return <RecipientInput key={field} label={label} value={draft[field]} query={recipientQueries[field]}
      api={api} mailboxId={mailbox.id} recipients={recipientFields.flatMap((item) => draft[item])} issue={recipientIssues[field]}
      bindInput={(element) => { recipientInputs.current[field] = element; }} commit={(text) => addRecipients(field, text)}
      changeQuery={(text) => changeRecipientQuery(field, text)}
      remove={(index) => update({ [field]: latest.current[field].filter((_, item) => item !== index) })} />;
  }

  const editor = useEditor({
    immediatelyRender: false,
    extensions: [StarterKit.configure({ link: { openOnClick: false } }), LocalImage.configure({ allowBase64: true })],
    content: draft.html ? mailMarkup(draft.html, new Map(), false) : textMarkup(draft.text),
    editorProps: {
      attributes: { 'aria-label': m.messageBody() },
      handlePaste(_view, event) {
        const images = Array.from(event.clipboardData?.files ?? []).filter((file) => file.type.startsWith('image/'));
        if (!images.length) return false;
        void uploadAction.current(images, true);
        return true;
      },
      handleDrop(_view, event) {
        const files = Array.from(event.dataTransfer?.files ?? []);
        if (!files.length) return false;
        event.preventDefault();
        event.stopPropagation();
        void uploadAction.current(files, files.every((file) => file.type.startsWith('image/')));
        return true;
      },
    },
    onUpdate({ editor: body }) {
      update({ html: composedMarkup(body.getHTML(), latest.current.attachments), text: body.getText() });
    },
  });

  useEffect(() => {
    editor?.setEditable(!sending && !closing, false);
  }, [editor, sending, closing]);

  useEffect(() => {
    if (!editor) return;
    let active = true;
    for (const { id, cid } of draft.attachments) {
      if (!cid || imagePreviews.current.has(cid)) continue;
      void api.attachment(mailbox.id, draft.id, id, true).then(asDataUrl).then((src) => {
        if (!active || editor.isDestroyed) return;
        imagePreviews.current.set(cid, src);
        const transaction = editor.state.tr;
        editor.state.doc.descendants((node, pos) => {
          if (node.type.name === 'image' && node.attrs.attachmentId === id) {
            transaction.setNodeMarkup(pos, undefined, { ...node.attrs, src });
          }
        });
        if (transaction.docChanged) editor.view.dispatch(transaction.setMeta('preventUpdate', true).setMeta('addToHistory', false));
      }).catch(() => { if (active) setError(m.imagesUnavailable); });
    }
    return () => { active = false; };
  }, [api, editor, mailbox.id, draft.id, draft.attachments]);

  useEffect(() => {
    uploadAction.current = async (files, inline) => {
      if (uploading || sending) return;
      const attachments = [...latest.current.attachments, ...files];
      if (attachments.length > MAX_ATTACHMENTS || attachments.reduce((total, file) => total + file.size, 0) > MAX_ATTACHMENT_BYTES) {
        setError(m.attachmentLimit);
        return;
      }
      setError();
      setUploading(true);
      try {
        for (const file of files) {
          if (!isActive()) return;
          const attachment = await api.upload(mailbox.id, file, inline);
          if (!isActive()) return;
          const url = inline && attachment.cid ? await asDataUrl(file) : undefined;
          if (!isActive()) return;
          if (url && attachment.cid) imagePreviews.current.set(attachment.cid, url);
          update({ attachments: [...latest.current.attachments, attachment] });
          if (url && editor && !editor.isDestroyed) {
            editor.chain().setTextSelection(editor.state.selection.to)
              .setImage({ src: url, alt: attachment.name, attachmentId: attachment.id } as never).run();
          }
        }
      } catch (reason) { reportError(reason); }
      finally { setUploading(false); }
    };
  });

  const save = async (): Promise<void> => {
    if (pending.current) await pending.current;
    if (!isActive() || !dirty.current || conflict || missingDraft) return;
    const snapshot = latest.current;
    const task = (async () => {
      setStatus(m.saving);
      const result = await api.call<Message | Conflict>('save', { ...snapshot, revision: revision.current });
      if (!isActive()) return;
      if ('conflict' in result) {
        setConflict(result.current);
        setMissingDraft(!result.current || result.current.status !== 'draft');
        setStatus(m.draftChanged);
        throw new MailError(m.chooseDraft);
      }
      revision.current = result.revision;
      if (latest.current === snapshot) {
        dirty.current = false;
        try { localStorage.removeItem(key); } catch { /* The server has saved the draft. */ }
        setStatus(m.saved);
      } else {
        try { localStorage.setItem(key, JSON.stringify({ ...latest.current, revision: revision.current })); }
        catch { /* The editor retains the pending changes. */ }
        setStatus(m.pendingSave);
      }
    })();
    pending.current = task;
    try { await task; }
    finally { if (pending.current === task) pending.current = null; }
  };

  useEffect(() => {
    if (!dirty.current || conflict || missingDraft || sending || !canSendFrom) return;
    const synchronize = () => { void save().catch(() => setStatus(m.changesPending)); };
    const timer = window.setTimeout(synchronize, 650);
    window.addEventListener('online', synchronize);
    return () => { window.clearTimeout(timer); window.removeEventListener('online', synchronize); };
  }, [draft, conflict, missingDraft, sending, canSendFrom]);

  async function send(event: FormEvent) {
    event.preventDefault();
    if (sending || closing || uploading || conflict || missingDraft || !canSendFrom || !finishRecipientQueries()) return;
    setSending(true);
    setError();
    try {
      const { from, to, cc, bcc } = latest.current;
      if (!from || to.length + cc.length + bcc.length === 0) throw new MailError(m.missingRecipients);
      const recipients = [...to, ...cc, ...bcc];
      const issue = recipientIssue(recipients);
      if (issue === 'limit') throw new MailError(m.recipientLimit);
      if (issue === 'duplicate') throw new MailError(m.recipientDuplicate);
      if (!recipients.every(validRecipient)) throw new MailError(m.recipientInvalid);
      if (revision.current === 0) dirty.current = true;
      await save();
      if (!isActive()) return;
      await api.call('send', { mailboxId: mailbox.id, id: initial.id, revision: revision.current,
        ...(scheduled ? { sendAt: new Date(scheduled).toISOString() } : {}) });
      if (!isActive()) return;
      try { localStorage.removeItem(key); } catch { /* The send is durable. */ }
      close();
    } catch (reason) { reportError(reason); }
    finally { setSending(false); }
  }

  async function saveCopy(content: Message) {
    const result = await api.call<Message | Conflict>('save', { ...content, id: crypto.randomUUID(), revision: 0 });
    if ('conflict' in result) throw new MailError(m.copyFailed);
  }

  async function chooseVersion(useLocal: boolean) {
    if (!conflict || missingDraft) return;
    try {
      await saveCopy(useLocal ? conflict : latest.current);
      if (!isActive()) return;
      revision.current = conflict.revision;
      if (useLocal) update({ revision: conflict.revision });
      else {
        latest.current = conflict;
        setDraft(conflict);
        currentQueries.current = noRecipientQueries;
        setRecipientQueries(noRecipientQueries);
        setRecipientIssues({});
        if (conflict.cc.length || conflict.bcc.length) setExtraRecipients(true);
        dirty.current = false;
        try { localStorage.removeItem(key); } catch { /* The server version is available. */ }
        editor?.commands.setContent(conflict.html ? mailMarkup(conflict.html, imagePreviews.current, false) : textMarkup(conflict.text), { emitUpdate: false });
        setStatus(m.saved);
      }
      setError();
      setConflict(null);
    } catch (reason) { reportError(reason); }
  }

  async function saveAndClose() {
    if (uploading || sending || closing || !finishRecipientQueries()) return;
    if (dirty.current && (conflict || missingDraft || !canSendFrom)) {
      if (minimized) modeChanged(restoreMode);
      setError(!canSendFrom ? m.permissionDenied : m.chooseDraft);
      return;
    }
    setClosing(true);
    try { await save(); if (isActive()) close(); }
    catch (reason) { if (minimized) modeChanged(restoreMode); reportError(reason); }
    finally { setClosing(false); }
  }

  function minimize() {
    modeChanged('minimized');
    requestAnimationFrame(() => restore.current?.focus());
  }

  function resize() {
    modeChanged(mode === 'expanded' ? 'docked' : 'expanded');
  }

  return <section className={`draft-window ${mode}`} hidden={!visible} role={modal ? 'dialog' : undefined}
    aria-labelledby={headingId} aria-modal={modal || undefined} onKeyDown={(event) => {
      if (event.key === 'Escape' && !minimized && !event.defaultPrevented && !event.nativeEvent.isComposing) {
        event.preventDefault();
        minimize();
      }
    }}>
  <form className="composer panel" onSubmit={send} onFocusCapture={(event) => {
    if (event.target instanceof HTMLElement && event.target.closest('.compose-body') &&
        event.target.matches('input:not([type="file"]), select, textarea, [contenteditable="true"]')) lastBodyFocus.current = event.target;
  }} onDragOver={(event) => event.preventDefault()} onDrop={(event) => {
    if (sending || uploading || closing || minimized || !isActive() || !event.dataTransfer.files.length) return;
    event.preventDefault();
    void uploadAction.current(Array.from(event.dataTransfer.files), false);
  }}>
    <header className="panel-heading compose-heading">
      {minimized ? <button type="button" className="restore-draft quiet" id={headingId} ref={restore}
        aria-label={m.openNamedDraft({ subject: title })} aria-controls={bodyId} aria-expanded={false}
        title={m.openNamedDraft({ subject: title })} onClick={() => modeChanged(restoreMode)}>
        <span>{title}</span><span aria-hidden>⌃</span>
      </button> :
        <h2 id={headingId} ref={heading} tabIndex={-1} onDoubleClick={() => {
          if (!modal || mode === 'expanded') resize();
        }}>{title}</h2>}
      <div className="compose-controls">
        {!minimized && <>{mode === 'docked' && <button type="button" className="quiet desktop-compose"
            aria-label={dockSide === 'right' ? m.moveDraftLeft() : m.moveDraftRight()}
            title={dockSide === 'right' ? m.moveDraftLeft() : m.moveDraftRight()} onClick={moveDock}>
            {dockSide === 'right' ? '←' : '→'}
          </button>}
            <button type="button" className="quiet" aria-label={m.minimizeDraft()} title={m.minimizeDraft()}
              aria-controls={bodyId} aria-expanded={true} onClick={minimize}>−</button>
            <button type="button" className="quiet desktop-compose" aria-label={mode === 'expanded' ? m.restoreDraft() : m.expandDraft()}
              title={mode === 'expanded' ? m.restoreDraft() : m.expandDraft()} onClick={resize}>{mode === 'expanded' ? '⤡' : '⤢'}</button></>}
        <button type="button" className="quiet" aria-label={m.close()} title={m.close()} disabled={sending || uploading || closing} onClick={() => void saveAndClose()}>×</button>
      </div>
    </header>
    <div className="compose-body" id={bodyId} hidden={minimized}>
    <fieldset className="compose-fields" disabled={sending || closing}>
    <label>{m.from()}<select aria-label={m.from()} value={draft.from} onChange={(event) => update({ from: event.target.value })}>
      {!canSendFrom && <option value={draft.from} disabled>{draft.from || m.from()}</option>}
      {mailbox.sendAs.map((email) => <option key={email}>{email}</option>)}
    </select></label>
    {recipientEditor('to', m.to())}
    {!extraRecipients && <button className="quiet align-start" type="button" onClick={() => setExtraRecipients(true)}>{m.addCc()}</button>}
    {extraRecipients && <>
      {recipientEditor('cc', m.cc())}
      {recipientEditor('bcc', m.bcc())}
    </>}
    <label>{m.subject()}<input value={draft.subject} onChange={(event) => update({ subject: event.target.value })} maxLength={400} /></label>
    <div className="editor-shell">
      <div className="toolbar" role="toolbar" aria-label={m.formatting()}>
        <button type="button" onClick={() => editor?.chain().focus().toggleBold().run()}><strong>{m.bold()}</strong></button>
        <button type="button" onClick={() => editor?.chain().focus().toggleItalic().run()}><em>{m.italic()}</em></button>
        <button type="button" onClick={() => editor?.chain().focus().toggleUnderline().run()}><u>{m.underline()}</u></button>
        <button type="button" onClick={() => editor?.chain().focus().toggleHeading({ level: 2 }).run()}>{m.heading()}</button>
        <button type="button" onClick={() => editor?.chain().focus().toggleBulletList().run()}>{m.bullets()}</button>
        <button type="button" onClick={() => editor?.chain().focus().toggleOrderedList().run()}>{m.numbering()}</button>
        <button type="button" onClick={() => editor?.chain().focus().toggleBlockquote().run()}>{m.quote()}</button>
        <button type="button" onClick={() => {
          const href = window.prompt(m.linkAddress());
          if (href && /^(https?:\/\/|mailto:)/i.test(href)) editor?.chain().focus().extendMarkRange('link').setLink({ href }).run();
        }}>{m.link()}</button>
        <button type="button" disabled={uploading} onClick={() => imageInput.current?.click()}>{m.image()}</button>
      </div>
      <EditorContent editor={editor} />
    </div>
    <input ref={fileInput} hidden type="file" multiple onChange={(event) => { void uploadAction.current(Array.from(event.currentTarget.files ?? []), false); event.currentTarget.value = ''; }} />
    <input ref={imageInput} hidden type="file" multiple accept="image/png,image/jpeg,image/gif,image/webp" onChange={(event) => { void uploadAction.current(Array.from(event.currentTarget.files ?? []), true); event.currentTarget.value = ''; }} />
    <div className="chips">{draft.attachments.map((file) => <span className="chip" key={file.id}><span>{file.name}</span><button type="button" aria-label={m.removeAttachment({ name: file.name })} disabled={sending} onClick={() => update({ attachments: latest.current.attachments.filter((item) => item.id !== file.id), html: composedMarkup(editor?.getHTML() || latest.current.html, latest.current.attachments.filter((item) => item.id !== file.id)) })}>×</button></span>)}</div>
    </fieldset>
    {missingDraft && <div role="alert" className="notice">{m.missingDraft()}
      <button type="button" onClick={() => {
        if (!finishRecipientQueries()) return;
        void saveCopy(latest.current).then(() => {
          if (isActive()) { localStorage.removeItem(key); close(); }
        }).catch((reason) => reportError(reason));
      }}>{m.saveNewDraft()}</button></div>}
    {conflict && !missingDraft && <div role="alert" className="notice">{m.draftConflict()}
      <div className="actions"><button type="button" onClick={() => chooseVersion(true)}>{m.useMine()}</button><button type="button" onClick={() => chooseVersion(false)}>{m.useServer()}</button></div></div>}
    {error && <p className="error" role="alert">{error}</p>}
    </div>
    <footer className="actions compose-footer" hidden={minimized}><button className="primary" disabled={uploading || sending || closing || (Boolean(conflict) || missingDraft) || !canSendFrom}>{scheduled ? m.scheduleSend() : m.send()}</button>
      <button type="button" disabled={uploading || sending || closing} onClick={() => fileInput.current?.click()}>{uploading ? m.uploading() : m.attachFiles()}</button>
      <label className="inline">{m.sendLater()}<input disabled={sending || closing} aria-label={m.sendLater()} type="datetime-local" value={scheduled} onChange={(event) => setScheduled(event.target.value)} /></label>
      <output aria-live="polite">{status}</output>
    </footer>
  </form>
  </section>;
}
