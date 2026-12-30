import { MailSelect } from './MailSelect';
import { Image } from '@tiptap/extension-image';
import { EditorContent, useEditor } from '@tiptap/react';
import StarterKit from '@tiptap/starter-kit';
import { useId, useRef, useState } from 'react';
import { type Mailbox } from './api';
import { richPaste } from './richPaste';
import { asDataUrl, needsHtmlSource, signatureContent, signatureMarkup, templateSignature, textMarkup } from './markup';
import { MailError, useNotice } from './notice';
import { MessageFrame } from './MessageFrame';
import { m } from './paraglide/messages.js';
import { imageContentType } from './raster';
import { SIGNATURE_IMAGE_ACCEPT, SIGNATURE_IMAGE_BYTES } from './signature';

export type SignatureDraft = { text: string; html: string | null; photo: string | null; custom: boolean };

async function readSignatureImage(file: File, portrait = false) {
  if (file.size > SIGNATURE_IMAGE_BYTES) throw new MailError(m.signatureImageLimit);
  const bytes = new Uint8Array(await file.slice(0, 12).arrayBuffer());
  const type = imageContentType(bytes);
  if (!type || !SIGNATURE_IMAGE_ACCEPT.split(',').includes(type)) throw new MailError(m.signatureImageType);
  const src = await asDataUrl(file.slice(0, file.size, type));
  const image = new window.Image();
  image.src = src;
  await image.decode().catch(() => { throw new MailError(m.signatureImageType); });
  if (!portrait) return { src, width: Math.min(320, image.naturalWidth) };

  // Embed the crop in the image so mail clients do not need CSS masking.
  const canvas = document.createElement('canvas');
  canvas.width = canvas.height = 144;
  const context = canvas.getContext('2d');
  if (!context) throw new MailError(m.signatureImageType);
  const crop = Math.min(image.naturalWidth, image.naturalHeight);
  context.beginPath();
  context.arc(72, 72, 72, 0, 2 * Math.PI);
  context.clip();
  context.drawImage(image, (image.naturalWidth - crop) / 2, (image.naturalHeight - crop) / 2, crop, crop, 0, 0, 144, 144);
  return { src: canvas.toDataURL('image/png'), width: 72 };
}

function SignatureEditor({ value, change }: { value: SignatureDraft; change: (value: Partial<SignatureDraft>) => void }) {
  const input = useRef<HTMLInputElement>(null);
  const sourceInput = useRef<HTMLTextAreaElement>(null);
  const [source, setSource] = useState(() => value.html && needsHtmlSource(value.html) ? signatureMarkup(value.html) : null);
  const [preview, setPreview] = useState(source !== null);
  function editSource(html: string) {
    setSource(html);
    change({ custom: true, ...signatureContent(html) });
  }
  const [reading, setReading] = useState(false);
  const [status, setStatus, reportStatus] = useNotice();
  const editor = useEditor({
    immediatelyRender: false,
    extensions: [StarterKit.configure({ link: { openOnClick: false } }), Image.configure({ allowBase64: true })],
    content: source !== null ? '' : value.html != null ? signatureMarkup(value.html) : value.text ? textMarkup(value.text) : '',
    editorProps: {
      attributes: { role: 'textbox', 'aria-label': m.signature(), 'aria-multiline': 'true' },
      transformPastedHTML: signatureMarkup,
      handleDOMEvents: {
        paste(view, event) {
          const pasted = richPaste(view, event);
          if (pasted === null) return false;
          editSource(signatureMarkup(pasted));
          setPreview(true);
          requestAnimationFrame(() => sourceInput.current?.focus());
          return true;
        },
      },
    },
    onUpdate({ editor: body }) {
      change({ custom: true, html: body.getHTML(), text: body.getText().trim() });
    },
  });
  function toggleSource() {
    if (!editor) return;
    if (source === null) {
      setSource(signatureMarkup(editor.getHTML()));
      setPreview(true);
      requestAnimationFrame(() => sourceInput.current?.focus());
    } else {
      const html = signatureMarkup(source);
      if (needsHtmlSource(html)) return;
      editor.commands.setContent(html, { emitUpdate: false });
      setSource(null);
      requestAnimationFrame(() => editor.commands.focus());
    }
  }
  async function insert(file: File) {
    if (!editor || reading) return;
    setReading(true);
    setStatus();
    try {
      const { src, width } = await readSignatureImage(file);
      if (editor.isDestroyed) return;
      const alt = file.name.replace(/\.[^.]+$/, '');
      if (source !== null) {
        const image = document.createElement('img');
        image.src = src;
        image.alt = alt;
        if (width) image.width = width;
        const template = document.createElement('template');
        template.innerHTML = signatureMarkup(source);
        const previous = template.content.querySelector('img');
        if (previous) {
          previous.replaceWith(image);
          editSource(template.innerHTML);
        } else {
          const start = sourceInput.current?.selectionStart ?? source.length;
          editSource(source.slice(0, start) + image.outerHTML + source.slice(sourceInput.current?.selectionEnd ?? start));
        }
        setPreview(true);
        return;
      }
      const previous: number[] = [];
      editor.state.doc.descendants((node, pos) => { if (node.type.name === 'image') previous.push(pos); });
      const transaction = editor.state.tr;
      for (const pos of previous.reverse()) transaction.delete(pos, pos + 1);
      editor.view.dispatch(transaction);
      editor.chain().focus('end').setImage({ src, width, alt }).run();
    } catch (reason) { reportStatus(reason); }
    finally { setReading(false); }
  }
  return <>
    {source === null && <p className="help">{m.signaturePasteHint()}</p>}
    <div className="editor-shell signature-editor">
      <div className="toolbar" role="group" aria-label={m.formatting()}>
        {source === null && <>
          <button type="button" onClick={() => editor?.chain().focus().toggleBold().run()}><strong>{m.bold()}</strong></button>
          <button type="button" onClick={() => editor?.chain().focus().toggleItalic().run()}><em>{m.italic()}</em></button>
          <button type="button" onClick={() => editor?.chain().focus().toggleUnderline().run()}><u>{m.underline()}</u></button>
          <button type="button" onClick={() => editor?.chain().focus().toggleHeading({ level: 3 }).run()}>{m.heading()}</button>
          <button type="button" onClick={() => {
            const href = window.prompt(m.linkAddress());
            if (href && /^(https?:\/\/|mailto:)/i.test(href)) editor?.chain().focus().extendMarkRange('link').setLink({ href }).run();
          }}>{m.link()}</button>
        </>}
        <button type="button" className="compose-html-toggle" aria-pressed={source !== null}
          disabled={!editor || reading || (source !== null && needsHtmlSource(value.html ?? ''))} onClick={toggleSource}>HTML</button>
        <button type="button" disabled={reading} onClick={() => input.current?.click()}>{m.image()}</button>
        <button type="button" aria-pressed={preview} onClick={() => setPreview(!preview)}>{m.signaturePreview()}</button>
      </div>
      {source === null ? <EditorContent editor={editor} /> : <div className="compose-html-source">
        <p>{m.signatureHtmlHint()}</p>
        <textarea aria-label={m.signatureHtmlSource()} ref={sourceInput} spellCheck={false} autoCapitalize="off"
          dir="ltr" readOnly={reading} value={source} onChange={(event) => editSource(event.currentTarget.value)} />
        {needsHtmlSource(value.html ?? '') && <p role="status">{m.signatureHtmlRequired()}</p>}
      </div>}
    </div>
    <input ref={input} hidden type="file" accept={SIGNATURE_IMAGE_ACCEPT} onChange={(event) => {
      const file = event.currentTarget.files?.[0];
      event.currentTarget.value = '';
      if (file) void insert(file);
    }} />
    <output aria-live="polite">{status}</output>
    {preview && <SignaturePreview html={value.html ?? textMarkup(value.text)} />}
  </>;
}

