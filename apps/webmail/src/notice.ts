import { useState } from 'react';
import { m } from './paraglide/messages.js';

type Message = () => string;

export class MailError extends Error {
  constructor(readonly translate: Message) { super(translate()); }
}

// Retain the message function so existing notices follow language changes.
export function useNotice(initial?: Message) {
  const [message, setMessage] = useState<Message | undefined>(() => initial);
  function show(next?: Message) { setMessage(() => next); }
  function report(reason: unknown) {
    show(reason instanceof MailError ? reason.translate : m.operationFailed);
  }
  return [message?.() ?? '', show, report] as const;
}
