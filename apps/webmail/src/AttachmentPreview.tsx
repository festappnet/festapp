import { useEffect, useLayoutEffect, useRef, useState } from 'react';
import type { ThreadCursor } from './threadReading';
import { senderLabel } from './ReaderActions';
import { m } from './paraglide/messages.js';
import { dialogBackdrop } from './dialogBackdrop';
import { MailError } from './notice';
import { MAX_PREVIEW_BYTES, MAX_PREVIEW_TEXT, previewType } from './previewType';
import { PdfPreview, pdfThumbnail } from './pdfPreview';
import type { Attachment, MailApi, Message } from './api';

type Preview = { kind: 'image'; url: string } | { kind: 'text'; content: string; truncated: boolean } | { kind: 'pdf'; bytes: Uint8Array };
const maxImagePixels = 24_000_000;

async function rasterThumbnail(blob: Blob, mime: string, signal: AbortSignal) {
  const image = blob.slice(0, blob.size, mime);
  if (typeof createImageBitmap !== 'function') return image;
  const bitmap = await createImageBitmap(image);
  try {
    if (signal.aborted || bitmap.width * bitmap.height > maxImagePixels) return null;
    const scale = Math.min(1, 384 / bitmap.width, 256 / bitmap.height);
    if (scale === 1) return image;
    const canvas = document.createElement('canvas');
    canvas.width = Math.max(1, Math.round(bitmap.width * scale));
    canvas.height = Math.max(1, Math.round(bitmap.height * scale));
    const context = canvas.getContext('2d');
    if (!context) return null;
    context.drawImage(bitmap, 0, 0, canvas.width, canvas.height);
    return await new Promise<Blob | null>((resolve) => canvas.toBlob(resolve));
  } finally {
    bitmap.close();
  }
}

type AttachmentSource = Pick<Message, 'id' | 'mailboxId'>;
type AttachmentMessage = AttachmentSource & Pick<Message, 'from' | 'fromName' | 'sentByViewer' | 'date' | 'attachments'>;
type AttachmentPage = { rows: AttachmentMessage[]; next: ThreadCursor | null };

function AttachmentThumbnail({ api, mail, file }: { api: MailApi; mail: AttachmentSource; file: Attachment }) {
  const surface = useRef<HTMLSpanElement>(null);
  const [thumbnail, setThumbnail] = useState<{ kind: 'image' | 'pdf'; url: string }>();

  useEffect(() => {
    const element = surface.current;
    const isCandidate = /^(?:image\/(?:png|jpeg|gif|webp)|application\/pdf)$/i.test(file.type)
      || /\.(?:png|jpe?g|gif|webp|pdf)$/i.test(file.name);
    if (!element || !isCandidate || file.size > MAX_PREVIEW_BYTES) return;

    const controller = new AbortController();
    const { signal } = controller;
    let url: string | undefined;
    const load = async () => {
      const blob = await api.attachment(mail.mailboxId, mail.id, file.id, false, { signal, limit: MAX_PREVIEW_BYTES });
      const type = previewType(file.name, new Uint8Array(await blob.slice(0, 12).arrayBuffer()));
      if (signal.aborted || !type || type.kind === 'text') return;
      const image = type.kind === 'pdf' ? await pdfThumbnail(blob, signal) : await rasterThumbnail(blob, type.mime, signal);
      if (!image || signal.aborted) return;
      url = URL.createObjectURL(image);
      setThumbnail({ kind: type.kind, url });
    };
    const start = () => { void load().catch(() => undefined); };
    const observer = typeof IntersectionObserver === 'undefined' ? undefined : new IntersectionObserver(([entry]) => {
      if (!entry?.isIntersecting) return;
      observer?.disconnect();
      start();
    }, { rootMargin: '96px' });
    if (observer) observer.observe(element);
    else start();

    return () => {
      observer?.disconnect();
      controller.abort();
      if (url) URL.revokeObjectURL(url);
    };
  }, [api, mail.id, mail.mailboxId, file.id, file.name, file.size, file.type]);

  return <span ref={surface} className="attachment-thumbnail" aria-hidden="true">
    {thumbnail ? <img className={thumbnail.kind === 'pdf' ? 'attachment-thumbnail-page' : undefined}
      src={thumbnail.url} alt="" decoding="async" onError={() => setThumbnail(undefined)} onLoad={(event) => {
        if (event.currentTarget.naturalWidth * event.currentTarget.naturalHeight > maxImagePixels) setThumbnail(undefined);
      }} /> :
      <svg focusable="false" width="32" height="32" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" strokeLinejoin="round">
        <path d="M6 3h8l4 4v14H6zM14 3v5h4M9 12h6m-6 4h6" />
      </svg>}
  </span>;
}

