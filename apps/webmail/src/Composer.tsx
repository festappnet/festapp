import { MailError, useNotice } from './notice';
import { m } from './paraglide/messages.js';
import { Image } from '@tiptap/extension-image';
import { EditorContent, useEditor } from '@tiptap/react';
import StarterKit from '@tiptap/starter-kit';
import { useEffect, useRef, useState, type FormEvent } from 'react';
import { addresses, MAX_ATTACHMENT_BYTES, MAX_ATTACHMENTS, type MailApi, type Mailbox, type Message } from './api';
import { asDataUrl, composedMarkup, mailMarkup, textMarkup } from './markup';
import { RecipientInput } from './RecipientInput';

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
type Props = { api: MailApi; mailbox: Mailbox; initial: Message; userId: string; close: () => void };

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
  const prefix = `festapp-mail/recovery/${userId}/`;
  for (const key of Object.keys(localStorage)) if (key.startsWith(prefix)) localStorage.removeItem(key);
}

export function Composer({ api, mailbox, initial, userId, close }: Props) {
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
  const [scheduled, setScheduled] = useState('');
  const [toRaw, setToRaw] = useState(draft.to.join(', '));
  const [ccRaw, setCcRaw] = useState(draft.cc.join(', '));
  const [bccRaw, setBccRaw] = useState(draft.bcc.join(', '));
  const [extraRecipients, setExtraRecipients] = useState(Boolean(draft.cc.length || draft.bcc.length));
  const pending = useRef<Promise<void> | null>(null);
  const dirty = useRef(Boolean(restored));
  const uploadAction = useRef<(files: File[], inline: boolean) => Promise<void>>(async () => {});
  const imagePreviews = useRef(new Map<string, string>());
  const fileInput = useRef<HTMLInputElement>(null);
  const imageInput = useRef<HTMLInputElement>(null);

  function update(partial: Partial<Message>) {
    const next = { ...latest.current, ...partial, revision: revision.current };
    latest.current = next;
    dirty.current = true;
    try { localStorage.setItem(key, JSON.stringify(next)); }
    catch { setError(m.backupFailed); }
    setDraft(next);
    setStatus(m.pendingSave);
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
          const attachment = await api.upload(mailbox.id, file, inline);
          const url = inline && attachment.cid ? await asDataUrl(file) : undefined;
          if (url && attachment.cid) imagePreviews.current.set(attachment.cid, url);
          update({ attachments: [...latest.current.attachments, attachment] });
          if (url && editor) {
            editor.chain().focus().setTextSelection(editor.state.selection.to)
              .setImage({ src: url, alt: attachment.name, attachmentId: attachment.id } as never).run();
          }
        }
      } catch (reason) { reportError(reason); }
      finally { setUploading(false); }
    };
  });

  const save = async (): Promise<void> => {
    if (pending.current) await pending.current;
    if (!dirty.current || conflict || missingDraft) return;
    const snapshot = latest.current;
    const task = (async () => {
      setStatus(m.saving);
      const result = await api.call<Message | Conflict>('save', { ...snapshot, revision: revision.current });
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
    if (!dirty.current || conflict || missingDraft || sending) return;
    const synchronize = () => { void save().catch(() => setStatus(m.changesPending)); };
    const timer = window.setTimeout(synchronize, 650);
    window.addEventListener('online', synchronize);
    return () => { window.clearTimeout(timer); window.removeEventListener('online', synchronize); };
  }, [draft, conflict, missingDraft, sending]);

  async function send(event: FormEvent) {
    event.preventDefault();
    if (sending || uploading || conflict || missingDraft) return;
    setSending(true);
    setError();
    try {
      const { from, to, cc, bcc } = latest.current;
      if (!from || to.length + cc.length + bcc.length === 0) throw new MailError(m.missingRecipients);
      if (revision.current === 0) dirty.current = true;
      await save();
      await api.call('send', { mailboxId: mailbox.id, id: initial.id, revision: revision.current,
        ...(scheduled ? { sendAt: new Date(scheduled).toISOString() } : {}) });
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
      revision.current = conflict.revision;
      if (useLocal) update({ revision: conflict.revision });
      else {
        latest.current = conflict;
        setDraft(conflict);
        setToRaw(conflict.to.join(', '));
        setCcRaw(conflict.cc.join(', '));
        setBccRaw(conflict.bcc.join(', '));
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

  return <form className="composer panel" onSubmit={send} onDragOver={(event) => event.preventDefault()} onDrop={(event) => {
    if (!event.dataTransfer.files.length) return;
    event.preventDefault();
    void uploadAction.current(Array.from(event.dataTransfer.files), false);
  }}>
    <header className="panel-heading"><h2>{m.newMessage()}</h2><button type="button" className="quiet" disabled={sending} onClick={() => { void save().catch(() => undefined).finally(close); }}>{m.close()}</button></header>
    <label>{m.from()}<select aria-label={m.from()} value={draft.from} onChange={(event) => update({ from: event.target.value })}>{mailbox.sendAs.map((email) => <option key={email}>{email}</option>)}</select></label>
    <RecipientInput label={m.to()} value={toRaw} api={api} mailboxId={mailbox.id} recipients={[...draft.cc, ...draft.bcc]}
      change={(value) => { setToRaw(value); update({ to: addresses(value) }); }} />
    {!extraRecipients && <button className="quiet align-start" type="button" onClick={() => setExtraRecipients(true)}>{m.addCc()}</button>}
    {extraRecipients && <>
      <RecipientInput label={m.cc()} value={ccRaw} api={api} mailboxId={mailbox.id} recipients={[...draft.to, ...draft.bcc]}
        change={(value) => { setCcRaw(value); update({ cc: addresses(value) }); }} />
      <RecipientInput label={m.bcc()} value={bccRaw} api={api} mailboxId={mailbox.id} recipients={[...draft.to, ...draft.cc]}
        change={(value) => { setBccRaw(value); update({ bcc: addresses(value) }); }} />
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
    {missingDraft && <div role="alert" className="notice">{m.missingDraft()}
      <button type="button" onClick={() => void saveCopy(latest.current).then(() => { localStorage.removeItem(key); close(); }).catch((reason) => reportError(reason))}>{m.saveNewDraft()}</button></div>}
    {conflict && !missingDraft && <div role="alert" className="notice">{m.draftConflict()}
      <div className="actions"><button type="button" onClick={() => chooseVersion(true)}>{m.useMine()}</button><button type="button" onClick={() => chooseVersion(false)}>{m.useServer()}</button></div></div>}
    {error && <p className="error" role="alert">{error}</p>}
    <footer className="actions"><button className="primary" disabled={uploading || sending || (Boolean(conflict) || missingDraft)}>{scheduled ? m.scheduleSend() : m.send()}</button>
      <button type="button" disabled={uploading || sending} onClick={() => fileInput.current?.click()}>{uploading ? m.uploading() : m.attachFiles()}</button>
      <label className="inline">{m.sendLater()}<input aria-label={m.sendLater()} type="datetime-local" value={scheduled} onChange={(event) => setScheduled(event.target.value)} /></label>
      <output aria-live="polite">{status}</output>
    </footer>
  </form>;
}
