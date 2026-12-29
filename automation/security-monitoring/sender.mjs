const claim = "SELECT public.security_monitoring_claim(50);";
const sourceHealth = "SELECT public.security_monitoring_source_health();";
const finish = `WITH v AS (SELECT $input j)
 SELECT to_jsonb(public.security_monitoring_finish((j->>'id')::uuid,(j->>'lease')::uuid,j->>'outcome')) FROM v;`;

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
  const items = await db(claim);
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
      await db(finish,{ id:event.id,lease,outcome });
    }
  }
  const health = await db(sourceHealth);
  await transmit(new URL("/v1/pulse",origin),token,health);
  return items.length;
}

export async function sendAuth(db, origin, token, { transmit = post } = {}) {
  const page = await db("SELECT public.security_monitoring_auth_claim();");
  if (!page) return 0;
  if (page.events.length) {
    const received = await transmit(new URL("/v1/events",origin),token,page.events,{},24_000);
    if (!Array.isArray(received.results) || received.results.length !== page.events.length
      || received.results.some((status) => status !== "recorded")) {
      throw new Error("auth_page_receipt_invalid");
    }
  }
  if (!await db("SELECT to_jsonb(public.security_monitoring_auth_finish(($input->>'lease')::uuid));",page)) {
    throw new Error("auth_page_lease_expired");
  }
  await transmit(new URL("/v1/pulse",origin),token,page.health);
  return page.events.length;
}
