import { createContext, useContext, useState } from 'react';
import { m } from './paraglide/messages.js';

export const MailBrand = createContext<{ name: string; hasLogo: boolean } | undefined>(undefined);

export function MailBrandLabel() {
  const brand = useContext(MailBrand);
  const [unavailable, setUnavailable] = useState(false);
  return <span className="brand">
    {brand?.hasLogo && !unavailable
      ? <img src="/mail-api/brand-logo" alt="" width={34} height={34} onError={() => setUnavailable(true)} />
      : <i aria-hidden>✉</i>}
    <span>{brand?.name || m.brand()}</span>
  </span>;
}
