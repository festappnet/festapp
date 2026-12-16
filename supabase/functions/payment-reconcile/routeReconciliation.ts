import { AuthError } from "../_shared/authError.ts";
import { paymentHeaders, readPaymentBytes } from "../_shared/payments/http.ts";
import { paymentReconcileHandler } from "../_shared/payments/reconcileHandler.ts";

type Handler = Parameters<typeof paymentReconcileHandler>;

export async function routeReconciliation(
  request: Request,
  registry: Handler[1],
  authorize: NonNullable<Handler[2]> = async (input) =>
    (await import("../_shared/auth.ts")).authorizeRequest(input),
  refundRpc: Handler[3],
  reconcileInvoices: () => Promise<{ state: string }>,
) {
  if (request.method !== "POST") {
    return paymentReconcileHandler(request, registry, authorize, refundRpc);
  }
  try {
    // Read once with the same bound as the generic handler. Never tee an
    // unbounded body while determining which authenticated queue to run.
    const bytes = await readPaymentBytes(request, 1024);
    const body = JSON.parse(new TextDecoder().decode(bytes));
    if (body?.scope === undefined) {
      const replay = new Request(request.url, {
        method: "POST",
        headers: request.headers,
        body: bytes,
      });
      return paymentReconcileHandler(replay, registry, authorize, refundRpc);
    }
    await authorize({
      requestSecret: typeof body.requestSecret === "string"
        ? body.requestSecret
        : undefined,
    });
    if (body.scope !== "cancellation_invoices") {
      return Response.json({ error: "invalid_scope" }, {
        status: 400,
        headers: paymentHeaders,
      });
    }
    const result = await reconcileInvoices().catch(() => ({
      state: "uncertain",
    }));
    return Response.json({
      results: [{ provider: "cancellation_invoices", results: [result] }],
    }, {
      status: result.state === "uncertain" ? 503 : 200,
      headers: paymentHeaders,
    });
  } catch (error) {
    return Response.json({
      error: error instanceof AuthError
        ? "unauthorized"
        : "payment_recovery_unavailable",
    }, {
      status: error instanceof AuthError ? error.status : 503,
      headers: paymentHeaders,
    });
  }
}
