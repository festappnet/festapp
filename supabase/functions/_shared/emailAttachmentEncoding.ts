export function encodeAttachment(content: unknown, encoding: string): string {
  if (encoding === "base64" && typeof content === "string") return content;
  const bytes = content instanceof Uint8Array
    ? content
    : typeof content === "string"
    ? new TextEncoder().encode(content)
    : null;
  if (!bytes) throw new Error("invalid_email_attachment");
  let binary = "";
  for (let offset = 0; offset < bytes.length; offset += 8192) {
    binary += String.fromCharCode(...bytes.subarray(offset, offset + 8192));
  }
  return btoa(binary);
}
