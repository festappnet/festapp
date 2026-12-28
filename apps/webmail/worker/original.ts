function headerEnd(bytes: Uint8Array, start: number, end: number) {
  for (let cursor = start; cursor < end; cursor++) {
    if (bytes[cursor] !== 10) continue;
    const before = cursor - (bytes[cursor - 1] === 13 ? 2 : 1);
    if (before < 0 || bytes[before] === 10) return Math.max(0, before);
  }
  return -1;
}

// Look ahead only through the RFC message headers. Never alter the original
// bytes or expose an unverified header, and keep large attachments streaming.
export async function originalWithoutBcc(body: ReadableStream<Uint8Array>) {
  const maxHeaderBytes = 128 * 1024;
  const reader = body.getReader();
  const buffered: Uint8Array[] = [];
  const prefix = new Uint8Array(maxHeaderBytes);
  const decoder = new TextDecoder();
  let length = 0;
  try {
    while (length < prefix.length) {
      const result = await reader.read();
      if (result.done) break;
      buffered.push(result.value);
      const slice = result.value.subarray(0, prefix.length - length);
      prefix.set(slice, length);
      const end = headerEnd(prefix, length, length + slice.length);
      length += slice.length;
      if (end < 0) continue;
      if (/(?:^|\n)(?:resent-)?bcc[ \t]*:/i.test(decoder.decode(prefix.subarray(0, end)))) break;
      return new ReadableStream<Uint8Array>({
        start(controller) {
          for (const chunk of buffered) controller.enqueue(chunk);
          buffered.length = 0;
        },
        async pull(controller) {
          try {
            const next = await reader.read();
            if (next.done) {
              reader.releaseLock();
              controller.close();
            } else controller.enqueue(next.value);
          } catch (error) {
            reader.releaseLock();
            controller.error(error);
          }
        },
        cancel: reason => reader.cancel(reason).finally(() => reader.releaseLock()),
      });
    }
  } catch (error) {
    await reader.cancel().catch(() => undefined);
    reader.releaseLock();
    throw error;
  }
  await reader.cancel();
  reader.releaseLock();
  return undefined;
}
