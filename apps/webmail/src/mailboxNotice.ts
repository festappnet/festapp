import { getLocale } from './paraglide/runtime.js';
import { m } from './paraglide/messages.js';
import { escapeText } from './markup';
import type { LoginOrganization, MailApi, Message } from './api';
import { MailError } from './notice';

export type NoticeMailbox = { name: string; address: string };

function safeUrl(value?: string) {
  if (!value) return;
  try {
    const url = new URL(value);
    if (url.protocol === 'https:' && !url.username && !url.password) return url;
  } catch { /* Omit malformed links. */ }
}

export function noticeGuide(tenant: LoginOrganization) {
  const guide = tenant.mailboxNoticeGuide;
  const origin = safeUrl(tenant.mailOrigin)?.origin;
  if (getLocale() !== 'cs' || !guide || !origin || !/^https:\/\/[a-z0-9.-]+(:[0-9]+)?$/.test(origin) ||
      guide.login !== origin + '/mailbox-guide/av-cs-login.png' ||
      guide.mailbox !== origin + '/mailbox-guide/av-cs-mailbox.png') return;
  return guide;
}

export function mailboxNotice(tenant: LoginOrganization, mailboxes: NoticeMailbox[], test = false) {
  const name = tenant.brandName || tenant.name;
  const title = m.mailboxNoticeSubject({ name });
  const intro = m.mailboxNoticeIntro();
  const guide = noticeGuide(tenant);
  const steps = [
    { text: m.mailboxNoticeSignIn({ name }), src: guide?.login, alt: m.mailboxNoticeLoginImage(), width: 260 },
    { text: m.mailboxNoticeChoose(), src: guide?.mailbox, alt: m.mailboxNoticeMailboxImage(), width: 560 },
  ];
  const web: { label: string; url: string | undefined } = { label: m.mailboxNoticeWeb(), url: tenant.mailOrigin };
  const apps = [
    { label: m.mailboxNoticeApp(), url: tenant.appOrigin },
    { label: 'App Store', url: tenant.iosStoreUrl },
    { label: 'Google Play', url: tenant.androidStoreUrl },
  ];
  const unique = [...new Map(mailboxes.map((item) => [item.address, item])).values()];
  const rows = unique.map((item) => item.name && item.name !== item.address ? item.name + ' · ' + item.address : item.address);
  const attr = (value: string) => escapeText(value).replaceAll('"', '&quot;');
  const p = (value: string) => '<p>' + escapeText(value) + '</p>';
  const link = ({ label, url }: typeof web) => url && safeUrl(url)
    ? '<p><a href="' + attr(url) + '">' + escapeText(label) + '</a></p>' : '';
  const plainLink = ({ label, url }: typeof web) => url && safeUrl(url) ? label + ' - ' + url : '';
  const appGuide = m.mailboxNoticeAppGuide();
  const content = '<h1>' + escapeText(title) + '</h1>' + p(intro) +
    '<ul>' + rows.map((row) => '<li>' + escapeText(row) + '</li>').join('') + '</ul>' + link(web) +
    steps.map(({ text, src, alt, width }, i) => p((i + 1) + '. ' + text) + (src
      ? '<img src="' + attr(src) + '" width="' + width + '" style="max-width:100%;height:auto" alt="' + attr(alt) + '">'
      : '')).join('') + p(appGuide) + apps.map(link).join('');
  const wrapper = tenant.mailboxNoticeWrapper;
  const slot = '{{content}}';
  return {
    subject: test ? m.mailboxNoticeTestSubject({ name }) : title,
    text: [title, intro, rows.map((row) => '• ' + row).join('\n'), plainLink(web),
      ...steps.map(({ text, src, alt }, i) => (i + 1) + '. ' + text + (src ? '\n' + alt + ' - ' + src : '')),
      appGuide, ...apps.map(plainLink)].filter(Boolean).join('\n\n'),
    html: wrapper?.split(slot).length === 2 ? wrapper.replace(slot, () => content) : content,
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