function AttachmentPreview({ api, mail, index, select, close, download }: {
  api: MailApi; mail: AttachmentSource & Pick<Message, 'attachments'>; index: number;
  select: (id: string) => void; close: () => void; download: () => void;
}) {
  const file = mail.attachments[index];
  const previous = mail.attachments[index - 1];
  const next = mail.attachments[index + 1];
  const dialog = useRef<HTMLDialogElement>(null);
  const closeButton = useRef<HTMLButtonElement>(null);
  const scrollRoot = useRef<HTMLDivElement>(null);
  const imageArea = useRef<HTMLDivElement>(null);
  const [imageSize, setImageSize] = useState<{ width: number; height: number }>();
  const [canZoom, setCanZoom] = useState(false);
  const [actualSize, setActualSize] = useState(false);
  const [preview, setPreview] = useState<Preview>();
  const [error, setError] = useState<(() => string)>();
  const [previewId, setPreviewId] = useState(file.id);

  if (previewId !== file.id) {
    setPreviewId(file.id);
    setImageSize(undefined);
    setCanZoom(false);
    setActualSize(false);
    setPreview(undefined);
    setError(undefined);
  }

  useLayoutEffect(() => {
    const opener = document.activeElement as HTMLElement | null;
    const element = dialog.current;
    element?.showModal();
    closeButton.current?.focus();
    return () => { element?.close(); if (opener?.isConnected) opener.focus(); };
  }, []);

  useEffect(() => {
    const controller = new AbortController();
    let imageUrl: string | undefined;
    const view = async () => {
      if (file.size > MAX_PREVIEW_BYTES) throw new MailError(m.previewTooLarge);
      const blob = await api.attachment(mail.mailboxId, mail.id, file.id, false, { signal: controller.signal, limit: MAX_PREVIEW_BYTES });
      const type = previewType(file.name, new Uint8Array(await blob.slice(0, 12).arrayBuffer()));
      if (controller.signal.aborted) return;
      if (!type) throw new MailError(m.previewUnsupported);
      if (type.kind === 'image') {
        imageUrl = URL.createObjectURL(blob.slice(0, blob.size, type.mime));
        setPreview({ kind: 'image', url: imageUrl });
      } else if (type.kind === 'pdf') {
        const bytes = new Uint8Array(await blob.arrayBuffer());
        if (!controller.signal.aborted) setPreview({ kind: 'pdf', bytes });
      } else {
        const truncated = blob.size > MAX_PREVIEW_TEXT;
        const content = new TextDecoder('utf-8', { fatal: true }).decode(await blob.slice(0, MAX_PREVIEW_TEXT).arrayBuffer(), { stream: truncated });
        if (/[\u0000-\u0008\u000b\u000c\u000e-\u001f]/.test(content)) throw new MailError(m.previewUnsupported);
        if (!controller.signal.aborted) setPreview({ kind: 'text', content, truncated });
      }
    };
    void view().catch((reason) => {
      if (!controller.signal.aborted) setError(() => reason instanceof MailError ? reason.translate : m.previewUnavailable);
    });
    return () => { controller.abort(); if (imageUrl) URL.revokeObjectURL(imageUrl); };
  }, [api, mail.id, mail.mailboxId, file.id, file.name, file.size]);

  const isImage = !error && preview?.kind === 'image';
  const isPdf = !error && preview?.kind === 'pdf';
  useLayoutEffect(() => {
    const area = imageArea.current;
    if (!area || !imageSize || !isImage) return;
    const observer = new ResizeObserver(() => {
      const larger = imageSize.width > area.clientWidth || imageSize.height > area.clientHeight;
      setCanZoom(larger);
      if (!larger) setActualSize(false);
    });
    observer.observe(area);
    return () => observer.disconnect();
  }, [imageSize, isImage]);

  return <dialog {...dialogBackdrop} ref={dialog} className={`attachment-dialog${isImage ? ' image-dialog' : ''}${isPdf ? ' pdf-dialog' : ''}`}
    aria-labelledby="attachment-preview-title" onCancel={(event) => { event.preventDefault(); close(); }}
    onKeyDown={(event) => {
      if (event.altKey || event.ctrlKey || event.metaKey || event.shiftKey) return;
      if (event.key !== 'ArrowLeft' && event.key !== 'ArrowRight') return;
      if (!previous && !next) return;
      event.preventDefault();
      const target = event.key === 'ArrowLeft' ? previous : next;
      if (target) {
        closeButton.current?.focus();
        select(target.id);
      }
    }}>
    <header className="panel-heading"><h2 id="attachment-preview-title" title={file.name} aria-live="polite">{file.name}</h2><div className="actions">
      {mail.attachments.length > 1 && <div className="attachment-navigation">
        <button type="button" aria-label={m.previousAttachment()} aria-keyshortcuts="ArrowLeft"
          title={m.previousAttachment()} aria-disabled={!previous} onClick={() => previous && select(previous.id)}>←</button>
        <button type="button" aria-label={m.nextAttachment()} aria-keyshortcuts="ArrowRight"
          title={m.nextAttachment()} aria-disabled={!next} onClick={() => next && select(next.id)}>→</button>
      </div>}
      {isImage && canZoom && <button type="button" onClick={() => setActualSize(!actualSize)}>
        {actualSize ? m.fitImage() : '100 %'}
      </button>}
      <button type="button" onClick={download}>{m.downloadAttachment()}</button>
      <button type="button" className="quiet" ref={closeButton} onClick={close}>{m.close()}</button>
    </div></header>
    <div key={file.id} ref={scrollRoot} className="attachment-preview-body" tabIndex={isPdf ? 0 : undefined}
      role={isPdf ? "region" : undefined} aria-label={isPdf ? m.previewPdfDocument() : undefined}>
      {error ? <p role="status">{error()}</p> : !preview ? <p role="status">{m.previewLoading()}</p> :
        preview.kind === 'image' ? <div ref={imageArea} className={actualSize ? 'image-area actual-size' : 'image-area'}
          tabIndex={actualSize ? 0 : undefined}>
          <img src={preview.url} alt={file.name} decoding="async"
            onError={() => setError(() => m.previewUnavailable)} onLoad={({ currentTarget: image }) => {
              if (image.naturalWidth * image.naturalHeight > maxImagePixels) setError(() => m.previewTooLarge);
              else setImageSize({ width: image.naturalWidth, height: image.naturalHeight });
            }} />
        </div> : preview.kind === 'text' ? <>{preview.truncated && <p>{m.previewTextLimited()}</p>}<pre>{preview.content}</pre></> :
            <PdfPreview bytes={preview.bytes} scrollRoot={scrollRoot} />}
    </div>
  </dialog>;
}

