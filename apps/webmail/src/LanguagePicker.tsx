import { createContext, useContext, useEffect, useState } from 'react';
import { m } from './paraglide/messages.js';
import { mobileFestapp } from './mobileFestapp';
import { baseLocale, getLocale, isLocale, overwriteGetLocale, type Locale } from './paraglide/runtime.js';

const storageKey = 'festapp-mail/locale';
export const ChangeLocale = createContext<(locale: Locale) => void>(() => {});

export function applyLocale(value: unknown) {
  const locale = isLocale(value) ? value : baseLocale;
  overwriteGetLocale(() => locale);
  return locale;
}

export function initialMailLocale(search: string, mobile: boolean, readBrowserLocale: () => string | null) {
  if (mobile) return applyLocale(new URLSearchParams(search).get('language'));
  try { return applyLocale(readBrowserLocale()); }
  catch { return applyLocale(baseLocale); }
}

export function useDocumentLocale() {
  const mobile = Boolean(mobileFestapp());
  const [locale, setLocale] = useState(() => initialMailLocale(
    location.search, mobile, () => localStorage.getItem(storageKey),
  ));

  useEffect(() => {
    document.documentElement.lang = locale;
  }, [locale]);

  return (next: Locale) => {
    if (mobile) return;
    setLocale(applyLocale(next));
    try { localStorage.setItem(storageKey, next); }
    catch { /* The active tab keeps its language when storage is disabled. */ }
  };
}

export function LanguagePicker() {
  const change = useContext(ChangeLocale);
  if (mobileFestapp()) return null;
  return <select className="language-picker" aria-label={m.language()} value={getLocale()}
    onChange={({ target }) => { if (isLocale(target.value)) change(target.value); }}>
    <option value="cs" lang="cs">{m.czech()}</option>
    <option value="en" lang="en">{m.english()}</option>
  </select>;
}
