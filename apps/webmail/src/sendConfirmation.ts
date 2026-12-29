import type { MailApi, Message } from './api';

type Submission = Pick<Message, 'id' | 'mailboxId' | 'revision' | 'status'>;
export type SendReceipt = Omit<Submission, 'status'> & { status: 'pending' | 'scheduled' | 'sent' };

export function submissionReceipt({ id, mailboxId, revision, status }: Submission): SendReceipt | undefined {
  switch (status) {
    case 'queued': case 'retry': return { id, mailboxId, revision, status: 'pending' };
    case 'sent': case 'delivered': return { id, mailboxId, revision, status: 'sent' };
    case 'scheduled': return { id, mailboxId, revision, status };
  }
}

// Sending is asynchronous. Follow this submission independently of the reader,
// without resubmitting a message or watching scheduled mail indefinitely.
export function watchSubmission(api: Pick<MailApi, 'call'>, submitted: SendReceipt, signal: AbortSignal,
  finish: (confirmation?: SendReceipt) => void) {
  const { id, mailboxId, revision } = submitted;
  let timer: ReturnType<typeof setTimeout>;
  let attempts = 0;

  function poll() {
    if (signal.aborted) return;
    if (attempts >= 12) return finish();
    const delay = Math.min(1000 * 2 ** attempts++, 15_000);
    timer = setTimeout(async () => {
      let item: Submission;
      try {
        item = await api.call<Submission>('get', { mailboxId, id }, signal);
      } catch {
        // A failed status read is never proof of a send. Retry within the same budget.
        return poll();
      }
      if (signal.aborted) return;
      if (item?.id !== id || item.mailboxId !== mailboxId || item.revision !== revision) return finish();
      const receipt = submissionReceipt(item);
      if (receipt?.status === 'pending') poll();
      else finish(receipt);
    }, delay);
  }

  signal.addEventListener('abort', () => clearTimeout(timer), { once: true });
  poll();
}
