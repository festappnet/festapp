import DOMPurify from 'dompurify';
import { decodeHTMLStrict } from 'entities/decode';
import { webmailPreviewText } from '../../../supabase/functions/_shared/webmailPreviewText';
import type { Attachment } from './api';
import { contentId, contentIdHeader, readerImage, remoteImageUrl } from './readerImages';
import { signatureImage, signatureImageAttribute, type SignatureProfile, type SignatureTemplate } from './signature';
import { filterReaderStyle, hasReaderPalette, readerMedia, readerStylesheet, type ReaderScheme } from './readerStyles';

const allow = {
  ALLOWED_TAGS: ['p', 'div', 'span', 'br', 'b', 'strong', 'i', 'em', 'u', 's', 'a', 'blockquote',
    'ol', 'ul', 'li', 'pre', 'code', 'hr', 'h1', 'h2', 'h3', 'h4', 'table', 'thead', 'tbody', 'tr', 'td', 'th', 'img'],
  ALLOWED_ATTR: ['src', 'alt', 'href', 'title', 'colspan', 'rowspan', 'data-attachment-id'],
  ALLOW_DATA_ATTR: false,
  ADD_URI_SAFE_ATTR: ['data-attachment-id', 'colspan', 'rowspan'],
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

// Parse untrusted markup in a document without a browsing context. Even the
// preview and reply paths must not start image requests before sanitization.
function inertMail(html: string) {
  const page = document.implementation.createHTMLDocument('').documentElement;
  page.innerHTML = html;
  return page;
}

function inertBody(html: string) {
  return inertMail(html).querySelector('body') ?? document.createElement('body');
}

function htmlPreviewText(html: string) {
  if (!html) return '';
  const fragment = DOMPurify.sanitize(inertBody(html), {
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
  return fragment.textContent ?? '';
}

export function messagePreview(text?: string | null, html?: string | null) {
  const preview = oneLine(webmailPreviewText(text, decodeHTMLStrict, () => htmlPreviewText(html ?? '')));
  // CSS can shorten it further if the subject leaves less space.
  return preview.slice(0, 100).replace(/[\ud800-\udbff]$/, '').trimEnd();
}

export function mailMarkup(html: string, imageUrls: ReadonlyMap<string, string>, removeMissing: boolean) {
  const fragment = DOMPurify.sanitize(inertBody(html), { ...allow, RETURN_DOM_FRAGMENT: true });
  if (!fragment) return '';
  resolveResources(fragment, imageUrls, removeMissing);
  const root = document.createElement('div');
  root.append(fragment);
  return root.innerHTML;
}

const draftAllow = {
  ...allow, ADD_ATTR: [signatureImageAttribute, 'width'],
  ADD_URI_SAFE_ATTR: [...allow.ADD_URI_SAFE_ATTR, signatureImageAttribute, 'width'],
};

function fragmentMarkup(fragment: DocumentFragment) {
  // Even a detached element in the live document can start image requests.
  const root = document.implementation.createHTMLDocument('').createElement('div');
  root.append(fragment);
  return root.innerHTML;
}

function checkImageWidth(image: HTMLImageElement) {
  const width = Number(image.getAttribute('width'));
  if (!Number.isInteger(width) || width < 1 || width > 320) image.removeAttribute('width');
}

// Only presentation attributes go here. URL-bearing attributes continue through
// the link and image checks, including on clipboard and reopened draft content.
const sourceLayout = ['align', 'valign', 'bgcolor', 'border', 'cellpadding', 'cellspacing', 'height', 'nowrap', 'dir'];
const sourceAllow = {
  ...draftAllow,
  ADD_ATTR: [...draftAllow.ADD_ATTR, 'style', ...sourceLayout],
  ADD_URI_SAFE_ATTR: [...draftAllow.ADD_URI_SAFE_ATTR, ...sourceLayout],
};

function sourceFragment(html: string) {
  const fragment = DOMPurify.sanitize(inertBody(html), { ...sourceAllow, RETURN_DOM_FRAGMENT: true })
    || document.createDocumentFragment();
  filterInlineStyles(fragment);
  return fragment;
}

export function signatureContent(html: string) {
  const fragment = sourceFragment(html);
  for (const element of fragment.querySelectorAll('[data-attachment-id]')) element.removeAttribute('data-attachment-id');
  let hasImage = false;
  for (const image of fragment.querySelectorAll('img')) {
    if (keepLinkedImage(image)) continue;
    if (hasImage || !signatureImage(image.getAttribute('src') ?? '')) {
      image.remove();
      continue;
    }
    hasImage = true;
    image.setAttribute(signatureImageAttribute, '1');
    checkImageWidth(image);
  }
  secureLinks(fragment);
  const text = sourcePlainText(fragment);
  return { html: fragmentMarkup(fragment), text };
}

function keepLinkedImage(image: HTMLImageElement) {
  const url = remoteImageUrl(image.getAttribute('src') ?? '');
  if (!url) return false;
  image.setAttribute('src', url);
  image.removeAttribute(signatureImageAttribute);
  image.removeAttribute('data-attachment-id');
  return true;
}

export function signatureMarkup(html: string) {
  return signatureContent(html).html;
}

function keepDraftSignatureImage(image: HTMLImageElement) {
  return image.getAttribute(signatureImageAttribute) === '1' && signatureImage(image.getAttribute('src') ?? '');
}

export function draftMarkup(html: string, imageUrls: ReadonlyMap<string, string>) {
  const fragment = DOMPurify.sanitize(inertBody(html), { ...draftAllow, RETURN_DOM_FRAGMENT: true });
  if (!fragment) return '';
  resolveResources(fragment, imageUrls, false, true);
  return fragmentMarkup(fragment);
}

export function pendingSignatureImage(html: string) {
  const fragment = document.createElement('template');
  fragment.innerHTML = html;
  const image = fragment.content.querySelector<HTMLImageElement>(`img[${signatureImageAttribute}="1"]`);
  if (!image) return null;
  const data = signatureImage(image.getAttribute('src') ?? '');
  if (!data) return null;
  return { data, alt: image.alt, src: image.getAttribute('src')! };
}

function escapeAttribute(value: string) { return escapeText(value).replace(/"/g, '&quot;'); }

export function templateSignature(template: SignatureTemplate | undefined, profile: SignatureProfile | null | undefined, address: string, photo?: string | null) {
  if (!template || template === 'off' || !profile) return { text: '', html: '' };
  const name = profile.name?.trim();
  const organization = profile.organization.trim();
  const image = template === 'portrait' && photo && signatureImage(photo)
    ? `<img src="${photo}" ${signatureImageAttribute}="1" alt="" width="72">` : '';
  const person = name ? (template === 'portrait' ? `<h3><em>${escapeText(name)}</em></h3>` : `<p><strong>${escapeText(name)}</strong></p>`) : '';
  const contact = address ? `<a href="mailto:${escapeAttribute(address)}">${escapeText(address)}</a>` : '';
  const details = [escapeText(organization), contact].filter(Boolean).join('<br>');
  return {
    text: [name, organization, address].filter(Boolean).join('\n'),
    html: image + person + (details ? `<p>${details}</p>` : ''),
  };
}

function resolveResources(fragment: ParentNode, imageUrls: ReadonlyMap<string, string>, removeMissing: boolean, keepSignature = false) {
  for (const image of fragment.querySelectorAll('img')) {
    if (keepSignature && keepDraftSignatureImage(image)) continue;
    const cid = image.getAttribute('src')?.match(/^cid:(.+)$/i)?.[1];
    const url = cid && imageUrls.get(contentId(cid));
    if (url) image.setAttribute('src', url);
    else if (removeMissing) image.remove();
    else if (cid && image.hasAttribute('data-attachment-id')) image.setAttribute('src', pendingImage);
    else image.removeAttribute('src');
  }
  secureLinks(fragment);
}

function secureLinks(fragment: ParentNode) {
  for (const link of fragment.querySelectorAll('a')) {
    link.setAttribute('target', '_blank');
    link.setAttribute('rel', 'noopener noreferrer');
  }
}

// These presentational attributes are values, not URLs. DOMPurify otherwise
// applies the editor's strict URI expression to numeric widths and colors too.
const layoutAttributes = [
  'align', 'valign', 'bgcolor', 'border', 'cellpadding', 'cellspacing', 'width', 'height',
  'nowrap', 'text', 'color', 'face', 'size', 'dir', 'lang', 'hidden', 'start', 'type', 'media',
  'colspan', 'rowspan', 'span', 'hspace', 'vspace', 'role',
];

function trailingReplyQuote(body: HTMLElement) {
  const sources = [...body.querySelectorAll('blockquote[type="cite"], .gmail_quote')];
  return sources.find((element) => {
    // Common reply markup can wrap the quote in one or more layout elements.
    // Keep quotes in the middle of a message fully visible.
    for (let node: Element | null = element; node && node !== body; node = node.parentElement) {
      for (let following = node.nextSibling; following; following = following.nextSibling) {
        if (following.textContent?.trim() || (following instanceof Element &&
          (following.matches('img, hr, table') || following.querySelector('img, hr, table')))) return false;
      }
    }
    const before = body.ownerDocument.createRange();
    before.setStart(body, 0);
    before.setEndBefore(element);
    const leading = before.cloneContents();
    return Boolean(leading.textContent?.trim() || leading.querySelector('img, table'));
  });
}

function plainReplyHistory(text: string) {
  const lines = text.split(/\r?\n/);
  const first = lines.findIndex((line, index) => index > 0 && /^>/.test(line) &&
    /^(On .+ wrote:|Dne .+ napsal(?:a)?:)$/iu.test(lines[index - 1].trim()) &&
    lines.slice(index).every((rest) => !rest.trim() || /^>/.test(rest)));
  if (first < 1 || !lines.slice(0, first - 1).some((line) => line.trim())) return undefined;
  return lines.slice(0, first - 1).join('\n').trimEnd();
}

// This document is exclusively for the sandboxed reader. Never insert it into
// the application DOM or copy its CSS into replies and the editable composer.
export function readerDocument(html: string, text: string, imageUrls: ReadonlyMap<string, string>, scheme: ReaderScheme, quotes?: 'shown' | 'hidden') {
  const plainLead = quotes && !html ? plainReplyHistory(text) : undefined;
  const page = DOMPurify.sanitize(inertMail(html || textMarkup(quotes === 'hidden' && plainLead !== undefined ? plainLead : text)), {
    ...allow, WHOLE_DOCUMENT: true, RETURN_DOM: true,
    ADD_TAGS: ['style', 'center', 'font', 'small', 'big', 'sub', 'sup', 'del', 'ins', 'strike', 'mark',
      'h5', 'h6', 'section', 'article', 'header', 'footer', 'address', 'figure', 'figcaption', 'caption',
      'tfoot', 'colgroup', 'col', 'dl', 'dt', 'dd', 'abbr', 'wbr', 'bdi', 'bdo'],
    ADD_ATTR: ['class', 'style', 'id', ...layoutAttributes],
    ADD_URI_SAFE_ATTR: [...allow.ADD_URI_SAFE_ATTR, ...layoutAttributes],
    ADD_FORBID_CONTENTS: ['noscript', 'template'],
  });
  const head = page instanceof HTMLElement && page.querySelector('head');
  if (!head) return { source: textMarkup(text), page: null, remote: [], hasQuote: false };
  const body = page.querySelector('body');
  const quote = quotes && body ? trailingReplyQuote(body) : undefined;
  const hasQuote = Boolean(quote) || plainLead !== undefined;
  if (quotes === 'hidden') quote?.remove();
  const legacyPalette = '[bgcolor], [color], body[text]';
  let hasPalette = page.matches(legacyPalette) || !!page.querySelector(legacyPalette);
  for (const element of [page, ...page.querySelectorAll<HTMLElement>('[style]')]) {
    filterReaderStyle(element.style);
    hasPalette ||= hasReaderPalette(element.style);
  }
  // Measure the document's content even when a sender sets html or body to
  // height: 100% !important in the email's stylesheet or inline styles.
  for (const element of [page, page.querySelector('body')]) {
    element?.style.setProperty('height', 'auto', 'important');
    element?.style.setProperty('min-height', '0', 'important');
    element?.style.setProperty('max-height', 'none', 'important');
  }
  // The reader sizes its iframe to the content. The frame must not create
  // a vertical scrollbar before its first measurement or while images reflow.
  page.style.setProperty('overflow-y', 'hidden', 'important');
  for (const style of page.querySelectorAll('style')) {
    if (style.media) style.media = readerMedia(style.media, scheme);
    const stylesheet = readerStylesheet(style.textContent ?? '', scheme);
    style.textContent = stylesheet.css;
    hasPalette ||= stylesheet.hasPalette;
  }
  secureLinks(page);
  // Widths in mail templates are preferred sizes. Keep fixed tables and
  // inline images within the reader even when a sender sets a minimum width.
  for (const element of page.querySelectorAll<HTMLElement>('table, img')) {
    element.style.setProperty('min-width', '0', 'important');
    element.style.setProperty('max-width', 'min(100%, 100vw)', 'important');
    if (element instanceof HTMLImageElement) element.style.setProperty('height', 'auto', 'important');
  }
  const remote: string[] = [];
  for (const image of page.querySelectorAll('img')) {
    const resource = readerImage(image.getAttribute('src') ?? '', imageUrls);
    if (resource?.local) {
      image.setAttribute('src', resource.local);
    } else if (resource?.remote) {
      image.removeAttribute('src');
      image.setAttribute('data-remote-index', String(remote.push(resource.remote) - 1));
    } else {
      image.replaceWith(image.alt);
    }
  }
  // Layout and typography alone can use the app theme. Authored foregrounds
  // and backgrounds may assume a light canvas, so give them matching defaults.
  const defaults = hasPalette
    ? ':where(html) { color: #202124; background-color: #fff } :where(a) { color: #1558b0 }'
    : ':where(body) { color: var(--reader-ink,CanvasText) } :where(a) { color: var(--link,LinkText) }';
  head.insertAdjacentHTML('afterbegin', `<meta charset="utf-8"><meta name="referrer" content="no-referrer">
    <meta name="color-scheme" content="${scheme}">
    <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'; form-action 'none'; base-uri 'none'">
    <style>
      :root { color-scheme: ${scheme} }
      :where(body) { display: flow-root; font: 16px/1.55 system-ui; overflow-wrap: anywhere; margin: 0 }
      :where(body > :first-child) { margin-block-start: 0 }
      :where(body > :last-child) { margin-block-end: 0 }
      :where(pre) { white-space: pre-wrap }
      ${defaults}
      ${html ? '' : 'body > p { max-width: 76ch }'}
    </style>`);
  const blocked = remote.length ? page.cloneNode(true) as HTMLElement : page;
  for (const image of blocked.querySelectorAll<HTMLImageElement>('img[data-remote-index]')) {
    image.replaceWith(image.alt);
  }
  return { source: '<!doctype html>' + blocked.outerHTML, page, remote, hasQuote };
}

function filterInlineStyles(fragment: DocumentFragment) {
  for (const element of fragment.querySelectorAll<HTMLElement>('[style]')) {
    filterReaderStyle(element.style);
    const style = element.style.cssText;
    if (style) element.setAttribute('style', style);
    else element.removeAttribute('style');
  }
}

function composedFragment(html: string, attachments: Attachment[], source = false) {
  const fragment = source ? sourceFragment(html)
    : DOMPurify.sanitize(inertBody(html), { ...draftAllow, RETURN_DOM_FRAGMENT: true });
  if (!fragment) return document.createDocumentFragment();
  let hasSignatureImage = false;
  for (const image of fragment.querySelectorAll('img')) {
    if (source && keepLinkedImage(image)) continue;
    if (!hasSignatureImage && keepDraftSignatureImage(image)) {
      hasSignatureImage = true;
      checkImageWidth(image);
      continue;
    }
    image.removeAttribute(signatureImageAttribute);
    const id = image.getAttribute('data-attachment-id');
    const cid = source ? image.getAttribute('src')?.match(/^cid:(.+)$/i)?.[1] : undefined;
    const attachment = cid ? attachments.find((item) => item.cid === contentId(cid)) : attachments.find((item) => item.id === id);
    if (!attachment?.cid) image.remove();
    else {
      image.setAttribute('src', `cid:${attachment.cid}`);
      image.setAttribute('data-attachment-id', attachment.id);
    }
  }
  return fragment;
}

export function composedMarkup(html: string, attachments: Attachment[]) {
  return fragmentMarkup(composedFragment(html, attachments));
}

export function composedHtmlSource(source: string, attachments: Attachment[]) {
  const fragment = composedFragment(source, attachments, true);
  const text = sourcePlainText(fragment);
  return { html: fragmentMarkup(fragment), text };
}

function sourcePlainText(root: ParentNode) {
  const parts: string[] = [];
  let separator = '';
  function append(text: string) {
    if (!text) return;
    if (parts.length) parts.push(separator);
    parts.push(text);
    separator = '';
  }
  function visit(node: Node) {
    if (node.nodeType === Node.TEXT_NODE) {
      const text = node.textContent ?? '';
      if (!separator && /^\s/u.test(text)) separator = ' ';
      append(text.trim().replace(/\s+/gu, ' '));
      if (!separator && /\s$/u.test(text)) separator = ' ';
    } else if (node instanceof Element) {
      if (node.matches('[aria-hidden="true" i]') || (node instanceof HTMLElement &&
        (node.style.display === 'none' || node.style.visibility === 'hidden'))) return;
      const block = node.matches('br, p, div, li, pre, blockquote, h1, h2, h3, h4, tr');
      if (block) separator = '\n';
      if (node.matches('pre')) append(node.textContent ?? '');
      else if (node.matches('tr')) append(Array.from(node.children, sourcePlainText).join('\t'));
      else if (node.matches('img')) {
        const alt = node.getAttribute('alt')?.trim();
        if (alt) {
          separator ||= ' ';
          append(alt);
          separator = ' ';
        }
      } else if (node.matches('a[href]')) {
        const label = sourcePlainText(node);
        const href = node.getAttribute('href') ?? '';
        const destination = /^(https?:\/\/|mailto:)/i.test(href) ? href.replace(/^mailto:/i, '') : '';
        append(label);
        if (destination && !label.includes(destination)) {
          if (label) separator = ' ';
          append(label ? `(${destination})` : destination);
        }
      } else node.childNodes.forEach(visit);
      if (block) separator = '\n';
    }
  }
  root.childNodes.forEach(visit);
  return parts.join('');
}

export function htmlSourceImage(attachment: Attachment) {
  const image = document.createElement('img');
  image.setAttribute('src', `cid:${attachment.cid}`);
  image.setAttribute('alt', attachment.name);
  return image.outerHTML;
}

export function needsHtmlSource(html: string) {
  return Boolean(html && inertBody(html).querySelector(
    ['table', 'img[src^="https://" i]', '[style]', '[title]:not(img)', '[width]:not(img)',
      ...sourceLayout.map(name => `[${name}]`)].join(','),
  ));
}

export function hasHtmlSourceContent(html: string) {
  return Boolean(html && inertBody(html).querySelector('img, table, hr'));
}

export function bindHtmlSourceSignature(html: string, attachment: Attachment) {
  const body = inertBody(html);
  const image = body.querySelector(`img[${signatureImageAttribute}="1"]`);
  if (!image || !attachment.cid) return null;
  image.removeAttribute(signatureImageAttribute);
  image.setAttribute('src', `cid:${attachment.cid}`);
  image.setAttribute('data-attachment-id', attachment.id);
  return body.innerHTML;
}

export function copyMailContent(html: string, originals: Attachment[], copies: ReadonlyMap<string, Attachment>) {
  const fragment = sourceFragment(html);
  for (const element of fragment.querySelectorAll(`[${signatureImageAttribute}]`)) element.removeAttribute(signatureImageAttribute);
  const byCid = new Map(originals.flatMap((file) => file.cid ? [[contentIdHeader(file.cid), copies.get(file.id)] as const] : []));
  for (const image of fragment.querySelectorAll('img')) {
    if (keepLinkedImage(image)) continue;
    const cid = image.getAttribute('src')?.match(/^cid:(.+)$/i)?.[1];
    const copy = cid && byCid.get(contentId(cid));
    if (!copy || !copy.cid) image.remove();
    else {
      image.setAttribute('src', `cid:${copy.cid}`);
      image.setAttribute('data-attachment-id', copy.id);
    }
  }
  const text = sourcePlainText(fragment);
  return { html: fragmentMarkup(fragment), text };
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

export function replyContent(signature: Body, attribution: string, original: Body): Body {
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
    html: `<p></p>${signature.html}${citation}${textMarkup(attribution)}${safe || textMarkup(plain)}</blockquote>`,
    text: `${signature.text}\n\n> ${attribution}\n> ${plain.replace(/\r?\n/g, '\n> ')}`,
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
