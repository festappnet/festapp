import {supabaseAdmin} from "../_shared/supabaseUtil.ts";
import {createRateHandler} from "./handler.ts";
Deno.serve(createRateHandler({authorize: async authorization => {
  const response = await fetch(`${Deno.env.get("SUPABASE_URL")}/auth/v1/user`, {
    headers: {Authorization: authorization, apikey: Deno.env.get("SUPABASE_ANON_KEY") ?? ""},
    signal: AbortSignal.timeout(8000),
  });
  if (!response.ok) return false;
  const user = await response.json();
  return typeof user.id === "string" && user.id.length > 0;
}, authorizeRefresh: async proof => {
  const {data, error} = await supabaseAdmin.rpc("check_request_secret", {p_secret: proof});
  return !error && data === true;
}, claimDate: async date => {
  const {data, error} = await supabaseAdmin.rpc("claim_cancellation_cnb_date", {p_day: date});
  if (error || !["cached", "busy", "fetch"].includes(data)) throw new Error("Cannot check fixing cache");
  return data;
}, storeDate: async (date, fixing) => {
  const rpc = fixing.publicationPending
    ? "store_cancellation_cnb_pending_rate"
    : "store_cancellation_cnb_rate";
  const {error} = await supabaseAdmin.rpc(rpc, {
    p_requested: date, p_fixing: fixing.date, p_units: fixing.units, p_rate: fixing.rate, p_source: fixing.source,
  });
  if (error) throw new Error("Cannot store verified fixing");
}}));
