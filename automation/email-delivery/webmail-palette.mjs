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

  // Read the same generated colors used by Flutter administration, including its resolved light background.
  const theme = readFileSync(new URL('../../lib/theme_config.dart', import.meta.url), 'utf8');
  const roles = { primary: 'seed1', accent: 'seed2', tint: 'seed3', focus: 'seed4', background: 'lllBackground' };
  matchingHost[0].palette = Object.fromEntries(Object.entries(roles).map(([role, field]) => {
    const seed = theme.match(new RegExp(`static Color ${field} = (?:const )?Color\\(0xFF([a-f0-9]{6})\\);`, 'i'))?.[1];
    if (!seed) throw new Error(`Missing generated theme role ${role}`);
    return [role, `#${seed.toLowerCase()}`];
  }));

  config.LOGIN_ORGANIZATIONS = JSON.stringify(organizations);
  writeFileSync(outputFile, JSON.stringify(config), { mode: 0o600 });
} catch {
  console.error('Unable to prepare the protected Webmail configuration for this tenant.');
  process.exitCode = 1;
}
