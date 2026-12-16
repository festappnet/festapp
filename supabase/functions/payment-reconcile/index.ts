import { routeReconciliation } from "./routeReconciliation.ts";
import {
  paymentRefundRpc,
  paymentRegistry,
} from "../_shared/payments/runtime.ts";
import { reconcileCancellationInvoice } from "./cancellationInvoicePreparation.ts";
import { fakturoidGateway } from "../send-ticket-order/fakturoid.ts";

Deno.serve((request) =>
  routeReconciliation(
    request,
    paymentRegistry,
    undefined,
    paymentRefundRpc,
    () => reconcileCancellationInvoice(paymentRefundRpc, fakturoidGateway),
  )
);
