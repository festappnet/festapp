import {
  type CancellationInvoiceBuyer,
  type CancellationPayment,
  createFakturoidGateway,
  type FakturoidConfig,
  FakturoidInvoiceCreateRejected,
} from "../send-ticket-order/fakturoid.ts";

type Job = {
  caseId: string;
  revision: number;
  token: string;
  order: number;
  serviceId: number;
  mode: "replace_unpaid" | "collect_after_accounting";
  checkoutCommand: string | null;
  commandId: string;
  expectedSymbol: string | number;
  expectedCurrency: string;
  expectedAmount: number;
  originalId: number | null;
  cancelDispatched: boolean;
  createDispatched: boolean;
  payment: CancellationPayment | null;
  buyer?: CancellationInvoiceBuyer;
};

type Gateway = Pick<
  ReturnType<typeof createFakturoidGateway>,
  | "lookUpCancellationOriginal"
  | "cancelCancellationOriginal"
  | "lookUpCancellationReplacement"
  | "createCancellationReplacement"
>;

type Rpc = (name: string, args: Record<string, unknown>) => Promise<unknown>;
type Action =
  | "cancel"
  | "create"
  | "ready"
  | "retry"
  | "document_missing"
  | "document_changed"
  | "accounting_document"
  | "create_rejected";

export async function reconcileCancellationInvoice(
  rpc: Rpc,
  gateway: Gateway,
): Promise<{ state: "idle" | "progress" | "attention" }> {
  const job = await rpc("claim_cancellation_invoice_preparation", {}) as
    | Job
    | null;
  if (!job) return { state: "idle" };
  const advance = (action: Action, document: number | null = null) =>
    rpc("advance_cancellation_invoice_preparation", {
      p_case: job.caseId,
      p_revision: job.revision,
      p_token: job.token,
      p_action: action,
      p_document: document,
    });
  const finish = async (action: Action, document: number | null = null) => ({
    state: await advance(action, document) === true
      ? "progress" as const
      : "attention" as const,
  });

  try {
    const services = await rpc("get_external_services", {
      p_order_id: job.order,
    }) as { id: number; type: string; data: FakturoidConfig }[];
    const matching = services.filter((service) =>
      service.type === "FAKTUROID" && service.id === job.serviceId
    );
    if (matching.length !== 1) return await finish("document_changed");
    const config = matching[0].data;
    const checkoutCommand = job.checkoutCommand;
    const checkOriginal = job.mode === "replace_unpaid" && checkoutCommand
      ? () =>
        gateway.lookUpCancellationOriginal({
          config,
          checkoutCommand,
          expectedSymbol: job.expectedSymbol,
          expectedCurrency: job.expectedCurrency,
          expectedAmount: job.expectedAmount,
        })
      : null;
    let originalId = job.originalId;
    if (job.mode === "replace_unpaid") {
      if (!checkOriginal) return await finish("document_missing");
      let document = await checkOriginal();
      if (!document) return await finish("document_missing");
      if (document.state === "accounting") {
        return await finish("accounting_document");
      }
      if (job.cancelDispatched) {
        if (document.id !== originalId) return await finish("document_changed");
      } else {
        if (document.state !== "unpaid") {
          return await finish("document_changed");
        }
        originalId = document.id;
        if (await advance("cancel", originalId) !== true) {
          return { state: "attention" };
        }
        await gateway.cancelCancellationOriginal({ config, id: originalId });
        document = await checkOriginal();
        if (!document || document.id !== originalId) {
          return await finish("document_changed");
        }
      }
      if (document.state === "accounting") {
        return await finish("accounting_document");
      }
      if (document.state !== "cancelled") return await finish("retry");
    }
    if (!job.payment) return await finish("ready");

    const params = {
      config,
      commandId: job.commandId,
      payment: job.payment,
      buyer: job.buyer,
    };
    let replacement = await gateway.lookUpCancellationReplacement(params);
    if (!job.createDispatched) {
      if (replacement) return await finish("document_changed");
      if (await advance("create", originalId) !== true) {
        return { state: "attention" };
      }
      await gateway.createCancellationReplacement({
        ...params,
        label: "Storno poplatek",
      });
      replacement = await gateway.lookUpCancellationReplacement(params);
    }
    if (!replacement) return await finish("retry");
    // A provider payment or linked tax document can arrive during replacement.
    if (checkOriginal) {
      const rechecked = await checkOriginal();
      if (
        !rechecked || rechecked.id !== originalId ||
        rechecked.state !== "cancelled"
      ) {
        return await finish("accounting_document");
      }
    }
    return await finish("ready", replacement.id);
  } catch (error) {
    // Only a definitive provider rejection permits a new authorized attempt.
    if (
      error instanceof FakturoidInvoiceCreateRejected &&
      error.definitelyNotCreated
    ) {
      return await finish("create_rejected");
    }
    // A dispatched operation with an uncertain result is recovered by lookup.
    return await finish("retry");
  }
}
