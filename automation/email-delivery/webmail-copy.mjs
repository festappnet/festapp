import { readFileSync, writeFileSync } from 'node:fs';

const messages = new URL('../../apps/webmail/messages/', import.meta.url);
const dart = new URL('../../lib/components/organization/organization_webmail_copy.g.dart', import.meta.url);
const header = new URL('../../web_client/src/components/users/webmail_copy.g.js', import.meta.url);
const titles = {};
const entryCopy = {};
const keys = {
  spamEnabled: 'platform_mail_spamEnabled',
  spamPrivacy: 'platform_mail_spamPrivacy',
  budget: 'platform_mail_budget',
  budgetHint: 'platform_mail_budgetHint',
  saveBudget: 'platform_mail_saveBudget',
  estimated: 'platform_mail_estimated',
  reserved: 'platform_mail_reserved',
  classified: 'platform_mail_classified',
  pending: 'platform_mail_pending',
  failures: 'platform_mail_failures',
  skipped: 'platform_mail_skipped',
  tokens: 'platform_mail_tokens',
  latency: 'platform_mail_latency',
  lastFailure: 'platform_mail_lastFailure',
  error_timeout: 'platform_mail_error_timeout',
  error_rate_limit: 'platform_mail_error_rate_limit',
  error_allocation: 'platform_mail_error_allocation',
  error_plan: 'platform_mail_error_plan',
  error_provider: 'platform_mail_error_provider',
  error_invalid: 'platform_mail_error_invalid',
  limitWarning: 'platform_mail_limitWarning',
  exhausted: 'platform_mail_exhausted',
  refreshUsage: 'platform_mail_refreshUsage',

  title: 'platform_mail_title',
  enabled: 'platform_mail_enabled',
  userAccess: 'platform_mail_user_access',
  error: 'platform_mail_settings_error',
  unavailable: 'mobileSessionUnavailable',
  downloadFailed: 'downloadFailed',
  openLinkFailed: 'mobileOpenLinkFailed',
  offlineImages: 'mobileOfflineImages',
  offlineEmpty: 'mobileOfflineEmpty',
  offlineScope: 'mobileOfflineScope',
  noResults: 'noMatchingMessages',
  search: 'search',
  allMailboxes: 'allMailboxes',
  allFolders: 'mobileAllFolders',
  noSubject: 'noSubject',
  inbox: 'folderInbox',
  sent: 'folderSent',
  drafts: 'folderDrafts',
  spam: 'folderSpam',
  archive: 'folderArchive',
  trash: 'folderTrash',
  outbox: 'folderOutbox',
};
const literal = (value) => JSON.stringify(value).replaceAll('$', '\\$');
const entries = ['cs', 'en'].flatMap((locale) => {
  const catalog = JSON.parse(readFileSync(new URL(locale + '.json', messages), 'utf8'));
  titles[locale] = catalog[keys.title];
  entryCopy[locale] = { open: catalog.openWebmail, unavailable: catalog.noMailboxAccess };
  const values = Object.entries(keys).map(([field, key]) => {
    const value = catalog[key];
    if (typeof value !== 'string' || /[{}]/.test(value)) throw new Error(`Expected a plain message for ${locale}/${key}`);
    return `    ${literal(field)}: ${literal(value)},`;
  });
  return [`  ${literal(locale)}: {`, ...values, '  },'];
});
const code = ['// Generated from the Festapp Pošta Paraglide catalog.',
  'const organizationWebmailCopy = <String, Map<String, String>>{', ...entries, '};', ''].join('\n');
const js = ['// Generated from the Festapp Pošta Paraglide catalog.',
  `export const webmailTitles = ${JSON.stringify(titles, null, 2)};`,
  `export const webmailEntryCopy = ${JSON.stringify(entryCopy, null, 2)};`, ''].join('\n');
for (const [file, contents] of [[dart, code], [header, js]]) {
  if (process.argv.includes('--check')) {
    if (readFileSync(file, 'utf8') !== contents) throw new Error('Refresh the platform Pošta copy from the Paraglide catalog.');
  } else writeFileSync(file, contents);
}
