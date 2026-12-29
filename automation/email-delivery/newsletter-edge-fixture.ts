// Expose the real Edge entrypoints on the isolated test gateway. Only the
// runtime's listener is supplied here; handlers and request bodies stay intact.
const handlers = new Map<string, Deno.ServeHandler>();
const listen = Deno.serve;
try {
  for (
    const [path, load] of [
      [
        "/newsletter",
        () => import("../../supabase/functions/newsletter/index.ts"),
      ],
      [
        "/newsletter-unsubscribe",
        () =>
          import("../../supabase/functions/newsletter-unsubscribe/index.ts"),
      ],
    ] as const
  ) {
    Reflect.set(Deno, "serve", (handler: Deno.ServeHandler) => {
      handlers.set(path, handler);
    });
    await load();
  }
} finally {
  Reflect.set(Deno, "serve", listen);
}

Deno.serve({
  hostname: "127.0.0.1",
  port: 0,
  onListen: ({ port }) => {
    console.log(port);
  },
}, (request, info) => {
  const handler = handlers.get(new URL(request.url).pathname);
  return handler ? handler(request, info) : new Response(null, { status: 404 });
});
