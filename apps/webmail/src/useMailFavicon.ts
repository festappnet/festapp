import { useContext, useLayoutEffect } from 'react';
import { MailBrand } from './brand';

const envelope = 'data:image/svg+xml,' + encodeURIComponent(
  '<svg xmlns="http://www.w3.org/2000/svg" width="64" height="64" viewBox="0 0 64 64"><rect x="2" y="9" width="60" height="46" rx="8" fill="Highlight"/><path d="M7 16L32 35L57 16" stroke="HighlightText" stroke-width="5" fill="none"/></svg>',
);

export function unreadBadge(mailboxes: readonly { id: string }[], counts?: ReadonlyMap<string, number>) {
  if (!counts) return '';
  const total = mailboxes.reduce((sum, mailbox) => sum + (counts.get(mailbox.id) ?? 0), 0);
  return total > 99 ? '99+' : total > 0 ? String(total) : '';
}

const iconSize = 16;
const smallDigits = {
  '0': [7, 5, 5, 5, 7],
  '1': [2, 6, 2, 2, 7],
  '2': [7, 1, 7, 4, 7],
  '3': [7, 1, 7, 1, 7],
  '4': [5, 5, 7, 1, 1],
  '5': [7, 4, 7, 1, 7],
  '6': [7, 4, 7, 5, 7],
  '7': [7, 1, 2, 2, 2],
  '8': [7, 5, 7, 5, 7],
  '9': [7, 5, 7, 1, 7],
  '+': [0, 2, 7, 2, 0],
} as const;
const largeDigitRows = [0, 1, 1, 2, 3, 3, 4] as const;

export function drawUnreadFavicon(canvas: HTMLCanvasElement, logo: HTMLImageElement, badge: string, pixelRatio: number) {
  const scale = Math.min(3, Math.max(1, Math.ceil(pixelRatio)));
  canvas.width = canvas.height = iconSize * scale;
  const ctx = canvas.getContext('2d');
  if (!ctx) return false;

  ctx.scale(scale, scale);
  ctx.imageSmoothingQuality = 'high';
  const compact = badge.length > 1;
  const logoBox = (!compact ? 13 : badge.length === 2 ? 11 : 10) - 0.6;
  const fit = logoBox / Math.max(logo.naturalWidth, logo.naturalHeight);
  const width = logo.naturalWidth * fit;
  const height = logo.naturalHeight * fit;
  const logoX = compact ? (iconSize - width) / 2 : (logoBox - width) / 2;
  ctx.drawImage(logo, logoX, (logoBox - height) / 2, width, height);

  // Reserve more of the logo when there is room for a corner badge.
  ctx.font = `700 ${badge.length === 3 ? 7.8 : 9.3}px Arial, sans-serif`;
  ctx.textAlign = 'center';
  ctx.textBaseline = 'alphabetic';
  const text = ctx.measureText(badge);
  const badgeWidth = Math.min(15, Math.max(7.5, Math.ceil(text.width + 3)));
  const top = 6.85;
  const bottom = 15.65;
  const left = iconSize - badgeWidth;
  const right = 15.65;
  ctx.beginPath();
  ctx.roundRect(left, top, right - left, bottom - top, 2.5);
  ctx.fillStyle = '#182733';
  ctx.fill();
  ctx.lineWidth = 0.65;
  ctx.strokeStyle = '#f6f9fc';
  ctx.stroke();

  const center = (left + right) / 2;
  ctx.fillStyle = '#ffffff';
  if (scale === 1) {
    // Repeat the vertical strokes to keep the larger glyphs legible on a 16px grid.
    const start = Math.round(center - (badge.length * 4 - 1) / 2);
    Array.from(badge).forEach((character, index) => {
      const rows = smallDigits[character as keyof typeof smallDigits];
      largeDigitRows.forEach((row, y) => {
        for (let x = 0; x < 3; x++) {
          if (rows[row] & (4 >> x)) ctx.fillRect(start + index * 4 + x, 8 + y, 1, 1);
        }
      });
    });
  } else {
    const baseline = (top + bottom + text.actualBoundingBoxAscent - text.actualBoundingBoxDescent) / 2;
    ctx.fillText(badge, center, baseline, right - left - 1.5);
  }
  return true;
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
      if (!drawUnreadFavicon(canvas, image, badge, window.devicePixelRatio)) return;
      // Swap the existing icon so the browser has a single favicon candidate.
      icon.type = 'image/png';
      icon.sizes.value = `${canvas.width}x${canvas.height}`;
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
