import { AnnotationMode, getDocument, GlobalWorkerOptions } from './pdf.min.mjs';

const locationOf = (name) => new URL(name, import.meta.url).href;
GlobalWorkerOptions.workerSrc = locationOf('pdf.worker.min.mjs');

Object.defineProperty(window, 'FestappPdfPreview', { value: {
  open(data) {
    return getDocument({
      data, cMapUrl: locationOf('cmaps/'), cMapPacked: true, standardFontDataUrl: locationOf('standard_fonts/'),
      useWasm: false, enableXfa: false, maxImageSize: 16_000_000, stopAtErrors: true,
    });
  },
  render(page, canvas, viewport) {
    return page.render({ canvas, viewport, annotationMode: AnnotationMode.DISABLE });
  },
} });
