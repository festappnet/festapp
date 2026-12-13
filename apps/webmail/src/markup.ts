import DOMPurify from 'dompurify';
import type { Attachment } from './api';

const allow = {
  ALLOWED_TAGS: ['p', 'div', 'span', 'br', 'b', 'strong', 'i', 'em', 'u', 's', 'a', 'blockquote',
    'ol', 'ul', 'li', 'pre', 'code', 'hr', 'h1', 'h2', 'h3', 'h4', 'table', 'thead', 'tbody', 'tr', 'td', 'th', 'img'],
  ALLOWED_ATTR: ['src', 'alt', 'href', 'title', 'colspan', 'rowspan', 'data-attachment-id'],
  ALLOW_DATA_ATTR: false,
  ADD_URI_SAFE_ATTR: ['data-attachment-id'],
  ALLOWED_URI_REGEXP: /^(?:(?:https?|mailto|cid):)/i,
};
const pendingImage = 'data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7';

export function escapeText(text: string) {
  return text.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
}

export function textMarkup(text: string) {
  return `<p>${escapeText(text).replace(/\n/g, '<br>')}</p>`;
}

export function mailMarkup(html: string, imageUrls: ReadonlyMap<string, string>, removeMissing: boolean) {
  const fragment = DOMPurify.sanitize(html, { ...allow, RETURN_DOM_FRAGMENT: true });
  if (!fragment) return '';
  for (const image of fragment.querySelectorAll('img')) {
    const cid = image.getAttribute('src')?.match(/^cid:(.+)$/i)?.[1];
    const url = cid && imageUrls.get(cid.replace(/^<|>$/g, ''));
    if (url) image.setAttribute('src', url);
    else if (removeMissing) image.remove();
    else if (cid && image.hasAttribute('data-attachment-id')) image.setAttribute('src', pendingImage);
    else image.removeAttribute('src');
  }
  for (const link of fragment.querySelectorAll('a')) {
    link.setAttribute('target', '_blank');
    link.setAttribute('rel', 'noopener noreferrer');
  }
  const root = document.createElement('div');
  root.append(fragment);
  return root.innerHTML;
}

export function composedMarkup(html: string, attachments: Attachment[]) {
  const fragment = DOMPurify.sanitize(html, { ...allow, RETURN_DOM_FRAGMENT: true });
  if (!fragment) return '';
  for (const image of fragment.querySelectorAll('img')) {
    const attachment = attachments.find((item) => item.id === image.getAttribute('data-attachment-id'));
    if (!attachment?.cid) image.remove();
    else image.setAttribute('src', `cid:${attachment.cid}`);
  }
  const root = document.createElement('div');
  root.append(fragment);
  return root.innerHTML;
}

export function copyMailMarkup(html: string, originals: Attachment[], copies: ReadonlyMap<string, Attachment>) {
  const fragment = DOMPurify.sanitize(html, { ...allow, RETURN_DOM_FRAGMENT: true });
  if (!fragment) return '';
  const byCid = new Map(originals.filter((file) => file.cid).map((file) => [file.cid, copies.get(file.id)]));
  for (const image of fragment.querySelectorAll('img')) {
    const cid = image.getAttribute('src')?.match(/^cid:(.+)$/i)?.[1]?.replace(/^<|>$/g, '');
    const copy = cid && byCid.get(cid);
    if (!copy || !copy.cid) image.remove();
    else {
      image.setAttribute('src', `cid:${copy.cid}`);
      image.setAttribute('data-attachment-id', copy.id);
    }
  }
  const root = document.createElement('div');
  root.append(fragment);
  return root.innerHTML;
}

export function asDataUrl(blob: Blob): Promise<string> {
  return new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onerror = reject;
    reader.onload = () => resolve(String(reader.result));
    reader.readAsDataURL(blob);
  });
}
