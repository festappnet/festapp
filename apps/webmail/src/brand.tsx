import { createContext, useContext, useState } from 'react';
import { Image } from 'react-native';
import { m } from './paraglide/messages.js';

export const MailBrand = createContext<{ name: string; hasLogo: boolean } | undefined>(undefined);

export function MailBrandLabel({ festappIcon = false }: { festappIcon?: boolean }) {
  const brand = useContext(MailBrand);
  const [unavailable, setUnavailable] = useState(false);
  return <span className="brand">
    {brand?.hasLogo && !unavailable
      ? <img src="/mail-api/brand-logo" alt="" width={34} height={34} onError={() => setUnavailable(true)} />
      : festappIcon
        ? <Image source={require('../../../assets/icons/fstappicon.png')} accessible={false}
          resizeMode="contain" style={{ width: 34, height: 34, borderRadius: 8 }} />
        : <i aria-hidden>✉</i>}
    <span>{brand?.name || m.brand()}</span>
  </span>;
}
