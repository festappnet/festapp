import { Image } from '@tiptap/extension-image';
import { DOMParser as SchemaParser, Fragment, type Node } from '@tiptap/pm/model';
import { NodeSelection, Plugin } from '@tiptap/pm/state';
import { EditorContent, Extension, useEditor, type JSONContent } from '@tiptap/react';
import StarterKit from '@tiptap/starter-kit';
import DOMPurify from 'dompurify';
import { useLayoutEffect, useRef, useState, type ReactNode } from 'react';
import { m } from './paraglide/messages.js';
import { getLocale } from './paraglide/runtime.js';
import './NewsletterRichEditor.css';

type Props = {
  document: JSONContent;
  onChange: (document: JSONContent, body: string) => void;
  upload: (file: File) => Promise<string>;
  disabled?: boolean;
  onPendingChange?: (pending: boolean) => void;
};

const labels = {
  cs: {
    left: 'Zarovnat vlevo', center: 'Zarovnat na střed', right: 'Zarovnat vpravo',
    strike: 'Přeškrtnout', rule: 'Oddělovací čára', up: 'Posunout obrázek výše', down: 'Posunout obrázek níže',
    unlink: 'Odebrat odkaz', invalidLink: 'Zadejte platnou adresu HTTPS bez přihlašovacích údajů.',
    limit: 'Do zprávy můžete vložit nejvýše tři obrázky.', source: 'Upravit HTML zprávy',
    hint: 'Upravte obsah zprávy bez hlavičky a patičky. Zachová se podporované formátování, odkazy HTTPS a obrázky z Festappu.',
    invalid: 'Zkontrolujte HTML zprávy, adresy odkazů a obrázků.',
  },
  en: {
    left: 'Align left', center: 'Center', right: 'Align right',
    strike: 'Strikethrough', rule: 'Divider', up: 'Move image up', down: 'Move image down',
    unlink: 'Remove link', invalidLink: 'Enter a valid HTTPS address without credentials.',
    limit: 'You can insert up to three images in a message.', source: 'Edit message HTML',
    hint: 'Edit the message body without its header and footer. Supported formatting, HTTPS links and Festapp images will be kept.',
    invalid: 'Check the message HTML and the addresses of links and images.',
  },
};

function validImage(src: unknown): src is string {
  return typeof src === 'string' && src.length <= 512 && /^https:\/\/(?:a\.)?img\.festapp\.net\/images\/[a-zA-Z0-9._/-]+$/.test(src)
    && !src.split('/').some(part => part === '.' || part === '..');
}

