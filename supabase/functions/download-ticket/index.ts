import { customerTicketDocumentArgs } from './customerAccess.ts';
import { renderTicketDocument } from '../_shared/renderTicketDocument.ts';
import { supabaseAdmin, createUserClient } from "../_shared/supabaseUtil.ts";
import { authorizeRequest, AuthError } from "../_shared/auth.ts";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Cache-Control": "no-store",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
};

Deno.serve(async (req) => {
  try {
    if (req.method === "OPTIONS") {
      return new Response("ok", { headers: corsHeaders });
    }

    const reqData = await req.json();
    const { requestSecret, ticketId } = reqData;
    const customer = Object.hasOwn(reqData, "token") || Object.hasOwn(reqData, "orderId");

    if (!Number.isSafeInteger(ticketId) || ticketId <= 0) {
      return new Response(JSON.stringify({ error: "Invalid input parameters" }), {
        headers: { ...corsHeaders, "Content-Type": "application/json" },
        status: 400,
      });
    }

    if (!customer && !requestSecret && !req.headers.get("Authorization")) {
      throw new AuthError("Unauthorized", 401);
    }

    const customerArgs = customer ? customerTicketDocumentArgs(reqData) : null;
    if (customer && !customerArgs) throw new AuthError("Ticket is not available", 403);
    if (!customer && requestSecret) await authorizeRequest({ requestSecret });
    const authorizationHeader = req.headers.get("Authorization");
    const client = customer || requestSecret ? supabaseAdmin : createUserClient(authorizationHeader!);
    const { data: result, error: rpcError } = customerArgs
      ? await client.rpc("get_customer_ticket_document_data_v1", customerArgs)
      : await client.rpc("get_ticket_document_data_v1", { p_ticket: ticketId });
    if (rpcError) throw new AuthError("Ticket document temporarily unavailable", rpcError.code === "PT429" ? 429 : 403);
    if (!result) throw new AuthError("Ticket is not available", 403);
    return new Response(JSON.stringify(await renderTicketDocument(result)), {
      headers: { ...corsHeaders, "Content-Type": "application/json" },
      status: 200,
    });

  } catch (error) {
    const isAuthError = error instanceof AuthError;
    const status = isAuthError ? error.status : 500;
    const message = error.message || "Unexpected error occurred";
    console.error(`Error: ${message}`);

    return new Response(JSON.stringify({ error: message }), {
      headers: { ...corsHeaders, "Content-Type": "application/json" },
      status: status,
    });
  }
});