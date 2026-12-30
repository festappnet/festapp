import { memo, useContext, useEffect, useId, useLayoutEffect, useMemo, useRef, useState } from 'react';
import { MailAppearance } from './mailAppearance';
import type { MailImageSettings } from './mailImagePreferences';
import { mobileFestapp, postToMobile } from './mobileFestapp';
import { MailIcon } from './MailIcon';
import { readerDocument } from './markup';
import { m } from './paraglide/messages.js';

const MAX_FRAME_HEIGHT = 32_000;

export const MessageFrame = memo(function MessageFrame({ html, text, images, imageSettings, trustedImageUrls, collapseQuotes, previewRemoteImages }: {
  imageSettings?: MailImageSettings; html: string; text: string; images?: ReadonlyMap<string, string>; trustedImageUrls?: readonly string[];
  collapseQuotes?: boolean; previewRemoteImages?: boolean;
}) {
  const inApp = Boolean(mobileFestapp());
  const mode = useContext(MailAppearance);
  const colorScheme = mode === 'auto' ? 'light dark' : mode;
  const [quoted, setQuoted] = useState(false);
  const frameId = useId();
  const quotes = collapseQuotes ? quoted ? 'shown' : 'hidden' : undefined;
  const message = useMemo(() => readerDocument(html, text, images ?? new Map(), colorScheme, quotes),
    [html, text, images, colorScheme, quotes]);
  const [approved, setApproved] = useState(false);
  const [previewApproved, setPreviewApproved] = useState<ReadonlySet<string>>(() => new Set());
  const preference = imageSettings?.preference;
  const trusted = useMemo(() => new Set(trustedImageUrls), [trustedImageUrls]);
  const hasUntrustedImages = message.remote.some(url => !trusted.has(url));
  const allowUntrusted = preference === 'always' || (preference === 'ask' && approved);
  const canLoad = (url: string) => trusted.has(url) || allowUntrusted || previewApproved.has(url);
  const external = message.remote.some(canLoad);
  const frame = useRef<HTMLIFrameElement>(null);
  const loadedDocument = useRef<Document | null>(null);
  const bodyObserver = useRef<ResizeObserver | null>(null);
  useEffect(() => () => bodyObserver.current?.disconnect(), []);
  // Refresh an already open image frame after a theme change or CID download.
  useLayoutEffect(() => {
    const element = frame.current;
    const doc = loadedDocument.current;
    if (external && element && doc && element.contentDocument === doc) showMessage(element, doc);
  }, [message, external, trusted, allowUntrusted, previewApproved]);
  function showMessage(element: HTMLIFrameElement, doc: Document) {
    if (external && message.page) {
      if (doc.location.pathname !== '/mail-api/image-frame') return;
      const root = doc.importNode(message.page, true);
      // The response enforces its own scriptless policy for this frame only.
      root.querySelector('meta[http-equiv]')?.remove();
      doc.documentElement.replaceWith(root);
      for (const image of root.querySelectorAll<HTMLImageElement>('img[data-remote-index]')) {
        const url = message.remote[Number(image.dataset.remoteIndex)];
        if (!canLoad(url)) {
          image.replaceWith(image.alt);
          continue;
        }
        image.referrerPolicy = 'no-referrer';
        image.onerror = () => image.replaceWith(image.alt);
        image.src = url;
      }
    }
    const body = doc.body;
    if (!body) return;
    // Custom properties do not cross the sandbox boundary. Copy the color expressions
    // so the frame also follows system appearance changes in automatic mode.
    const theme = getComputedStyle(element);
    body.style.setProperty('--reader-ink', theme.getPropertyValue('--reader-ink'));
    body.style.setProperty('--link', theme.getPropertyValue('--link'));
    const root = doc.documentElement;
    bodyObserver.current?.disconnect();
    const measure = () => {
      const contentHeight = Math.ceil(root.getBoundingClientRect().height) + 4;
      const frameHeight = String(Math.min(MAX_FRAME_HEIGHT, Math.max(32, contentHeight)));
      // Keep exceptionally tall imports accessible within the existing height limit.
      root.style.setProperty('overflow-y', contentHeight > MAX_FRAME_HEIGHT ? 'auto' : 'hidden', 'important');
      if (element.height !== frameHeight) element.height = frameHeight;
    };
    measure();
    bodyObserver.current = new ResizeObserver(measure);
    bodyObserver.current.observe(root);
    if (inApp) body.onclick = (click) => {
      const link = (click.target as Element | null)?.closest<HTMLAnchorElement>('a[href]');
      if (!link || !click.isTrusted) return;
      click.preventDefault();
      postToMobile({ type: 'link', href: link.href });
    };
  }
  return <>
    {previewRemoteImages && message.remote.some(url => !canLoad(url)) && <div className="mail-image-prompt">
      <span>{m.remoteImagePrivacy()}</span>
      <button type="button" className="quiet" onClick={() => setPreviewApproved(new Set(message.remote))}>{m.showImages()}</button>
    </div>}
    {imageSettings && preference === 'ask' && !approved && hasUntrustedImages && <div className="mail-image-prompt">
      <span>{m.remoteImagePrivacy()}</span>
      <div className="mail-image-actions">
        <button type="button" onClick={() => setApproved(true)}>{m.showImages()}</button>
        <button type="button" onClick={() => imageSettings.change('always')}>{m.alwaysLoadImages()}</button>
        <button type="button" onClick={() => imageSettings.change('never')}>{m.neverLoadImages()}</button>
      </div>
    </div>}
    <iframe id={frameId} ref={frame} key={external ? 'images' : 'private'} className="mail-body" title={m.messageContent()} sandbox={inApp ? 'allow-same-origin' : 'allow-same-origin allow-popups allow-popups-to-escape-sandbox'} height={160}
      onLoad={({ currentTarget }) => {
        const doc = currentTarget.contentDocument;
        loadedDocument.current = doc;
        if (doc) showMessage(currentTarget, doc);
      }}
      src={external ? '/mail-api/image-frame' : undefined}
      srcDoc={external ? undefined : message.source} />
    {message.hasQuote && <button type="button" className="quiet reader-quote-toggle" aria-controls={frameId}
      aria-expanded={quoted} aria-label={quoted ? m.hideQuotedHistory() : m.showQuotedHistory()}
      title={quoted ? m.hideQuotedHistory() : m.showQuotedHistory()} onClick={() => setQuoted(!quoted)}><MailIcon name="more" /></button>}
  </>;
});