export function MessageAttachments({ api, mail, download }: { api: MailApi; mail: AttachmentSource & Pick<Message, 'attachments'>; download: (file: Attachment) => void }) {
  const [activeId, show] = useState<string | null>(null);
  const activeIndex = mail.attachments.findIndex((file) => file.id === activeId);
  const active = mail.attachments[activeIndex];
  return <section className="message-attachments" aria-label={m.attachments()}>
    <ul>{mail.attachments.map((file) => <li key={file.id}>
      <button type="button" className="attachment-open" onClick={() => show(file.id)}>
        <AttachmentThumbnail api={api} mail={mail} file={file} />
        <span className="attachment-details"><strong title={file.name}>{file.name}</strong><small>{Math.ceil(file.size / 1024)} kB</small></span>
      </button>
      <button type="button" className="quiet attachment-download" aria-label={m.downloadNamedAttachment({ name: file.name })}
        title={m.downloadAttachment()} onClick={() => download(file)}>
        <svg aria-hidden="true" focusable="false" width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.75" strokeLinecap="round" strokeLinejoin="round">
          <path d="M12 4v10m-4-4 4 4 4-4M5 16v4h14v-4" />
        </svg>
      </button>
    </li>)}</ul>
    {active && <AttachmentPreview api={api} mail={mail} index={activeIndex} select={show} close={() => show(null)} download={() => download(active)} />}
  </section>;
}

export function ConversationAttachments({ api, mailboxId, threadId, formatDate, download }: {
  api: MailApi; mailboxId: string; threadId: string;
  formatDate: (date?: string) => string;
  download: (source: AttachmentSource, file: Attachment) => void;
}) {
  const [rows, setRows] = useState<AttachmentMessage[]>([]);
  const [next, setNext] = useState<ThreadCursor | null>(null);
  const [request, setRequest] = useState<{ cursor?: ThreadCursor }>({});
  const [status, setStatus] = useState<'loading' | 'loaded' | 'error'>('loading');
  useEffect(() => {
    const controller = new AbortController();
    const { signal } = controller;
    void api.call<AttachmentPage>('thread', {
      mailboxId, threadId, page: true, attachmentsOnly: true, cursor: request.cursor,
    }, signal).then((page) => {
      if (signal.aborted) return;
      if (!Array.isArray(page.rows) || page.rows.some((row) => row.mailboxId !== mailboxId || !Array.isArray(row.attachments))) {
        setStatus('error');
        return;
      }
      setRows((current) => request.cursor ? [...current, ...page.rows] : page.rows);
      setNext(page.next);
      setStatus('loaded');
    }).catch(() => { if (!signal.aborted) setStatus('error'); });
    return () => controller.abort();
  }, [api, mailboxId, threadId, request]);

  return <section className="thread-attachments" aria-label={m.threadAttachments()}>
    {rows.map((mail) => <div key={mail.id}>
      <h3><bdi>{senderLabel(mail)}</bdi> · <time dateTime={mail.date}>{formatDate(mail.date)}</time></h3>
      <MessageAttachments api={api} mail={mail} download={(file) => download(mail, file)} />
    </div>)}
    {status === 'loading' && <p role="status">{m.loading()}</p>}
    {status === 'error' && <p role="alert">{m.threadPageFailed()}</p>}
    {(status === 'error' || next) && <button type="button" className="quiet" disabled={status === 'loading'}
      onClick={() => { setStatus('loading'); setRequest(status === 'error' ? { ...request } : { cursor: next ?? undefined }); }}>
      {status === 'error' ? m.threadRetry() : m.loadMoreAttachments()}
    </button>}
  </section>;
}
