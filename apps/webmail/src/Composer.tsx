import { Image } from '@tiptap/extension-image';
import { EditorContent, useEditor } from '@tiptap/react';
import StarterKit from '@tiptap/starter-kit';
import { useEffect, useRef, useState, type FormEvent } from 'react';
import { addresses, type MailApi, type Mailbox, type Message } from './api';
import { asDataUrl, composedMarkup, mailMarkup, textMarkup } from './markup';

const MAX_FILES = 7 * 1024 * 1024;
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
  const [status, setStatus] = useState(restored ? 'Obnovené změny z tohoto zařízení' : '');
  const [error, setError] = useState('');
  const [conflict, setConflict] = useState<Message | null>(null);
  const [missingDraft, setMissingDraft] = useState(false);
  const [uploading, setUploading] = useState(false);
  const [sending, setSending] = useState(false);
  const [scheduled, setScheduled] = useState('');
  const [toRaw, setToRaw] = useState(draft.to.join(', '));
  const [ccRaw, setCcRaw] = useState(draft.cc.join(', '));
  const [bccRaw, setBccRaw] = useState(draft.bcc.join(', '));
  const [extraRecipients, setExtraRecipients] = useState(Boolean(initial.cc.length || initial.bcc.length));
  const pending = useRef<Promise<void> | null>(null);
  const dirty = useRef(Boolean(restored));
  const uploadAction = useRef<(files: File[], inline: boolean) => Promise<void>>(async () => {});
  const imagePreviews = useRef(new Map<string, string>());
  const fileInput = useRef<HTMLInputElement>(null);
  const imageInput = useRef<HTMLInputElement>(null);
  const ready = useRef(false);

  function update(partial: Partial<Message>) {
    const next = { ...latest.current, ...partial, revision: revision.current };
    latest.current = next;
    dirty.current = true;
    try { localStorage.setItem(key, JSON.stringify(next)); }
    catch { setError('Nepodařilo se vytvořit místní zálohu konceptu.'); }
    setDraft(next);
    setStatus('Čeká na uložení');
  }

  const editor = useEditor({
    immediatelyRender: false,
    extensions: [StarterKit.configure({ link: { openOnClick: false } }), LocalImage.configure({ allowBase64: true })],
    content: draft.html ? mailMarkup(draft.html, new Map(), false) : textMarkup(draft.text),
    editorProps: {
      attributes: { 'aria-label': 'Text zprávy' },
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
    if (!editor || ready.current) return;
    ready.current = true;
    let active = true;
    (async () => {
      const content = latest.current;
      for (const attachment of content.attachments) {
        if (!attachment.cid) continue;
        try {
          const bytes = await api.attachment(mailbox.id, content.id, attachment.id, true);
          imagePreviews.current.set(attachment.cid, await asDataUrl(bytes));
        } catch { if (active) setError('Některé vložené obrázky zatím nelze načíst.'); }
      }
      if (active && latest.current === content && content.html) {
        editor.commands.setContent(mailMarkup(content.html, imagePreviews.current, false), { emitUpdate: false });
      }
    })();
    return () => { active = false; ready.current = false; };
  }, [api, editor, mailbox.id]);

  useEffect(() => {
    uploadAction.current = async (files, inline) => {
      if (uploading || sending) return;
      if (files.reduce((total, file) => total + file.size, 0) + latest.current.attachments.reduce((total, file) => total + file.size, 0) > MAX_FILES) {
        setError('Přílohy mohou mít dohromady nejvýše 7 MiB.');
        return;
      }
      setError('');
      setUploading(true);
      try {
        for (const file of files) {
          const attachment = await api.upload(mailbox.id, file, inline);
          update({ attachments: [...latest.current.attachments, attachment] });
          if (inline && attachment.cid && editor) {
            const url = await asDataUrl(file);
            imagePreviews.current.set(attachment.cid, url);
            editor.chain().focus().setImage({ src: url, alt: attachment.name, attachmentId: attachment.id } as never).run();
          }
        }
      } catch (reason) { setError(reason instanceof Error ? reason.message : String(reason)); }
      finally { setUploading(false); }
    };
  });

  const save = async (): Promise<void> => {
    if (pending.current) await pending.current;
    if (!dirty.current || conflict || missingDraft) return;
    const snapshot = latest.current;
    const task = (async () => {
      setStatus('Ukládá se…');
      const result = await api.call<Message | Conflict>('save', { ...snapshot, revision: revision.current });
      if ('conflict' in result) {
        setConflict(result.current);
        setMissingDraft(!result.current || result.current.status !== 'draft');
        setStatus('Koncept byl upraven jinde');
        throw new Error('Zvolte, kterou verzi konceptu chcete použít.');
      }
      revision.current = result.revision;
      if (latest.current === snapshot) {
        dirty.current = false;
        try { localStorage.removeItem(key); } catch { /* The server has saved the draft. */ }
        setStatus('Uloženo');
      } else {
        try { localStorage.setItem(key, JSON.stringify({ ...latest.current, revision: revision.current })); }
        catch { /* The editor retains the pending changes. */ }
        setStatus('Čeká na uložení');
      }
    })();
    pending.current = task;
    try { await task; }
    finally { if (pending.current === task) pending.current = null; }
  };

  useEffect(() => {
    if (!dirty.current || conflict || missingDraft || sending) return;
    const synchronize = () => { void save().catch(() => setStatus('Změny čekají na uložení')); };
    const timer = window.setTimeout(synchronize, 650);
    window.addEventListener('online', synchronize);
    return () => { window.clearTimeout(timer); window.removeEventListener('online', synchronize); };
  }, [draft, conflict, missingDraft, sending]);

  async function send(event: FormEvent) {
    event.preventDefault();
    if (sending || uploading || conflict || missingDraft) return;
    setSending(true);
    setError('');
    try {
      if (!latest.current.from || !latest.current.to.length) throw new Error('Vyberte odesílatele a zadejte příjemce.');
      if (revision.current === 0) dirty.current = true;
      await save();
      await api.call('send', { mailboxId: mailbox.id, id: initial.id, revision: revision.current,
        ...(scheduled ? { sendAt: new Date(scheduled).toISOString() } : {}) });
      try { localStorage.removeItem(key); } catch { /* The send is durable. */ }
      close();
    } catch (reason) { setError(reason instanceof Error ? reason.message : String(reason)); }
    finally { setSending(false); }
  }

  async function saveCopy(content: Message) {
    const result = await api.call<Message | Conflict>('save', { ...content, id: crypto.randomUUID(), revision: 0 });
    if ('conflict' in result) throw new Error('Druhou verzi se nepodařilo uložit jako kopii.');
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
        dirty.current = false;
        try { localStorage.removeItem(key); } catch { /* The server version is available. */ }
        editor?.commands.setContent(conflict.html ? mailMarkup(conflict.html, imagePreviews.current, false) : textMarkup(conflict.text), { emitUpdate: false });
        setStatus('Uloženo');
      }
      setError('');
      setConflict(null);
    } catch (reason) { setError(reason instanceof Error ? reason.message : String(reason)); }
  }

  return <form className="composer panel" onSubmit={send} onDragOver={(event) => event.preventDefault()} onDrop={(event) => {
    if (!event.dataTransfer.files.length) return;
    event.preventDefault();
    void uploadAction.current(Array.from(event.dataTransfer.files), false);
  }}>
    <header className="panel-heading"><h2>Nová zpráva</h2><button type="button" className="quiet" disabled={sending} onClick={() => { void save().catch(() => undefined).finally(close); }}>Zavřít</button></header>
    <label>Od<select aria-label="Od" value={draft.from} onChange={(event) => update({ from: event.target.value })}>{mailbox.sendAs.map((email) => <option key={email}>{email}</option>)}</select></label>
    <label>Komu<input value={toRaw} inputMode="email" onChange={(event) => { setToRaw(event.target.value); update({ to: addresses(event.target.value) }); }} /></label>
    {!extraRecipients && <button className="quiet align-start" type="button" onClick={() => setExtraRecipients(true)}>Přidat kopii</button>}
    {extraRecipients && <><label>Kopie<input value={ccRaw} inputMode="email" onChange={(event) => { setCcRaw(event.target.value); update({ cc: addresses(event.target.value) }); }} /></label><label>Skrytá kopie<input value={bccRaw} inputMode="email" onChange={(event) => { setBccRaw(event.target.value); update({ bcc: addresses(event.target.value) }); }} /></label></>}
    <label>Předmět<input value={draft.subject} onChange={(event) => update({ subject: event.target.value })} maxLength={998} /></label>
    <div className="editor-shell">
      <div className="toolbar" role="toolbar" aria-label="Formátování zprávy">
        <button type="button" onClick={() => editor?.chain().focus().toggleBold().run()}><strong>Tučně</strong></button>
        <button type="button" onClick={() => editor?.chain().focus().toggleItalic().run()}><em>Kurzíva</em></button>
        <button type="button" onClick={() => editor?.chain().focus().toggleUnderline().run()}><u>Podtrženo</u></button>
        <button type="button" onClick={() => editor?.chain().focus().toggleHeading({ level: 2 }).run()}>Nadpis</button>
        <button type="button" onClick={() => editor?.chain().focus().toggleBulletList().run()}>Odrážky</button>
        <button type="button" onClick={() => editor?.chain().focus().toggleOrderedList().run()}>Číslování</button>
        <button type="button" onClick={() => editor?.chain().focus().toggleBlockquote().run()}>Citace</button>
        <button type="button" onClick={() => {
          const href = window.prompt('Adresa odkazu (https://)');
          if (href && /^(https?:\/\/|mailto:)/i.test(href)) editor?.chain().focus().extendMarkRange('link').setLink({ href }).run();
        }}>Odkaz</button>
        <button type="button" disabled={uploading} onClick={() => imageInput.current?.click()}>Obrázek</button>
      </div>
      <EditorContent editor={editor} />
    </div>
    <input ref={fileInput} hidden type="file" multiple onChange={(event) => { void uploadAction.current(Array.from(event.currentTarget.files ?? []), false); event.currentTarget.value = ''; }} />
    <input ref={imageInput} hidden type="file" multiple accept="image/png,image/jpeg,image/gif,image/webp" onChange={(event) => { void uploadAction.current(Array.from(event.currentTarget.files ?? []), true); event.currentTarget.value = ''; }} />
    <div className="chips">{draft.attachments.map((file) => <span className="chip" key={file.id}><span>{file.name}</span><button type="button" aria-label={`Odebrat ${file.name}`} disabled={sending} onClick={() => update({ attachments: latest.current.attachments.filter((item) => item.id !== file.id), html: composedMarkup(editor?.getHTML() || latest.current.html, latest.current.attachments.filter((item) => item.id !== file.id)) })}>×</button></span>)}</div>
    {missingDraft && <div role="alert" className="notice">Původní koncept už není k dispozici. Změny můžete uložit jako nový koncept.
      <button type="button" onClick={() => void saveCopy(latest.current).then(() => { localStorage.removeItem(key); close(); }).catch((reason) => setError(String(reason)))}>Uložit jako nový koncept</button></div>}
    {conflict && !missingDraft && <div role="alert" className="notice">Koncept má novější verzi na serveru. Vaše změny jsou uložené v tomto prohlížeči.
      <div className="actions"><button type="button" onClick={() => chooseVersion(true)}>Použít moji verzi</button><button type="button" onClick={() => chooseVersion(false)}>Načíst serverovou verzi</button></div></div>}
    {error && <p className="error" role="alert">{error}</p>}
    <footer className="actions"><button className="primary" disabled={uploading || sending || (Boolean(conflict) || missingDraft)}>{scheduled ? 'Naplánovat odeslání' : 'Odeslat'}</button>
      <button type="button" disabled={uploading || sending} onClick={() => fileInput.current?.click()}>{uploading ? 'Nahrává se…' : 'Přiložit soubory'}</button>
      <label className="inline">Odeslat později<input aria-label="Odeslat později" type="datetime-local" value={scheduled} onChange={(event) => setScheduled(event.target.value)} /></label>
      <output aria-live="polite">{status}</output>
    </footer>
  </form>;
}
