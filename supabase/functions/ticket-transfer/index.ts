import { customerChangeHeaders as headers } from "../_shared/customerOrderChanges.ts";
import { supabaseAdmin } from "../_shared/supabaseUtil.ts";
import { renderTicketDocument } from "../_shared/renderTicketDocument.ts";
import { readPaymentBytes } from "../_shared/payments/http.ts";
import { stripePaymentDependencies } from "../_shared/stripe/environment.ts";
import { ticketTransferStripeCheckout } from "../_shared/stripe/ticketTransfer.ts";

function respond(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), { status, headers });
}

Deno.serve(async (request) => {
  if (request.method === "OPTIONS") return new Response("ok", { headers });
  if (request.method !== "POST") return respond({ code: 405 }, 405);
  let action: string, token: string;
  try {
    const input = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(
      await readPaymentBytes(request, 1024),
    ));
    action = input.action;
    token = input.token;
    if (!["status", "accept", "download"].includes(action) ||
        typeof token !== "string" || !/^[a-f0-9]{64}$/.test(token) ||
        Object.keys(input).some((key) => key !== "action" && key !== "token")) {
      return respond({ code: 422 }, 422);
    }
  } catch {
    return respond({ code: 422 }, 422);
  }

  const gateway = (operation: string) => supabaseAdmin.rpc("ticket_transfer_buyer_gateway", {
    p_action: operation, p_token: token,
  });
  try {
    let { data, error } = await gateway(action);
    if (error || !data) return respond({ code: 403 }, 403);
    if (action === "download") {
      const pdf = await renderTicketDocument(data);
      return respond({ code: 200, pdf: pdf.file, filename: pdf.filename });
    }

    let checkoutUrl: string | undefined;
    if (data.method === "stripe" && data.status === "awaiting_payment") {
      const checkout = await ticketTransferStripeCheckout(data.transferId, {
        webLink: data.webLink,
        formLink: data.formLink,
      }, action === "accept", stripePaymentDependencies());
      checkoutUrl = checkout.checkoutUrl;
      if (checkout.refreshed) {
        ({ data, error } = await gateway("status"));
        if (error || !data) return respond({ code: 503 }, 503);
      }
    }
    const { webLink: _webLink, formLink: _formLink, ...offer } = data;
    return respond({ ...offer, checkoutUrl });
  } catch {
    return respond({ code: 503 }, 503);
  }
});
