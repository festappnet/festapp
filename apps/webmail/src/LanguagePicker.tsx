import { createContext, useContext, useEffect, useState } from 'react';
import { m } from './paraglide/messages.js';
import { baseLocale, getLocale, isLocale, overwriteGetLocale, type Locale } from './paraglide/runtime.js';

const storageKey = 'festapp-mail/locale';
export const ChangeLocale = createContext<(locale: Locale) => void>(() => {});

export function applyLocale(value: unknown) {
  const locale = isLocale(value) ? value : baseLocale;
  overwriteGetLocale(() => locale);
  return locale;
}

export function useDocumentLocale() {
  const [locale, setLocale] = useState(() => {
    try { return applyLocale(localStorage.getItem(storageKey)); }
    catch { return applyLocale(baseLocale); }
  });

  useEffect(() => {
    document.documentElement.lang = locale;
    document.title = m.brand();
  }, [locale]);

  return (next: Locale) => {
    setLocale(applyLocale(next));
    try { localStorage.setItem(storageKey, next); }
    catch { /* The active tab keeps its language when storage is disabled. */ }
  };
}

export function LanguagePicker() {
  const change = useContext(ChangeLocale);
  return <select className="language-picker" aria-label={m.language()} value={getLocale()}
    onChange={({ target }) => { if (isLocale(target.value)) change(target.value); }}>
    <option value="cs" lang="cs">{m.czech()}</option>
    <option value="en" lang="en">{m.english()}</option>
  </select>;
}
