import { readFileSync, statSync, writeFileSync } from 'node:fs';

const [inputFile, outputFile] = process.argv.slice(2);
const organizationId = Number(process.env.BACKEND_ACTIVATION_CANONICAL_ORGANIZATION_ID);
const mailOrigin = process.env.WEBMAIL_ORIGIN;
const appOrigin = process.env.WEB_LINK;

try {
  if ((statSync(inputFile).mode & 0o077) !== 0 || !Number.isSafeInteger(organizationId) || !mailOrigin || !appOrigin) {
    throw new Error('Unprotected settings or missing tenant configuration');
  }
  const config = JSON.parse(readFileSync(inputFile, 'utf8'));
  const organizations = JSON.parse(config.LOGIN_ORGANIZATIONS);
  const matchingHost = organizations.filter((organization) => organization.mailOrigin === mailOrigin);
  if (matchingHost.length !== 1 || matchingHost[0].id !== organizationId || matchingHost[0].appOrigin !== appOrigin) {
    throw new Error('Webmail host and organization do not match');
  }
  const brandName = process.env.WEBMAIL_BRAND_NAME?.trim() || '';
  if (brandName.length > 80 || /[\p{Cc}]/u.test(brandName)) {
    throw new Error('Invalid Webmail display name');
  }
  if (brandName) matchingHost[0].brandName = brandName;
  else delete matchingHost[0].brandName;
  const timeZone = process.env.WEBMAIL_TIME_ZONE?.trim();
  if (timeZone) matchingHost[0].timeZone = new Intl.DateTimeFormat('en', { timeZone }).resolvedOptions().timeZone;
  else delete matchingHost[0].timeZone;

  for (const [setting, key, host] of [
    ['WEBMAIL_IOS_STORE_URL', 'iosStoreUrl', 'apps.apple.com'],
    ['WEBMAIL_ANDROID_STORE_URL', 'androidStoreUrl', 'play.google.com'],
  ]) {
    const value = process.env[setting]?.trim();
    if (!value) {
      delete matchingHost[0][key];
      continue;
    }
    const url = new URL(value);
    if (url.origin !== 'https://' + host || url.username || url.password) throw new Error('Invalid app store URL');
    matchingHost[0][key] = url.href;
  }

  const noticeSender = process.env.WEBMAIL_NOTICE_FROM?.trim();
  if (noticeSender && !/^[a-z0-9._%+-]+@[a-z0-9.-]+$/.test(noticeSender)) throw new Error('Invalid notice sender');
  if (noticeSender) matchingHost[0].mailboxNoticeSender = noticeSender;
  else delete matchingHost[0].mailboxNoticeSender;
  const guidePaths = {
    login: process.env.WEBMAIL_NOTICE_GUIDE_LOGIN?.trim(),
    mailbox: process.env.WEBMAIL_NOTICE_GUIDE_MAILBOX?.trim(),
  };
  if (guidePaths.login || guidePaths.mailbox) {
    if (!Object.values(guidePaths).every((path) => /^\/mailbox-guide\/[a-z0-9.-]+\.png$/u.test(path ?? ''))) {
      throw new Error('Invalid mailbox notice guide');
    }
    matchingHost[0].mailboxNoticeGuide = Object.fromEntries(
      Object.entries(guidePaths).map(([key, path]) => [key, new URL(path, mailOrigin).href]),
    );
  } else delete matchingHost[0].mailboxNoticeGuide;

  const wrapperPath = process.env.FESTAPP_WEBMAIL_NOTICE_WRAPPER_FILE;
  if (wrapperPath) {
    if ((statSync(wrapperPath).mode & 0o077) !== 0) throw new Error('Unprotected mailbox notice wrapper');
    const { html } = JSON.parse(readFileSync(wrapperPath, 'utf8'));
    if (typeof html !== 'string' || html.length > 16000 || html.split('{{content}}').length !== 2) {
      throw new Error('Invalid mailbox notice wrapper');
    }
    matchingHost[0].mailboxNoticeWrapper = html;
  } else delete matchingHost[0].mailboxNoticeWrapper;

  // Read the same generated colors used by Flutter administration, including its resolved light background.
  const theme = readFileSync(new URL('../../lib/theme_config.dart', import.meta.url), 'utf8');
  const roles = {
    primary: ['seed1', 'THEME_SEED_1'], accent: ['seed2', 'THEME_SEED_2'], tint: ['seed3', 'THEME_SEED_3'],
    focus: ['seed4', 'THEME_SEED_4'], background: ['lllBackground', 'THEME_LIGHT_BACKGROUND'],
  };
  matchingHost[0].palette = Object.fromEntries(Object.entries(roles).map(([role, [field, setting]]) => {
    const seed = theme.match(new RegExp(`static Color ${field} = (?:const )?Color\\(0xFF([a-f0-9]{6})\\);`, 'i'))?.[1];
    if (!seed) throw new Error(`Missing generated theme role ${role}`);
    const resolved = `#${seed.toLowerCase()}`;
    const configured = process.env[setting];
    if (configured && configured.toLowerCase() !== resolved) throw new Error(`Stale generated theme role ${role}`);
    return [role, resolved];
  }));

  config.LOGIN_ORGANIZATIONS = JSON.stringify(organizations);
  writeFileSync(outputFile, JSON.stringify(config), { mode: 0o600 });
} catch {
  console.error('Unable to prepare the protected Webmail configuration for this tenant.');
  process.exitCode = 1;
}
