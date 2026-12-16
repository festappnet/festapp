import type { Message } from './api';

export type MailListSnapshot = { rows: Message[]; total?: number };

const MAX_PAGES = 12;
const MAX_AGE_MS = 60_000;

// Owned by the signed-in desk. Navigation can reuse a recent result while
// useMailRefresh checks the same query against the server.
export class MailListCache {
  private pages = new Map<string, { snapshot: MailListSnapshot; unreadOnly: boolean; expiresAt: number }>();
  private version = 0;

  get revision() { return this.version; }

  read(key: string) {
    const page = this.pages.get(key);
    if (!page) return;
    this.pages.delete(key);
    if (page.expiresAt <= Date.now()) return;
    this.pages.set(key, page);
    return page.snapshot;
  }

  write(key: string, snapshot: MailListSnapshot, unreadOnly: boolean, revision: number) {
    if (revision !== this.version) return;
    this.pages.delete(key);
    this.pages.set(key, { snapshot, unreadOnly, expiresAt: Date.now() + MAX_AGE_MS });
    if (this.pages.size > MAX_PAGES) this.pages.delete(this.pages.keys().next().value!);
  }

  clear() {
    this.version++;
    this.pages.clear();
  }

  updateRead(mailboxId: string, ids: string[], read: boolean) {
    this.version++;
    for (const [key, page] of this.pages) {
      // A read filter can change membership, page boundaries and totals.
      if (page.unreadOnly) {
        this.pages.delete(key);
      } else {
        const { snapshot } = page;
        page.snapshot = { ...snapshot, rows: snapshot.rows.map((row) =>
          row.mailboxId === mailboxId && ids.includes(row.id) ? { ...row, read } : row) };
      }
    }
  }
}
