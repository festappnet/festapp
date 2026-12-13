export const recipientFields = ['to', 'cc', 'bcc'] as const;
export type RecipientField = typeof recipientFields[number];
export type RecipientIssue = 'invalid' | 'duplicate' | 'limit';
export const MAX_RECIPIENTS = 50;

export function validRecipient(email: string) {
  return email.length <= 254 && /^[a-z0-9._%+!-]+@[a-z0-9.-]+\.[a-z0-9-]+$/i.test(email);
}

export function parseRecipients(value: string) {
  if ((value.match(/"/g)?.length ?? 0) % 2 !== 0) return null;
  const chunks = (value.match(/(?:[^,;\r\n"]|"[^"]*")+/g) ?? []).map((part) => part.trim()).filter(Boolean);
  const addresses = chunks.flatMap((part) => {
    const display = part.match(/^([^<>]*)<([^<>]+)>$/u);
    if (display) {
      const name = display[1].trim();
      return name.includes('@') && !/^"[^"]*"$/.test(name) ? [part] : [display[2].trim()];
    }
    if (part.includes('"')) return [part];
    return part.split(/\s+/);
  });
  if (!addresses.length || !addresses.every(validRecipient)) return null;
  return addresses.map((address) => address.toLowerCase());
}

export function recipientIssue(existing: string[], added: string[] = []): RecipientIssue | undefined {
  const all = [...existing, ...added];
  if (all.length > MAX_RECIPIENTS) return 'limit';
  if (new Set(all.map((email) => email.toLowerCase())).size !== all.length) return 'duplicate';
}
