import { supabaseAdmin } from "./supabaseUtil.ts";

// Only the hash is stored. Failure to mint a receipt cannot undo a saved order.
export async function createConfirmationReceipt(
  commandId: string,
  orderId: number,
) {
  try {
    const capability = Array.from(
      crypto.getRandomValues(new Uint8Array(32)),
      (b) => b.toString(16).padStart(2, "0"),
    ).join("");
    const hash = Array.from(
      new Uint8Array(
        await crypto.subtle.digest(
          "SHA-256",
          new TextEncoder().encode(capability),
        ),
      ),
      (b) => b.toString(16).padStart(2, "0"),
    ).join("");
    const { data, error } = await supabaseAdmin.rpc(
      "create_email_confirmation_receipt",
      { p_command: commandId, p_order: orderId, p_hash: hash },
    );
    if (!error && data === true) return capability;
  } catch { /* Optional, short-lived delivery observation only. */ }
}
