import { m } from './paraglide/messages.js';
import { escapeText } from './markup';
import type { LoginOrganization, MailApi, Message } from './api';
import { MailError } from './notice';

export type NoticeMailbox = { name: string; address: string };

export function mailboxNotice(tenant: LoginOrganization, mailboxes: NoticeMailbox[], test = false) {
  const name = tenant.brandName || tenant.name;
  const subject = test ? m.mailboxNoticeTestSubject({ name }) : m.mailboxNoticeSubject({ name });
  const title = m.mailboxNoticeSubject({ name });
  const intro = m.mailboxNoticeIntro();
  const instructions = [m.mailboxNoticeSignIn(), m.mailboxNoticeChoose()];
  const links = [
    { label: m.mailboxNoticeWeb(), url: tenant.mailOrigin },
    { label: m.mailboxNoticeApp(), url: tenant.appOrigin },
    { label: 'App Store', url: tenant.iosStoreUrl },
    { label: 'Google Play', url: tenant.androidStoreUrl },
  ].filter((link): link is { label: string; url: string } => {
    if (!link.url) return false;
    try {
      const url = new URL(link.url);
      return url.protocol === 'https:' && !url.username && !url.password;
    } catch { return false; }
  });
  const unique = [...new Map(mailboxes.map((item) => [item.address, item])).values()];
  const rows = unique.map((item) => item.name && item.name !== item.address ? item.name + ' · ' + item.address : item.address);
  const p = (value: string) => '<p>' + escapeText(value) + '</p>';
  const list = (tag: 'ol' | 'ul', values: string[]) =>
    '<' + tag + '>' + values.map((value) => '<li>' + escapeText(value) + '</li>').join('') + '</' + tag + '>';
  const appGuide = m.mailboxNoticeAppGuide();
  return {
    subject,
    text: [title, intro, rows.map((row) => '• ' + row).join('\n'),
      instructions.map((step, index) => (index + 1) + '. ' + step).join('\n'),
      links.map(({ label, url }) => label + ' — ' + url).join('\n'), appGuide].filter(Boolean).join('\n\n'),
    html: '<h1>' + escapeText(title) + '</h1>' + p(intro) + list('ul', rows) + list('ol', instructions) +
      links.map(({ label, url }) => '<p><a href="' + escapeText(url).replaceAll('"', '&quot;') + '">' +
        escapeText(label) + '</a></p>').join('') + p(appGuide),
  };
}

export async function queueMailboxNotice(api: Pick<MailApi, 'call'>, draft: Message) {
  const saved = await api.call<Message | { conflict: true; current: Message | null }>('save', draft);
  const current = 'conflict' in saved ? saved.current : saved;
  if (!current || current.id !== draft.id || current.mailboxId !== draft.mailboxId ||
      current.from !== draft.from || current.subject !== draft.subject || current.html !== draft.html ||
      current.text !== draft.text || current.to.length !== 1 || current.to[0] !== draft.to[0] ||
      current.cc.length || current.bcc.length) throw new MailError(m.permissionsChanged);
  if (current.folder === 'outbox' || current.folder === 'sent') return current;
  if (current.folder !== 'drafts') throw new MailError(m.permissionsChanged);
  const sent = await api.call<Message | { conflict: true }>('send', { mailboxId: current.mailboxId, id: current.id, revision: current.revision });
  if ('conflict' in sent || !['outbox', 'sent'].includes(sent.folder)) throw new MailError(m.operationFailed);
  return sent;
}
