import { memo, useContext, useEffect, useLayoutEffect, useMemo, useRef, useState } from 'react';
import { MailAppearance } from './mailAppearance';
import type { MailImageSettings } from './mailImagePreferences';
import { mobileFestapp, postToMobile } from './mobileFestapp';
import { readerDocument } from './markup';
import { m } from './paraglide/messages.js';

export const MessageFrame = memo(function MessageFrame({ html, text, images, imageSettings }: {
  imageSettings?: MailImageSettings; html: string; text: string; images?: ReadonlyMap<string, string>;
}) {
  const inApp = Boolean(mobileFestapp());
  const mode = useContext(MailAppearance);
  const colorScheme = mode === 'auto' ? 'light dark' : mode;
  const message = useMemo(() => readerDocument(html, text, images ?? new Map(), colorScheme),
    [html, text, images, colorScheme]);
  const [approved, setApproved] = useState(false);
  const preference = imageSettings?.preference;
  const hasRemoteImages = message.remote.length > 0;
  const external = hasRemoteImages && (preference === 'always' || (preference === 'ask' && approved));
  const frame = useRef<HTMLIFrameElement>(null);
  const [height, setHeight] = useState(160);
  const bodyObserver = useRef<ResizeObserver | null>(null);
  useEffect(() => () => bodyObserver.current?.disconnect(), []);
  // Refresh an already open image frame after a theme change or CID download.
  useLayoutEffect(() => {
    if (external && frame.current) showMessage(frame.current);
  }, [message, external]);
  function showMessage(element: HTMLIFrameElement) {
    const doc = element.contentDocument;
    if (!doc) return;
    if (external && message.page) {
      if (doc.location.pathname !== '/mail-api/image-frame') return;
      const root = doc.importNode(message.page, true);
      // The response enforces its own scriptless policy for this frame only.
      root.querySelector('meta[http-equiv]')?.remove();
      doc.documentElement.replaceWith(root);
      for (const image of root.querySelectorAll<HTMLImageElement>('img[data-remote-index]')) {
        image.referrerPolicy = 'no-referrer';
        image.onerror = () => image.replaceWith(image.alt);
        image.src = message.remote[Number(image.dataset.remoteIndex)];
      }
    }
    const body = doc.body;
    if (!body) return;
    // Custom properties do not cross the sandbox boundary. Copy the color expressions
    // so the frame also follows system appearance changes in automatic mode.
    const theme = getComputedStyle(element);
    body.style.setProperty('--reader-ink', theme.getPropertyValue('--reader-ink'));
    body.style.setProperty('--link', theme.getPropertyValue('--link'));
    // Keep ordinary long messages in the reader scroll flow, including after reflow.
    // Bound exceptionally large imported mail so a single frame cannot grow indefinitely.
    bodyObserver.current?.disconnect();
    const measure = () => setHeight(Math.min(32_000, Math.max(32, Math.ceil(body.ownerDocument.documentElement.getBoundingClientRect().height) + 4)));
    measure();
    bodyObserver.current = new ResizeObserver(measure);
    bodyObserver.current.observe(body.ownerDocument.documentElement);
    if (inApp) body.onclick = (click) => {
      const link = (click.target as Element | null)?.closest<HTMLAnchorElement>('a[href]');
      if (!link || !click.isTrusted) return;
      click.preventDefault();
      postToMobile({ type: 'link', href: link.href });
    };
  }
  return <>
    {imageSettings && preference === 'ask' && !approved && hasRemoteImages && <div className="mail-image-prompt">
      <span>{m.remoteImagePrivacy()}</span>
      <div className="mail-image-actions">
        <button type="button" onClick={() => setApproved(true)}>{m.showImages()}</button>
        <button type="button" onClick={() => imageSettings.change('always')}>{m.alwaysLoadImages()}</button>
        <button type="button" onClick={() => imageSettings.change('never')}>{m.neverLoadImages()}</button>
      </div>
    </div>}
    <iframe ref={frame} key={external ? 'images' : 'private'} className="mail-body" title={m.messageContent()} sandbox={inApp ? 'allow-same-origin' : 'allow-same-origin allow-popups allow-popups-to-escape-sandbox'} height={height} onLoad={(event) => showMessage(event.currentTarget)}
      src={external ? '/mail-api/image-frame' : undefined}
      srcDoc={external ? undefined : message.source} />
  </>;
});
