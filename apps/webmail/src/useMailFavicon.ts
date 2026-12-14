import { useContext, useLayoutEffect } from 'react';
import { MailBrand } from './brand';

const envelope = 'data:image/svg+xml,' + encodeURIComponent(
  '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64"><rect x="2" y="9" width="60" height="46" rx="8" fill="Highlight"/><path d="M7 16L32 35L57 16" stroke="HighlightText" stroke-width="5" fill="none"/></svg>',
);

export function unreadBadge(mailboxes: readonly { id: string }[], counts?: ReadonlyMap<string, number>) {
  if (!counts) return '';
  const total = mailboxes.reduce((sum, mailbox) => sum + (counts.get(mailbox.id) ?? 0), 0);
  return total > 99 ? '99+' : total > 0 ? String(total) : '';
}

export function useMailFavicon(mailboxes: readonly { id: string }[], counts?: ReadonlyMap<string, number>) {
  const hasLogo = useContext(MailBrand)?.hasLogo;
  const badge = unreadBadge(mailboxes, counts);

  useLayoutEffect(() => {
    let base = document.head.querySelector<HTMLLinkElement>('link[rel~="icon"]');
    if (!base) {
      base = document.createElement('link');
      base.rel = 'icon';
      base.href = hasLogo ? '/mail-api/brand-logo' : envelope;
      document.head.append(base);
    }
    if (!badge) return;
    const icon = base;
    const original = ['href', 'type', 'sizes'].map((name) => [name, icon.getAttribute(name)] as const);
    const image = new Image(64, 64);
    image.onload = () => {
      const canvas = document.createElement('canvas');
      canvas.width = canvas.height = 64;
      const ctx = canvas.getContext('2d');
      if (!ctx) return;
      ctx.drawImage(image, 0, 0, 58, 58);
      const width = [0, 38, 48, 62][badge.length];
      ctx.beginPath();
      ctx.roundRect(63 - width, 25, width, 38, 19);
      const theme = getComputedStyle(document.documentElement);
      ctx.fillStyle = 'Highlight';
      ctx.fillStyle = theme.getPropertyValue('--mail-primary').trim() || 'Highlight';
      ctx.fill();
      ctx.strokeStyle = 'Canvas';
      ctx.lineWidth = 2;
      ctx.stroke();
      ctx.font = 'bold 32px system-ui, sans-serif';
      ctx.textAlign = 'center';
      ctx.textBaseline = 'middle';
      ctx.fillStyle = 'HighlightText';
      ctx.fillStyle = theme.getPropertyValue('--mail-on-primary').trim() || 'HighlightText';
      ctx.fillText(badge, 63 - width / 2, 45, width - 6);
      // Swap the existing icon so the browser has a single favicon candidate.
      icon.type = 'image/png';
      icon.sizes.value = '64x64';
      icon.href = canvas.toDataURL('image/png');
      icon.dataset.mailUnread = badge;
    };
    image.onerror = () => { image.onerror = null; image.src = envelope; };
    const source = new URL(base.href);
    image.src = source.origin === location.origin || source.protocol === 'data:' ? source.href : envelope;
    return () => {
      image.onload = image.onerror = null;
      if (!icon.hasAttribute('data-mail-unread')) return;
      for (const [name, value] of original) {
        if (value === null) icon.removeAttribute(name);
        else icon.setAttribute(name, value);
      }
      delete icon.dataset.mailUnread;
    };
  }, [badge, hasLogo]);
}
