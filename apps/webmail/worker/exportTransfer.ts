export type ExportTransferState = 'stream_complete' | 'stream_error' | 'stream_cancelled' | 'object_missing';

export function observeExportStream(body: ReadableStream<Uint8Array>,
  report: (state: ExportTransferState, bytes: number) => void): ReadableStream<Uint8Array> {
  const reader = body.getReader();
  let bytes = 0;
  let reported = false;
  function finish(state: ExportTransferState) {
    if (reported) return;
    reported = true;
    report(state, bytes);
  }
  return new ReadableStream({
    async pull(controller) {
      try {
        const { done, value } = await reader.read();
        if (done) {
          finish('stream_complete');
          controller.close();
        } else {
          bytes += value.byteLength;
          controller.enqueue(value);
        }
      } catch (error) {
        finish('stream_error');
        controller.error(error);
      }
    },
    cancel(reason) {
      finish('stream_cancelled');
      return reader.cancel(reason);
    },
  });
}
