import { MailSelect } from './MailSelect';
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
  return <MailSelect className="language-picker" label={m.language()} value={getLocale()}
    onChange={(locale) => { if (isLocale(locale)) change(locale); }}
    options={[{ value: 'cs', label: m.czech(), lang: 'cs' }, { value: 'en', label: m.english(), lang: 'en' }]} />;
}
