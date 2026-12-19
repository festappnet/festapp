import { buyerNoticeSender } from "../_shared/buyerEmail.ts";
import { buyerEmailHandler } from "./handler.ts";
import {
  emailPayloadHash,
  openEmail,
  sealEmail,
} from "../_shared/emailPayload.ts";
import { getSupabaseUser, supabaseAdmin } from "../_shared/supabaseUtil.ts";

Deno.serve(buyerEmailHandler({
  from: buyerNoticeSender(),
  actor: async (authorization) =>
    (await getSupabaseUser(authorization))?.user?.id,
  command: async (args) => await supabaseAdmin.rpc("buyer_email_command", args),
  hash: emailPayloadHash,
  seal: sealEmail,
  open: openEmail,
}));
