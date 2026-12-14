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

const previewBreaks = ['br', 'hr', 'p', 'div', 'blockquote', 'li', 'pre', 'h1', 'h2', 'h3', 'h4',
  'h5', 'h6', 'section', 'article', 'center', 'td', 'th', 'tr'];

function oneLine(text: string) {
  return text.replace(/[\u00ad\u200b\ufeff]/g, '').replace(/\s+/gu, ' ').trim();
}

export function messagePreview(text?: string | null, html?: string | null) {
  let preview = oneLine(text ?? '');
  if (!preview && html) {
    const fragment = DOMPurify.sanitize(html, {
      ...allow, ADD_TAGS: previewBreaks, ALLOWED_ATTR: ['hidden', 'aria-hidden', 'style'],
      ADD_FORBID_CONTENTS: ['noscript', 'template'], RETURN_DOM_FRAGMENT: true,
    });
    if (!fragment) return '';
    for (const element of fragment.querySelectorAll('[hidden], [aria-hidden="true" i], [style]')) {
      const style = element.getAttribute('style') ?? '';
      if (element.matches('[hidden], [aria-hidden="true" i]') ||
        /(?:^|;)\s*(?:display\s*:\s*none|visibility\s*:\s*hidden|mso-hide\s*:\s*all)\s*(?:!\s*important\s*)?(?:;|$)/i.test(style)) {
        element.remove();
      }
    }
    for (const element of fragment.querySelectorAll(previewBreaks.join(','))) {
      element.before(' ');
      element.after(' ');
    }
    preview = oneLine(fragment.textContent ?? '');
  }
  // CSS can shorten it further if the subject leaves less space.
  return preview.slice(0, 100).replace(/[\ud800-\udbff]$/, '').trimEnd();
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

// This marker is emitted only for reply history. Ordinary editor blockquotes and
// old, unsplit drafts remain editable. Both MIME alternatives keep the quote.
const citation = '<blockquote type="cite">';
type Body = { html: string; text: string };

export function replyContent(signature: string, attribution: string, original: Body): Body {
  // Replies don't copy attachments. Remove CID images and external resources.
  const safe = original.html ? mailMarkup(original.html, new Map(), true) : '';
  let plain = original.text || '';
  if (!plain && safe) {
    const fragment = document.createElement('template');
    fragment.innerHTML = safe;
    for (const node of fragment.content.querySelectorAll('br, p, div, li, tr')) node.after('\n');
    plain = fragment.content.textContent?.trim() || '';
  }
  return {
    html: `<p></p>${signature ? textMarkup(signature) : ''}${citation}${textMarkup(attribution)}${safe || textMarkup(plain)}</blockquote>`,
    text: `${signature}\n\n> ${attribution}\n> ${plain.replace(/\r?\n/g, '\n> ')}`,
  };
}

export function splitReply(draft: Body & { replyToId?: string }) {
  const htmlStart = draft.replyToId ? draft.html?.indexOf(citation) : -1;
  const textStart = draft.text?.lastIndexOf('\n\n> ');
  if (htmlStart < 0 || textStart < 0 || !draft.html.endsWith('</blockquote>')) {
    return { body: draft, quote: null };
  }
  return {
    body: { html: draft.html.slice(0, htmlStart), text: draft.text.slice(0, textStart) },
    quote: { html: draft.html.slice(htmlStart), text: draft.text.slice(textStart) },
  };
}