function SignaturePreview({ html }: { html: string }) {
  return <div className="signature-preview" role="region" aria-label={m.signaturePreview()}>
    <MessageFrame html={signatureMarkup(html)} text="" previewRemoteImages />
  </div>;
}

export function SignatureSettings({ mailbox, value, change }: {
  mailbox: Mailbox; value: SignatureDraft; change: (value: Partial<SignatureDraft>) => void;
}) {
  const modeId = useId();
  const photoInput = useRef<HTMLInputElement>(null);
  const [reading, setReading] = useState(false);
  const [status, setStatus, reportStatus] = useNotice();
  const template = mailbox.signatureTemplate;
  const hasTemplate = !!template && template !== 'off';
  async function addPhoto(file: File) {
    setReading(true);
    setStatus();
    try { change({ photo: (await readSignatureImage(file, true)).src }); }
    catch (reason) { reportStatus(reason); }
    finally { setReading(false); }
  }
  return <fieldset><legend>{m.signature()}</legend>
    {hasTemplate && <label htmlFor={modeId}>{m.signatureSource()}
      <MailSelect id={modeId} label={m.signatureSource()} value={value.custom ? 'custom' : 'organization'}
        onChange={(choice) => change({ custom: choice === 'custom' })}
        options={[{ value: 'organization', label: m.signatureOrganization() }, { value: 'custom', label: m.signatureCustom() }]} />
    </label>}
    {!hasTemplate || value.custom ? <SignatureEditor value={value} change={change} /> : <>
      {template === 'portrait' && <div className="actions">
        <button type="button" disabled={reading} onClick={() => photoInput.current?.click()}>{m.signaturePhoto()}</button>
        {value.photo && <button type="button" disabled={reading} onClick={() => change({ photo: null })}>{m.signatureRemovePhoto()}</button>}
        <input ref={photoInput} hidden type="file" accept={SIGNATURE_IMAGE_ACCEPT} onChange={(event) => {
          const file = event.currentTarget.files?.[0];
          event.currentTarget.value = '';
          if (file) void addPhoto(file);
        }} />
        <output aria-live="polite">{status}</output>
      </div>}
      <SignaturePreview html={templateSignature(template, mailbox.signatureProfile,
        mailbox.address, value.photo).html} />
    </>}
    <p className="help">{m.signatureImageLimit()}</p>
  </fieldset>;
}
