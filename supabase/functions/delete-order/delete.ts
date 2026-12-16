import type { createFakturoidGateway, FakturoidConfig } from "../send-ticket-order/fakturoid.ts";

type RpcClient = {
  rpc(name: string, params: Record<string, unknown>): PromiseLike<{
    data: any;
    error: unknown;
  }>;
};

/** User RPCs own authorization. The privileged client reads credentials only. */
export async function deleteOrderWithInvoice(
  orderId: number,
  commandId: string,
  user: RpcClient,
  admin: RpcClient,
  deleteInvoice: (request: {
    config: FakturoidConfig;
    commandId?: string | null;
    variableSymbol: string | number;
  }) => Promise<void>,
  scope?: {occasionId:number;organizationId:number;unitId:number|null;expectedRevision:string},
  deleteCancellationInvoices?: ReturnType<typeof createFakturoidGateway>["deleteCancellationInvoices"],
) {
  const context = await user.rpc(scope ? "get_delegated_order_deletion_context" : "get_order_deletion_context_v1", {
    ...(scope ? {p_occasion:scope.occasionId,p_organization:scope.organizationId,p_unit:scope.unitId,p_expected_revision:scope.expectedRevision}:{}),
    p_order: orderId,
    p_command_id: commandId,
  });
  if (context.error || !context.data) throw new Error("ORDER_DELETE_FORBIDDEN");
  if (context.data.response) return context.data.response;
  if (!context.data.hasFakturoid) throw new Error("FAKTUROID_NOT_CONFIGURED");
  const services = await admin.rpc("get_external_services", {
    p_order_id: orderId,
  });
  if (services.error) throw new Error("FAKTUROID_CONFIG_UNAVAILABLE");
  const matches = services.data?.filter((service: any) =>
    service.type === "FAKTUROID"
  );
  if (matches?.length !== 1) throw new Error("FAKTUROID_CONFIG_AMBIGUOUS");
  const config: FakturoidConfig = matches[0].data;
  if (context.data.requiresFakturoid === true) {
    const jobs = context.data.cancellationInvoices;
    if (!deleteCancellationInvoices || !Array.isArray(jobs) || !jobs.length) {
      throw new Error("CANCELLATION_INVOICE_CONTEXT_MISSING");
    }
    const scope = `[${JSON.stringify(config.slug)}, ${JSON.stringify(String(config.subject_id))}]`;
    const hash = new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(scope)));
    const accountScope = Array.from(hash, (byte) => byte.toString(16).padStart(2, "0")).join("");
    if (jobs.some((job) => job.serviceId !== matches[0].id || job.accountScope !== accountScope)) {
      throw new Error("CANCELLATION_INVOICE_ACCOUNT_CHANGED");
    }
    const documents = jobs.flatMap((job) => [job.original, job.replacement].filter(Boolean))
      .map((document) => {
        const previous = context.data.documentRefs?.[document.commandId];
        if (previous != null && document.documentId != null && previous !== document.documentId) {
          throw new Error("CANCELLATION_INVOICE_ID_CHANGED");
        }
        return { ...document, documentId: previous ?? document.documentId };
      });
    const record = async (reference?: string, documentId?: number) => {
      const result = await admin.rpc("record_cancellation_invoice_deletion", {
        p_order: orderId,
        p_command_id: commandId,
        p_reference: reference ?? null,
        p_document: documentId ?? null,
      });
      if (result.error) throw new Error("CANCELLATION_INVOICE_DELETION_NOT_RECORDED");
    };
    await deleteCancellationInvoices(config, documents, record);
    await record();
  } else {
    await deleteInvoice({
      config,
      commandId: context.data.commandId,
      variableSymbol: context.data.variableSymbol,
    });
  }
  // Rechecks permissions and deletion constraints, and publishes normal sync effects.
  const result = await user.rpc(scope ? "delete_delegated_order_client_sync_v1" : "delete_order_client_sync_v1", {
    ...(scope ? {p_occasion:scope.occasionId,p_organization:scope.organizationId,p_unit:scope.unitId,p_expected_revision:scope.expectedRevision}:{}),
    p_order: orderId,
    p_command_id: commandId,
  });
  if (result.error || result.data?.code !== 200) {
    throw new Error("ORDER_DELETE_INCOMPLETE");
  }
  return result.data;
}
