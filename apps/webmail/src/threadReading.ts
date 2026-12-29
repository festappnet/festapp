import type { Message } from './api';

export type ThreadCursor = { date: string; id: string };
export type ThreadPage = {
  rows: (Omit<Message, 'html' | 'text' | 'attachments'> & { preview: string })[];
  total: number;
  hasAttachments?: boolean;
  targetId?: string | null;
  latestId?: string | null;
  older: ThreadCursor | null;
  newer: ThreadCursor | null;
};

export function threadRows(page: ThreadPage): Message[] {
  return page.rows.map((row) => ({ ...row, html: '', text: '', attachments: [], summaryOnly: true }));
}

export function mergeThreadRows(current: Message[], incoming: Message[]) {
  const rows = new Map(current.map((item) => [item.id, item]));
  for (const item of incoming) {
    const old = rows.get(item.id);
    // Keep bodies (and their existing inline image loads) when only the summary refreshed.
    const next = item.summaryOnly && old && !old.summaryOnly && old.revision === item.revision
      ? { ...old, ...item, html: old.html, text: old.text, attachments: old.attachments, summaryOnly: false }
      : item;
    rows.set(item.id, old && JSON.stringify(old) === JSON.stringify(next) ? old : next);
  }
  return [...rows.values()].sort((a, b) => {
    // All dates in a page are serialized by the same SQL connection. Keep its full
    // timestamp precision so a cursor and a rendered row use the same order.
    const first = (a.date ?? '').replace(/(\.\d+)?(Z|\+00:00)$/, (_all, fraction = '') => (fraction || '.').padEnd(7, '0') + 'Z');
    const second = (b.date ?? '').replace(/(\.\d+)?(Z|\+00:00)$/, (_all, fraction = '') => (fraction || '.').padEnd(7, '0') + 'Z');
    return first < second ? -1 : first > second ? 1 : a.id.localeCompare(b.id);
  });
}

export function conversationPreference(userId: string, setting?: boolean) {
  const key = `festapp-webmail-conversations:${userId}`;
  try {
    if (setting === undefined) return localStorage.getItem(key) !== 'messages';
    localStorage.setItem(key, setting ? 'conversations' : 'messages');
  } catch { /* The choice remains available in the active session. */ }
  return setting ?? true;
}
