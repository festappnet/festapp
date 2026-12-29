import { healthValid } from "./contract.mjs";

const observe = `WITH config AS (SELECT $input j)
 SELECT to_jsonb(security.watch(j->>'environment',(j->>'organization')::bigint,
   j->>'target',j->>'reason',(j->>'grace')::integer,(j->>'lost')::bigint)) FROM config;`;

export async function inspectCollector(db, target, { now=Date.now, fetcher=fetch } = {}) {
  const { origin,token,environment,organization,sources,grace } = target;
  let probe;
  try {
    const response = await fetcher(new URL("/v1/health",origin),{
      headers:{ Authorization:`Bearer ${token}` },redirect:"error",signal:AbortSignal.timeout(6000),
    });
    if (!response.ok) throw new Error("collector_unavailable");
    probe = await response.json();
    if (!Array.isArray(probe.sources) || !Array.isArray(probe.evaluation)
        || !Number.isFinite(probe.deliveryOldestSeconds)) {
      throw new Error("collector_health_invalid");
    }
  } catch {
    await db(observe,{ environment,organization,target:"collector",reason:"collector_unreachable",grace });
    return;
  }
  await db(observe,{ environment,organization,target:"collector",reason:null,grace });
  const matchingScope = (row) => row.environment === environment && row.organization === organization;
  const lag = probe.evaluation.find(matchingScope)?.oldestSeconds ?? 0;
  await db(observe,{ environment,organization,target:"evaluator",
    reason:lag >= grace ? "evaluation_stalled" : null,grace:0 });
  await db(observe,{ environment,organization,target:"dispatcher",
    reason:probe.deliveryOldestSeconds >= grace ? "delivery_overdue" : null,grace:0 });
  for (const source of sources) {
    const row = probe.sources.find((value) => matchingScope(value) && value.source === source);
    const received = Date.parse(row?.observedAt);
    const receiptAge = now()-received;
    const fresh = receiptAge>=-60_000 && receiptAge<grace*1000 && healthValid(row.health);
    let reason = null;
    let delay = 0;
    if (!fresh) {
      reason = "source_receipt_missing";
      delay = Number.isFinite(received) ? 0 : grace;
    } else if (row.health.cursorStalled) reason = "source_cursor_stalled";
    else if (row.health.quarantined) reason = "source_quarantined";
    else if (row.health.remainingPriority===0 || row.health.remainingStandard===0) reason = "source_outbox_full";
    else if (row.health.oldestSeconds >= grace) reason = "source_outbox_stale";
    await db(observe,{ environment,organization,target:`source-${source}`,reason,grace:delay,lost:fresh ? row.health.lost : null });
  }
}
