import { imageContentType } from './raster';

export const SIGNATURE_IMAGE_BYTES = 192 * 1024;
export const SIGNATURE_HTML_BYTES = 300_000;
export const SIGNATURE_IMAGE_ACCEPT = 'image/png,image/jpeg,image/gif';
export const signatureImageAttribute = 'data-signature-image';

export type SignatureTemplate = 'off' | 'classic' | 'portrait';
export type SignatureProfile = { name?: string | null; organization: string };

export function signatureImage(src: string) {
  const match = /^data:(image\/(?:png|jpeg|gif));base64,([A-Za-z0-9+/]+={0,2})$/.exec(src);
  if (!match || match[2].length > SIGNATURE_IMAGE_BYTES * 4 / 3) return null;
  try {
    const bytes = Uint8Array.from(atob(match[2]), (char) => char.charCodeAt(0));
    return imageContentType(bytes) === match[1] ? { bytes, type: match[1] } : null;
  } catch { return null; }
}

export function signatureFile(image: NonNullable<ReturnType<typeof signatureImage>>, alt: string) {
  const extension = image.type === 'image/jpeg' ? 'jpg' : image.type.split('/')[1];
  const name = alt.replace(/[^\p{L}\p{N}_. -]/gu, '').trim().slice(0, 100) || 'signature';
  return new File([new Uint8Array(image.bytes).buffer],
    name.toLowerCase().endsWith('.' + extension) ? name : name + '.' + extension, { type: image.type });
}
