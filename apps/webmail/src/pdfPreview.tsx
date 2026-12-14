import { memo, useEffect, useRef, useState, type RefObject } from 'react';
import type { PDFDocumentLoadingTask, PDFDocumentProxy, PDFPageProxy, RenderTask } from 'pdfjs-dist/types/src/display/api';
import { m } from './paraglide/messages.js';

type PdfRuntime = {
  open(bytes: Uint8Array): PDFDocumentLoadingTask;
  render(page: PDFPageProxy, canvas: HTMLCanvasElement, viewport: ReturnType<PDFPageProxy['getViewport']>): RenderTask;
};
declare global { interface Window { FestappPdfPreview?: PdfRuntime } }
let loadingRuntime: Promise<PdfRuntime> | undefined;
const maxPreviewPages = 2000;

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

function naturalPageSize(page: PDFPageProxy) {
  const natural = page.getViewport({ scale: 1 });
  if (!Number.isFinite(natural.width) || !Number.isFinite(natural.height) || natural.width <= 0 || natural.height <= 0) {
    throw new Error('Invalid PDF page size');
  }
  return natural;
}

export async function pdfThumbnail(blob: Blob, signal: AbortSignal) {
  const bytes = new Uint8Array(await blob.arrayBuffer());
  signal.throwIfAborted();
  const runtime = await loadRuntime();
  signal.throwIfAborted();
  const loading = runtime.open(bytes);
  let render: RenderTask | undefined;
  const destroy = () => loading.destroy().catch(() => undefined);
  const abort = () => { render?.cancel(); void destroy(); };
  signal.addEventListener('abort', abort, { once: true });

  try {
    const pdf = await loading.promise;
    signal.throwIfAborted();
    const page = await pdf.getPage(1);
    signal.throwIfAborted();
    const natural = naturalPageSize(page);
    const viewport = page.getViewport({ scale: Math.min(384 / natural.width, 256 / natural.height) });
    const canvas = document.createElement('canvas');
    canvas.width = Math.max(1, Math.floor(viewport.width));
    canvas.height = Math.max(1, Math.floor(viewport.height));
    render = runtime.render(page, canvas, viewport);
    await render.promise;
    signal.throwIfAborted();
    return await new Promise<Blob | null>((resolve) => canvas.toBlob(resolve));
  } finally {
    signal.removeEventListener('abort', abort);
    if (!signal.aborted) await destroy();
  }
}

type LoadedPdf = { document: PDFDocumentProxy; runtime: PdfRuntime; pageRatio: number };

export function PdfPreview({ bytes, scrollRoot }: { bytes: Uint8Array; scrollRoot: RefObject<HTMLDivElement | null> }) {
  const [pdf, setPdf] = useState<LoadedPdf>();
  const [error, setError] = useState<() => string>();

  useEffect(() => {
    let active = true;
    let task: PDFDocumentLoadingTask | undefined;
    void loadRuntime().then(async (runtime) => {
      if (!active) return;
      task = runtime.open(bytes.slice());
      const document = await task.promise;
      if (!active) return;
      if (document.numPages > maxPreviewPages) {
        setError(() => m.previewTooLarge);
        await task.destroy();
        task = undefined;
        return;
      }
      const { width, height } = naturalPageSize(await document.getPage(1));
      if (active) setPdf({ document, runtime, pageRatio: width / height });
    }).catch(() => { if (active) setError(() => m.previewUnavailable); });
    return () => { active = false; void task?.destroy().catch(() => undefined); };
  }, [bytes]);

  if (error) return <p role="alert">{error()}</p>;
  if (!pdf) return <p role="status">{m.previewLoading()}</p>;
  return <PdfPages pdf={pdf} scrollRoot={scrollRoot} />;
}

function PdfPages({ pdf, scrollRoot }: { pdf: LoadedPdf; scrollRoot: RefObject<HTMLDivElement | null> }) {
  const pages = useRef<HTMLDivElement>(null);
  const [nearby, setNearby] = useState<Set<number>>(() => new Set());
  const [pixelWidth, setPixelWidth] = useState(0);

  useEffect(() => {
    const list = pages.current;
    const root = scrollRoot.current;
    if (!root || !list) return;
    const intersection = new IntersectionObserver((entries) => {
      setNearby((previous) => {
        const next = new Set(previous);
        for (const entry of entries) {
          const number = Number((entry.target as HTMLElement).dataset.pdfPage);
          if (entry.isIntersecting) next.add(number);
          else next.delete(number);
        }
        return next;
      });
    }, { root, rootMargin: '160px 0px' });
    for (const page of list.children) intersection.observe(page);

    const measure = () => setPixelWidth(Math.ceil(list.clientWidth * Math.min(window.devicePixelRatio || 1, 2)));
    const resize = new ResizeObserver(measure);
    resize.observe(list);
    window.addEventListener('resize', measure);
    measure();
    return () => {
      intersection.disconnect();
      resize.disconnect();
      window.removeEventListener('resize', measure);
    };
  }, [pdf, scrollRoot]);

  return <div ref={pages} className="pdf-preview">
    {Array.from({ length: pdf.document.numPages }, (_, index) => {
      const number = index + 1;
      return <PdfPage key={number} pdf={pdf} number={number} pixelWidth={nearby.has(number) ? pixelWidth : 0} />;
    })}
  </div>;
}

const PdfPage = memo(function PdfPage({ pdf, number, pixelWidth }: { pdf: LoadedPdf; number: number; pixelWidth: number }) {
  const [ratio, setRatio] = useState(pdf.pageRatio);
  const [failed, setFailed] = useState(false);
  return <div className="pdf-page" data-pdf-page={number} style={{ aspectRatio: ratio }}>
    {failed ? <p role="alert">{m.previewUnavailable()}</p> :
      pixelWidth > 0 && <PdfCanvas key={pixelWidth} pdf={pdf} number={number} pixelWidth={pixelWidth}
        onSize={setRatio} onError={setFailed} />}
  </div>;
});

function PdfCanvas({ pdf, number, pixelWidth, onSize, onError }: {
  pdf: LoadedPdf; number: number; pixelWidth: number;
  onSize: (ratio: number) => void; onError: (failed: boolean) => void;
}) {
  const canvas = useRef<HTMLCanvasElement>(null);

  useEffect(() => {
    const target = canvas.current;
    if (!target) return;
    let active = true;
    let task: RenderTask | undefined;
    void pdf.document.getPage(number).then(async (page) => {
      if (!active) return;
      const natural = naturalPageSize(page);
      onSize(natural.width / natural.height);
      const scale = Math.min(pixelWidth / natural.width, 2048 / Math.max(natural.width, natural.height));
      const viewport = page.getViewport({ scale });
      target.width = Math.max(1, Math.floor(viewport.width));
      target.height = Math.max(1, Math.floor(viewport.height));
      task = pdf.runtime.render(page, target, viewport);
      await task.promise;
    }).catch(() => { if (active) onError(true); });
    return () => {
      active = false;
      task?.cancel();
      target.width = target.height = 0;
    };
  }, [pdf, number, pixelWidth, onSize, onError]);

  return <canvas ref={canvas} role="img" aria-label={m.previewPdfPage({ page: number, total: pdf.document.numPages })} />;
}
