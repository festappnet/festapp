export function webmailPreviewText(
  text: string | null | undefined,
  decodeReferences: (text: string) => string,
  htmlText: () => string,
): string {
  const plain = text ?? "";
  // Some senders put HTML character references in the text/plain alternative.
  // Decode them once before choosing the source and truncating the preview.
  const decoded = plain.includes("&") ? decodeReferences(plain) : plain;
  return decoded.replace(/[\u00ad\u200b\ufeff]/g, "").trim() || htmlText();
}
