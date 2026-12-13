import { useEffect, useLayoutEffect, useRef, useState } from 'react';
import { m } from './paraglide/messages.js';
import { MailError } from './notice';
import { MAX_PREVIEW_BYTES, MAX_PREVIEW_TEXT, previewType } from './previewType';
import { PdfPreview } from './pdfPreview';
import type { Attachment, MailApi, Message } from './api';

type Preview = { kind: 'image'; url: string } | { kind: 'text'; content: string; truncated: boolean } | { kind: 'pdf'; bytes: Uint8Array };

function AttachmentPreview({ api, mail, file, close, download }: {
  api: MailApi; mail: Message; file: Attachment; close: () => void; download: () => void;
}) {
  const dialog = useRef<HTMLDialogElement>(null);
  const closeButton = useRef<HTMLButtonElement>(null);
  const [preview, setPreview] = useState<Preview>();
  const [error, setError] = useState<(() => string)>();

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

  return <dialog ref={dialog} className="attachment-dialog" aria-labelledby="attachment-preview-title" onCancel={(event) => { event.preventDefault(); close(); }}>
    <header className="panel-heading"><h2 id="attachment-preview-title">{file.name}</h2><div className="actions">
      <button type="button" onClick={download}>{m.downloadAttachment()}</button>
      <button type="button" className="quiet" ref={closeButton} onClick={close}>{m.close()}</button>
    </div></header>
    <div className="attachment-preview-body">
      {error ? <p role="status">{error()}</p> : !preview ? <p role="status">{m.previewLoading()}</p> :
        preview.kind === 'image' ? <img src={preview.url} alt={file.name} decoding="async"
          onError={() => setError(() => m.previewUnavailable)} onLoad={(event) => {
            if (event.currentTarget.naturalWidth * event.currentTarget.naturalHeight > 24_000_000) setError(() => m.previewTooLarge);
          }} /> : preview.kind === 'text' ? <>{preview.truncated && <p>{m.previewTextLimited()}</p>}<pre>{preview.content}</pre></> :
            <PdfPreview bytes={preview.bytes} />}
    </div>
  </dialog>;
}

export function MessageAttachments({ api, mail, download }: { api: MailApi; mail: Message; download: (file: Attachment) => void }) {
  const [active, show] = useState<Attachment | null>(null);
  return <section className="message-attachments" aria-label={m.attachments()}>
    <ul>{mail.attachments.map((file) => <li key={file.id}>
      <button type="button" className="attachment-open" onClick={() => show(file)}><strong>{file.name}</strong><small>{Math.ceil(file.size / 1024)} kB</small></button>
      <button type="button" className="quiet" aria-label={m.downloadNamedAttachment({ name: file.name })} onClick={() => download(file)}>{m.downloadAttachment()}</button>
    </li>)}</ul>
    {active && <AttachmentPreview key={active.id} api={api} mail={mail} file={active} close={() => show(null)} download={() => download(active)} />}
  </section>;
}
