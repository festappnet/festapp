import { fetchCnbDated, fetchCnbLatest, isFixingDate } from "../_shared/cnbExchangeRates.ts";
const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
export function createRateHandler(deps: {
  authorize: (header: string) => Promise<boolean>;
  authorizeRefresh?: (proof: string) => Promise<boolean>;
  fetch?: typeof fetch;
  now?: () => number;
  claimDate?: (date: string) => Promise<"cached" | "busy" | "fetch">;
  storeDate?: (date: string, fixing: Awaited<ReturnType<typeof fetchCnbDated>>) => Promise<void>;
}) {
  let cached: object | undefined;
  let expires = 0;
  let pending: Promise<object> | undefined;
  const now = deps.now ?? Date.now;
  const pragueDate = new Intl.DateTimeFormat("sv-SE", {
    timeZone: "Europe/Prague", year: "numeric", month: "2-digit", day: "2-digit",
  });
  const reply = (status: number, body: object) => new Response(JSON.stringify(body), {
    status, headers: {...cors, "Content-Type": "application/json", "Cache-Control": "no-store"},
  });
  async function load() {
    cached = await fetchCnbLatest(deps.fetch ?? fetch, now());
    expires = now() + 3600000;
    return cached;
  }
  return async (request: Request): Promise<Response> => {
    if (request.method === "OPTIONS") return new Response("ok", {headers: cors});
    if (request.method !== "POST") return reply(405, {error: "Method not allowed"});
    const header = request.headers.get("Authorization") ?? "";
    const date = new URL(request.url).searchParams.get("date");
    const proof = request.headers.get("X-Cancellation-Refresh");
    try {
      const authorized = proof !== null && date !== null
        ? await deps.authorizeRefresh?.(proof)
        : /^Bearer [^\s]+$/i.test(header) && await deps.authorize(header);
      if (!authorized) return reply(401, {error: "Unauthorized"});
      if (date !== null) {
        if (!isFixingDate(date) || Date.parse(date) > now() + 86400000 || date < "1999-01-01") {
          return reply(400, {error: "Invalid fixing date"});
        }
        if (!deps.claimDate || !deps.storeDate) return reply(503, {error: "Dated exchange rates unavailable"});
        const claim = await deps.claimDate(date);
        if (claim === "busy") return reply(202, {state: "waiting"});
        if (claim === "fetch") {
          const fixing = await fetchCnbDated(date, deps.fetch, date === pragueDate.format(now()));
          await deps.storeDate(date, fixing);
          return reply(200, {state: fixing.publicationPending ? "previous" : "available", date});
        }
        return reply(200, {state: "available", date});
      }
      if (cached && now() < expires) return reply(200, cached);
      if (!pending) pending = load().finally(() => { pending = undefined; });
      return reply(200, await pending);
    } catch {
      return reply(503, {error: "Exchange rates unavailable"});
    }
  };
}
