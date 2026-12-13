import { imageContentType } from './raster';

export const MAX_PREVIEW_BYTES = 28 * 1024 * 1024;
export const MAX_PREVIEW_TEXT = 256 * 1024;

export function previewType(name: string, header: Uint8Array) {
  const image = imageContentType(header);
  if (image) return { kind: 'image', mime: image } as const;
  const magic = new TextDecoder().decode(header.slice(0, 5));
  if (magic === '%PDF-') return { kind: 'pdf' } as const;
  return /\.(?:txt|csv|tsv|log|md|json)$/i.test(name) ? { kind: 'text' } as const : null;
}
