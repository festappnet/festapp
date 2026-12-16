import { createContext } from 'react';
import { readMailColorMode, type MailColorMode } from './theme';

export const mailAppearanceKey = 'festapp-webmail-appearance';

export const MailAppearance = createContext<MailColorMode>('auto');
export const ChangeMailAppearance = createContext<(mode: MailColorMode) => void>(() => {});

export function readMailAppearance(legacyPopup: boolean): MailColorMode {
  try {
    const saved = readMailColorMode(localStorage.getItem(mailAppearanceKey));
    if (saved) return saved;
    const legacy = legacyPopup ? readMailColorMode(sessionStorage.getItem('theme')) : undefined;
    return legacy ?? readMailColorMode(localStorage.getItem('theme')) ?? 'auto';
  } catch { return 'auto'; }
}

export function writeMailAppearance(mode: MailColorMode) {
  try { localStorage.setItem(mailAppearanceKey, mode); }
  catch { /* The preference still applies in the current document. */ }
}
