import { paymentReconcileHandler } from "../_shared/payments/reconcileHandler.ts";
import {
  paymentRefundRpc,
  paymentRegistry,
} from "../_shared/payments/runtime.ts";
import { reconcileCancellationInvoice } from "../_shared/cancellationInvoicePreparation.ts";
import { fakturoidGateway } from "../send-ticket-order/fakturoid.ts";

Deno.serve((request) =>
  paymentReconcileHandler(
    request,
    paymentRegistry,
    undefined,
    paymentRefundRpc,
    () => reconcileCancellationInvoice(paymentRefundRpc, fakturoidGateway),
  )
);
