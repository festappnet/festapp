import { createContext } from 'react';
import type { MailColorMode } from './theme';

export const MailAppearance = createContext<MailColorMode>('auto');
