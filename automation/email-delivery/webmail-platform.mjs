const sharedMailOrigin = 'https://mail.festapp.net';

export function resolveWebmailPlatform(organizations, { id, mailOrigin, appOrigin }) {
  const candidates = organizations.filter((organization) => organization.id === id);
  if (candidates.length !== 1 || candidates[0].appOrigin !== appOrigin) return undefined;
  const [platform] = candidates;
  if (mailOrigin === sharedMailOrigin) {
    return !platform.mailOrigin || platform.mailOrigin === mailOrigin ? platform : undefined;
  }
  const matchingHost = organizations.filter((organization) => organization.mailOrigin === mailOrigin);
  return matchingHost.length === 1 && matchingHost[0] === platform ? platform : undefined;
}