function validLink(value: string) {
  if (value.length > 2048 || /[{}\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/u.test(value) || !/^https:\/\//i.test(value)) return false;
  try {
    const url = new URL(value);
    return !url.username && !url.password && url.href.length <= 2048;
  } catch { return false; }
}

const alignments = ['left', 'center', 'right'] as const;

function alignment(element: HTMLElement) {
  const value = element.style.textAlign || element.getAttribute('align');
  return alignments.find(option => option === value) ?? null;
}

const TextAlignment = Extension.create({
  name: 'newsletterTextAlignment',
  addGlobalAttributes: () => [{
    types: ['paragraph', 'heading'],
    attributes: {
      textAlign: {
        default: null,
        parseHTML: alignment,
        renderHTML: ({ textAlign }) => alignments.includes(textAlign) ? { style: 'text-align: ' + textAlign } : {},
      },
    },
  }],
});

function cleanFragment(html: string, strict: boolean) {
  // Keep the entire parse detached so remote image references cannot load.
  const body = document.implementation.createHTMLDocument('').body;
  body.innerHTML = html;
  for (const element of body.querySelectorAll<HTMLElement>('p,h1,h2,h3')) {
    const value = alignment(element);
    if (value) element.setAttribute('align', value);
    else element.removeAttribute('align');
  }
  const fragment = DOMPurify.sanitize(body, {
    ALLOWED_TAGS: ['p', 'div', 'br', 'b', 'strong', 'i', 'em', 'u', 's', 'del', 'a', 'blockquote',
      'ol', 'ul', 'li', 'hr', 'h1', 'h2', 'h3', 'img'],
    ALLOWED_ATTR: ['src', 'alt', 'href', 'start', 'align'], ALLOW_DATA_ATTR: false, ALLOW_ARIA_ATTR: false,
    RETURN_DOM_FRAGMENT: true,
  });
  if (!fragment) {
    body.replaceChildren();
    if (strict) throw new Error();
    return body;
  }
  for (const img of fragment.querySelectorAll('img')) {
    if (!validImage(img.getAttribute('src')) || img.alt.length > 160) {
      if (strict) throw new Error();
      img.remove();
    }
  }
  for (const link of fragment.querySelectorAll('a')) {
    if (!validLink(link.getAttribute('href') ?? '')) {
      if (strict) throw new Error();
      link.removeAttribute('href');
    }
  }
  body.replaceChildren(fragment);
  return body;
}

function imageCount(doc: Node) {
  let count = 0;
  doc.descendants(node => { if (node.type.name === 'image') count++; });
  return count;
}

const NewsletterImage = Image.extend({
  addInputRules: () => [],
  renderHTML: ({ HTMLAttributes }) => ['img', validImage(HTMLAttributes.src) ? HTMLAttributes : {}],
  addAttributes: () => ({ src: { default: null }, alt: { default: '' } }),
  addProseMirrorPlugins() {
    return [new Plugin({
      // This also covers duplicate-by-drag and clipboard slices.
      filterTransaction: transaction => !transaction.docChanged || imageCount(transaction.doc) <= 3,
    })];
  },
});

const extensions = [
  StarterKit.configure({
    heading: { levels: [1, 2, 3] }, code: false, codeBlock: false, trailingNode: false,
    link: { openOnClick: false, autolink: false, linkOnPaste: false, isAllowedUri: validLink,
      HTMLAttributes: { target: null, rel: null } },
  }),
  NewsletterImage, TextAlignment,
];

export function NewsletterRichEditor({ document: content, onChange, upload, disabled = false, onPendingChange }: Props) {
  const t = labels[getLocale() === 'cs' ? 'cs' : 'en'];
  const [source, setSource] = useState<string | null>(null);
  const [link, setLink] = useState<string | null>(null);
  const [error, setError] = useState('');
  const [uploading, setUploading] = useState(false);
  const picker = useRef<HTMLInputElement>(null);
  const uploadingRef = useRef(false);
  const generation = useRef(0);
  const locked = disabled || uploading || source !== null;
  const editor = useEditor({
    immediatelyRender: false, extensions, content, editable: !locked, shouldRerenderOnTransaction: true,
    onUpdate: ({ editor }) => onChange(editor.getJSON(), editor.getText()),
    editorProps: {
      attributes: { role: 'textbox', 'aria-label': m.newsletterBody(), 'aria-multiline': 'true' },
      transformPastedHTML: html => cleanFragment(html, false).innerHTML,
      handlePaste(view, event) {
        const files = event.clipboardData?.files;
        if (!files?.length) return false;
        void insertFiles(Array.from(files), view.state.selection.from);
        return true;
      },
      handleDrop(view, event, _slice, moved) {
        const files = event.dataTransfer?.files;
        if (moved || !files?.length) return false;
        const at = view.posAtCoords({ left: event.clientX, top: event.clientY });
        void insertFiles(Array.from(files), at?.pos ?? view.state.selection.from);
        return true;
      },
    },
  });
  useLayoutEffect(() => {
    if (editor && editor.isEditable !== !locked) editor.setEditable(!locked, false);
  }, [editor, locked]);
  useLayoutEffect(() => {
    if (!editor || editor.state.doc.eq(editor.schema.nodeFromJSON(content))) return;
    generation.current++;
    editor.commands.setContent(content, { emitUpdate: false });
    setSource(null);
    setLink(null);
    setError('');
  }, [editor, content]);
  useLayoutEffect(() => () => { generation.current++; }, []);
  useLayoutEffect(() => {
    onPendingChange?.(uploading || source !== null);
    return () => onPendingChange?.(false);
  }, [uploading, source !== null, onPendingChange]);

  async function insertFiles(files: File[], position: number): Promise<void> {
    if (!editor || locked || uploadingRef.current || !files.length) return;
    if (imageCount(editor.state.doc) + files.length > 3) return setError(t.limit);
    const token = generation.current;
    uploadingRef.current = true;
    setUploading(true);
    setError('');
    try {
      const images: JSONContent[] = [];
      for (const file of files) {
        const src = await upload(file);
        if (token !== generation.current || editor.isDestroyed) return;
        if (!validImage(src)) throw new Error();
        images.push({ type: 'image', attrs: { src, alt: '' } });
      }
      // Select the inserted photo so its alternative text can be entered immediately.
      editor.chain().insertContentAt(position, images).command(({ tr }) => {
        let photo: number | undefined;
        tr.doc.descendants((node, at) => {
          if (node.type.name === 'image' && node.attrs.src === images[0].attrs?.src
            && (photo === undefined || Math.abs(at - position) < Math.abs(photo - position))) photo = at;
        });
        if (photo !== undefined) tr.setSelection(NodeSelection.create(tr.doc, photo));
        return true;
      }).run();
    } catch {
      if (token === generation.current) setError(m.newsletterPhotoRejected());
    } finally {
      uploadingRef.current = false;
      if (!editor.isDestroyed) setUploading(false);
    }
  }

  if (!editor) return null;
  const { selection, doc } = editor.state;
  const selected = selection instanceof NodeSelection && selection.node.type.name === 'image' ? selection.node : null;
  const block = editor.isActive('heading') ? 'heading' : 'paragraph';

  function imageMove(direction: -1 | 1) {
    const { $from, $to } = selection;
    const neighbor = direction === -1 ? $from.nodeBefore : $to.nodeAfter;
    if (!neighbor || !selected) return;
    const pair = Fragment.fromArray(direction === -1 ? [selected, neighbor] : [neighbor, selected]);
    const index = $from.index() - (direction === -1 ? 1 : 0);
    if (!$from.parent.canReplace(index, index + 2, pair)) return;
    const from = direction === -1
      ? selection.from - neighbor.nodeSize : selection.from;
    return { from, pair, pos: selection.from + direction * neighbor.nodeSize };
  }

  function moveImage(direction: -1 | 1) {
    const move = imageMove(direction);
    if (!editor || !move) return;
    const tr = editor.state.tr.replaceWith(move.from, move.from + move.pair.size, move.pair);
    editor.view.dispatch(tr.setSelection(NodeSelection.create(tr.doc, move.pos)).scrollIntoView());
    editor.view.focus();
  }

  function applySource() {
    if (!editor || source === null) return;
    try {
      const parsed = SchemaParser.fromSchema(editor.schema).parse(cleanFragment(source, true));
      if (imageCount(parsed) > 3) return setError(t.limit);
      if (source.trim() && !parsed.textContent && !imageCount(parsed) && !/<(p|br|hr)\b/i.test(source)) return setError(t.invalid);
      editor.commands.setContent(parsed);
      setSource(null);
      setError('');
    } catch { setError(t.invalid); }
  }

  function applyLink() {
    if (!editor || link === null) return;
    const href = link.trim();
    if (!validLink(href)) return setError(t.invalidLink);
    const chain = editor.chain().focus();
    if (selection.empty && !editor.isActive('link')) {
      chain.insertContent({ type: 'text', text: href, marks: [{ type: 'link', attrs: { href } }] }).run();
    } else chain.extendMarkRange('link').setLink({ href }).run();
    setLink(null);
    setError('');
  }

  function tool(label: string, icon: ReactNode, run: () => void, active?: boolean, unavailable = false) {
    return <button type="button" aria-label={label} title={label} aria-pressed={active} disabled={locked || unavailable}
      onMouseDown={event => event.preventDefault()} onClick={() => { setError(''); setLink(null); run(); }}>{icon}</button>;
  }

  return <div className="newsletter-rich">
    <div className="newsletter-rich-title">
      <strong>{m.newsletterBody()}</strong>
      {source === null && <button type="button" className="quiet" title={t.source} disabled={locked}
        onClick={() => { setLink(null); setError(''); setSource(editor.getHTML().replace(/(<\/(?:p|h[123]|ol|ul|blockquote)>)(?=<)/gi, '$1\n')); }}>&lt;/&gt; HTML</button>}
    </div>
    {source !== null ? <div className="newsletter-rich-source">
      <small>{t.hint}</small>
      <textarea aria-label={t.source} spellCheck={false} value={source} disabled={disabled}
        onChange={event => setSource(event.target.value)} />
      <div className="newsletter-actions">
        <button type="button" className="primary" disabled={disabled} onClick={applySource}>{m.applyPeriod()}</button>
        <button type="button" onClick={() => { setSource(null); setError(''); }}>{m.cancel()}</button>
      </div>
    </div> : <>
      <div className="newsletter-rich-tools" role="group" aria-label={m.formatting()}>
        {([1, 2, 3] as const).map(level => <span key={level}>{tool(m.heading() + ' ' + level, 'H' + level,
          () => editor.chain().focus().toggleHeading({ level }).run(), editor.isActive('heading', { level }))}</span>)}
        {tool(m.bold(), <b>B</b>, () => editor.chain().focus().toggleBold().run(), editor.isActive('bold'))}
        {tool(m.italic(), <i>I</i>, () => editor.chain().focus().toggleItalic().run(), editor.isActive('italic'))}
        {tool(m.underline(), <u>U</u>, () => editor.chain().focus().toggleUnderline().run(), editor.isActive('underline'))}
        {tool(t.strike, <s>S</s>, () => editor.chain().focus().toggleStrike().run(), editor.isActive('strike'))}
        {alignments.map(value => <span key={value}>{tool(t[value],
          <svg width="16" height="14" viewBox="0 0 16 14" stroke="currentColor" strokeWidth="1.6" aria-hidden="true">
            <path d="M0 1h16M0 9h16" /><path transform={`translate(${value === 'left' ? 0 : value === 'center' ? 3 : 6})`} d="M0 5h10M0 13h10" />
          </svg>, () => editor.chain().focus().updateAttributes(block, { textAlign: value }).run(),
          (editor.getAttributes(block).textAlign ?? 'left') === value, !!selected)}</span>)}
        {tool(m.bullets(), '• ☰', () => editor.chain().focus().toggleBulletList().run(), editor.isActive('bulletList'))}
        {tool(m.numbering(), '1. ☰', () => editor.chain().focus().toggleOrderedList().run(), editor.isActive('orderedList'))}
        {tool(m.quote(), '❝', () => editor.chain().focus().toggleBlockquote().run(), editor.isActive('blockquote'))}
        {tool(t.rule, '―', () => editor.chain().focus().setHorizontalRule().run())}
        {tool(m.link(), m.link(), () => setLink(editor.getAttributes('link').href ?? 'https://'), editor.isActive('link'))}
        {tool(m.newsletterUploadPhoto(), '+ ' + m.image(), () => picker.current?.click(), undefined, imageCount(doc) >= 3)}
        <input hidden ref={picker} type="file" accept="image/png,image/jpeg,image/gif,image/webp" multiple onChange={event => {
          void insertFiles(Array.from(event.target.files ?? []), selection.from);
          event.target.value = '';
        }} />
      </div>
      {link !== null && <div className="newsletter-actions newsletter-rich-detail">
        <input aria-label={m.linkAddress()} autoFocus value={link} disabled={locked} onChange={event => setLink(event.target.value)}
          onKeyDown={event => {
            if (event.key === 'Enter') { event.preventDefault(); applyLink(); }
            if (event.key === 'Escape') { setLink(null); setError(''); }
          }} />
        <button type="button" disabled={locked} onClick={applyLink}>{m.applyPeriod()}</button>
        {editor.isActive('link') && <button type="button" disabled={locked} onClick={() => {
          editor.chain().focus().extendMarkRange('link').unsetLink().run(); setLink(null); setError('');
        }}>{t.unlink}</button>}
        <button type="button" onClick={() => { setLink(null); setError(''); }}>{m.cancel()}</button>
      </div>}
      {selected && <div className="newsletter-actions newsletter-rich-detail">
        <label>{m.newsletterAlt()}<input disabled={locked} maxLength={160} value={selected.attrs.alt ?? ''}
          onChange={event => editor.commands.updateAttributes('image', { alt: event.target.value })} /></label>
        {tool(t.up, '↑', () => moveImage(-1), undefined, !imageMove(-1))}
        {tool(t.down, '↓', () => moveImage(1), undefined, !imageMove(1))}
        {tool(m.newsletterRemovePhoto(), m.newsletterRemovePhoto(), () => editor.chain().focus().deleteSelection().run())}
      </div>}
      <EditorContent editor={editor} className="newsletter-rich-canvas" />
      {uploading && <small role="status">{m.uploading()}</small>}
    </>}
    {error && <small role="alert">{error}</small>}
  </div>;
}
