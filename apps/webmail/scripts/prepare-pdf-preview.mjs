import { cpSync, mkdirSync } from 'node:fs';

const viewer = new URL('../public/pdf-preview/', import.meta.url);
const distribution = new URL('../node_modules/pdfjs-dist/', import.meta.url);
mkdirSync(viewer, { recursive: true });
for (const name of ['pdf.min.mjs', 'pdf.worker.min.mjs']) {
  cpSync(new URL(`legacy/build/${name}`, distribution), new URL(name, viewer));
}
for (const name of ['cmaps', 'standard_fonts', 'LICENSE']) {
  cpSync(new URL(name, distribution), new URL(name, viewer), { recursive: true });
}
cpSync(new URL('./pdf-preview-runtime.mjs', import.meta.url), new URL('renderer.mjs', viewer));
