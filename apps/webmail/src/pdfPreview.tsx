import { useEffect, useRef, useState } from 'react';
import type { PDFDocumentLoadingTask, PDFDocumentProxy, PDFPageProxy, RenderTask } from 'pdfjs-dist/types/src/display/api';
import { m } from './paraglide/messages.js';

type PdfRuntime = {
  open(bytes: Uint8Array): PDFDocumentLoadingTask;
  render(page: PDFPageProxy, canvas: HTMLCanvasElement, viewport: ReturnType<PDFPageProxy['getViewport']>): RenderTask;
};
declare global { interface Window { FestappPdfPreview?: PdfRuntime } }
let loadingRuntime: Promise<PdfRuntime> | undefined;

function loadRuntime() {
  if (window.FestappPdfPreview) return Promise.resolve(window.FestappPdfPreview);
  loadingRuntime ??= new Promise<PdfRuntime>((resolve, reject) => {
    const script = document.createElement('script');
    script.type = 'module';
    script.src = '/pdf-preview/renderer.mjs';
    script.onload = () => window.FestappPdfPreview ? resolve(window.FestappPdfPreview) : reject(new Error('PDF renderer missing'));
    script.onerror = () => { script.remove(); reject(new Error('PDF renderer unavailable')); };
    document.head.append(script);
  }).catch((error) => { loadingRuntime = undefined; throw error; });
  return loadingRuntime;
}

export function PdfPreview({ bytes }: { bytes: Uint8Array }) {
  const [pdf, setPdf] = useState<{ document: PDFDocumentProxy; runtime: PdfRuntime }>();
  const [number, selectPage] = useState(1);
  const [failed, setFailed] = useState(false);
  const canvas = useRef<HTMLCanvasElement>(null);

  useEffect(() => {
    let active = true;
    let task: PDFDocumentLoadingTask | undefined;
    void loadRuntime().then(async (runtime) => {
      if (!active) return;
      task = runtime.open(bytes.slice());
      const document = await task.promise;
      if (active) setPdf({ document, runtime });
    }).catch(() => { if (active) setFailed(true); });
    return () => { active = false; void task?.destroy().catch(() => undefined); };
  }, [bytes]);

  useEffect(() => {
    const target = canvas.current;
    if (!pdf || !target || failed) return;
    let active = true;
    let task: RenderTask | undefined;
    void pdf.document.getPage(number).then(async (page) => {
      if (!active) return;
      const natural = page.getViewport({ scale: 1 });
      if (!Number.isFinite(natural.width) || !Number.isFinite(natural.height) || natural.width <= 0 || natural.height <= 0) {
        throw new Error('Invalid PDF page size');
      }
      const width = Math.max(300, target.parentElement?.clientWidth ?? 600);
      const scale = Math.min(width * Math.min(window.devicePixelRatio || 1, 2) / natural.width,
        2048 / Math.max(natural.width, natural.height));
      const viewport = page.getViewport({ scale });
      target.width = Math.max(1, Math.floor(viewport.width));
      target.height = Math.max(1, Math.floor(viewport.height));
      task = pdf.runtime.render(page, target, viewport);
      await task.promise;
    }).catch(() => { if (active) setFailed(true); });
    return () => { active = false; task?.cancel(); };
  }, [pdf, number, failed]);

  if (failed) return <p role="alert">{m.previewUnavailable()}</p>;
  if (!pdf) return <p role="status">{m.previewLoading()}</p>;
  const label = m.previewPdfPage({ page: number, total: pdf.document.numPages });
  return <div className="pdf-preview">
    {pdf.document.numPages > 1 && <div className="actions pdf-pages">
      <button type="button" disabled={number === 1} onClick={() => selectPage(number - 1)}>{m.previous()}</button>
      <output aria-live="polite">{label}</output>
      <button type="button" disabled={number >= pdf.document.numPages} onClick={() => selectPage(number + 1)}>{m.next()}</button>
    </div>}
    <canvas key={number} ref={canvas} role="img" aria-label={label} />
  </div>;
}
