import { memo, useContext, useEffect, useMemo, useRef, useState } from 'react';
import { MailAppearance } from './mailAppearance';
import { mobileFestapp, postToMobile } from './mobileFestapp';
import { readerDocument } from './markup';
import { m } from './paraglide/messages.js';

export const MessageFrame = memo(function MessageFrame({ html, text, images }: {
  html: string; text: string; images?: ReadonlyMap<string, string>;
}) {
  const inApp = Boolean(mobileFestapp());
  const mode = useContext(MailAppearance);
  const colorScheme = mode === 'auto' ? 'light dark' : mode;
  const source = useMemo(() => readerDocument(html, text, images ?? new Map(), colorScheme),
    [html, text, images, colorScheme]);
  const [height, setHeight] = useState(160);
  const bodyObserver = useRef<ResizeObserver | null>(null);
  useEffect(() => () => bodyObserver.current?.disconnect(), []);
  function showHeight(event: React.SyntheticEvent<HTMLIFrameElement>) {
    const body = event.currentTarget.contentDocument?.body;
    if (!body) return;
    // Custom properties do not cross the sandbox boundary. Copy the color expressions
    // so the frame also follows system appearance changes in automatic mode.
    const theme = getComputedStyle(event.currentTarget);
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
  return <iframe className="mail-body" title={m.messageContent()} sandbox={inApp ? 'allow-same-origin' : 'allow-same-origin allow-popups allow-popups-to-escape-sandbox'} height={height} onLoad={showHeight}
    srcDoc={source} />;
});
