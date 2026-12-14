import { createContext } from 'react';
import { mailStorage, mobileFestapp } from './mobileFestapp';
import { readMailColorMode, type MailColorMode } from './theme';

const storageKey = 'theme';

export const MailAppearance = createContext<MailColorMode>('auto');
export const ChangeMailAppearance = createContext<(mode: MailColorMode) => void>(() => {});

function appearanceStorage(linked: boolean) {
  return linked && !mobileFestapp() ? sessionStorage : mailStorage();
}

export function readMailAppearance(linked: boolean) {
  try { return readMailColorMode(appearanceStorage(linked).getItem(storageKey)); }
  catch { return undefined; }
}

export function writeMailAppearance(linked: boolean, mode: MailColorMode) {
  try { appearanceStorage(linked).setItem(storageKey, mode); }
  catch { /* The preference still applies in the current document. */ }
}
