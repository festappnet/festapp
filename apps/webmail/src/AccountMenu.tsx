import { useContext, useEffect, useId, useRef, type MouseEvent } from 'react';
import type { AccountProfile } from './api';
import { exactAppOrigin } from './festappSession';
import { LanguagePicker } from './LanguagePicker';
import { ChangeMailAppearance, MailAppearance } from './mailAppearance';
import { m } from './paraglide/messages.js';

export function AccountMenu({ profile, organization, appOrigin, inApp, signOut, offlineImages, changeOfflineImages, mailHref, onNavigate }: {
  profile?: AccountProfile | null; organization?: string; appOrigin?: string; inApp?: boolean; signOut: () => void;
  mailHref?: string; onNavigate?: (event: MouseEvent<HTMLAnchorElement>) => void;
  offlineImages?: boolean; changeOfflineImages?: (enabled: boolean) => void;
}) {
  const menu = useRef<HTMLDetailsElement>(null);
  const summary = useRef<HTMLElement>(null);
  const appearance = useContext(MailAppearance);
  const changeAppearance = useContext(ChangeMailAppearance);
  const appearanceGroup = useId();
  const name = profile?.name || '';
  const email = profile?.email || '';
  const names = name.trim().split(/\s+/u).filter(Boolean);
  const initials = names.length > 1
    ? [names[0], names.at(-1)!].map((part) => Array.from(part)[0]).join('').toLocaleUpperCase()
    : Array.from(names[0] || email)[0]?.toLocaleUpperCase() ?? '•';
  const app = appOrigin ? exactAppOrigin(appOrigin) : null;

  useEffect(() => {
    function dismiss(event: PointerEvent) {
      if (menu.current?.open && event.target instanceof Node && !menu.current.contains(event.target)) menu.current.open = false;
    }
    document.addEventListener('pointerdown', dismiss);
    return () => document.removeEventListener('pointerdown', dismiss);
  }, []);

  return <details className="account-menu" ref={menu} onKeyDown={(event) => {
    if (event.key === 'Escape' && menu.current?.open) {
      event.preventDefault();
      menu.current.open = false;
      summary.current?.focus();
    }
  }}>
    <summary ref={summary} aria-label={m.accountMenu()} title={m.accountMenu()}><span className="account-avatar" aria-hidden>{initials}</span></summary>
    <div className="account-panel">
      <header className="account-summary">
        <span className="account-avatar" aria-hidden>{initials}</span>
        <div><strong>{name || email || m.accountMenu()}</strong>
          {name && email && <small>{email}</small>}
          {organization && <small>{organization}</small>}
        </div>
      </header>
      <div className="account-actions">
        {mailHref && <a className="account-action account-link" href={mailHref} onClick={onNavigate}>{m.openMail()}<span aria-hidden>›</span></a>}
        {app && <a className="account-action account-link" href={app} onClick={onNavigate}>{m.openFestapp()}<span aria-hidden>›</span></a>}
        {!inApp && <label className="account-language"><span>{m.language()}</span><LanguagePicker /></label>}
        <fieldset className="account-appearance">
          <legend>{m.appearance()}</legend>
          <div className="appearance-options">
            {(['dark', 'auto', 'light'] as const).map((mode) => <label key={mode}>
              <input className="mail-sr-only" type="radio" name={appearanceGroup} value={mode}
                checked={mode === appearance} onChange={() => changeAppearance(mode)} />
              <span>{mode === 'dark' ? m.appearanceDark() : mode === 'light' ? m.appearanceLight() : m.appearanceAuto()}</span>
            </label>)}
          </div>
        </fieldset>
        {offlineImages !== undefined && changeOfflineImages && <label className="check account-action">
          <input type="checkbox" checked={offlineImages} onChange={(event) => changeOfflineImages(event.target.checked)} />
          {m.mobileOfflineImages()}
        </label>}
        <button className="quiet account-action" type="button" onClick={signOut}>{inApp ? m.mobileCloseMail() : m.signOut()}</button>
      </div>
    </div>
  </details>;
}
