export const sourceStatements = Object.freeze({
  claim:"SELECT public.security_monitoring_claim(50);",
  health:"SELECT public.security_monitoring_source_health();",
  finish:`WITH v AS (SELECT $input j)
 SELECT to_jsonb(public.security_monitoring_finish((j->>'id')::uuid,(j->>'lease')::uuid,j->>'outcome')) FROM v;`,
  "auth-claim":"SELECT public.security_monitoring_auth_claim();",
  "auth-finish":"SELECT to_jsonb(public.security_monitoring_auth_finish(($input->>'lease')::uuid));",
});

export async function post(url, token, body, headers = {}, timeoutMs = 6000) {
  const response = await fetch(url, {
    method:"POST", redirect:"error", signal:AbortSignal.timeout(timeoutMs),
    headers:{ Authorization:`Bearer ${token}`, "Content-Type":"application/json", ...headers },
    body:JSON.stringify(body),
  });
  if (!response.ok) throw new Error("destination_unavailable");
  return response.json();
}

export async function sendOutbox(db, origin, token, { transmit = post } = {}) {
  const items = await db(sourceStatements.claim);
  if (items.length) {
    let results;
    try {
      const received = await transmit(new URL("/v1/events",origin),token,items.map((item) => item.event),{},24_000);
      if (!Array.isArray(received.results) || received.results.length !== items.length
          || received.results.some((status) => !["recorded","invalid","conflict"].includes(status))) {
        throw new Error("invalid_event_receipt");
      }
      results = received.results;
    } catch {
      results = items.map(() => "retry");
    }
    for (const [index,{ event,lease }] of items.entries()) {
      const status = results[index];
      const outcome = status === "recorded" ? "confirmed" : status;
      await db(sourceStatements.finish,{ id:event.id,lease,outcome });
    }
  }
  const health = await db(sourceStatements.health);
  await transmit(new URL("/v1/pulse",origin),token,health);
  return items.length;
}

export async function sendAuth(db, origin, token, { transmit = post } = {}) {
  const page = await db(sourceStatements["auth-claim"]);
  if (!page) return 0;
  if (page.events.length) {
    const received = await transmit(new URL("/v1/events",origin),token,page.events,{},24_000);
    if (!Array.isArray(received.results) || received.results.length !== page.events.length
      || received.results.some((status) => status !== "recorded")) {
      throw new Error("auth_page_receipt_invalid");
    }
  }
  if (!await db(sourceStatements["auth-finish"],{ lease:page.lease })) {
    throw new Error("auth_page_lease_expired");
  }
  await transmit(new URL("/v1/pulse",origin),token,page.health);
  return page.events.length;
}
