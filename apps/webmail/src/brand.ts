import { createContext, useContext } from 'react';
import { m } from './paraglide/messages.js';

export const MailBrand = createContext<string | undefined>(undefined);

export function useMailBrand() {
  return useContext(MailBrand) || m.brand();
}
