import { randomUUID } from "node:crypto";
import { healthValid } from "./contract.mjs";

const observe = `WITH config AS (SELECT $input j)
 SELECT to_jsonb(security.watch(j->>'environment',(j->>'organization')::bigint,
   j->>'target',j->>'reason',(j->>'grace')::integer,(j->>'lost')::bigint)) FROM config;`;

async function collectorStatus(target, { now=Date.now, fetcher=fetch } = {}) {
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
    return [{ target:"collector",reason:"collector_unreachable",grace }];
  }
  const matchingScope = (row) => row.environment === environment && row.organization === organization;
  const lag = probe.evaluation.find(matchingScope)?.oldestSeconds ?? 0;
  const statuses = [
    { target:"collector",reason:null,grace },
    { target:"evaluator",reason:lag >= grace ? "evaluation_stalled" : null,grace:0 },
    { target:"dispatcher",reason:probe.deliveryOldestSeconds >= grace ? "delivery_overdue" : null,grace:0 },
  ];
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
    statuses.push({ target:`source-${source}`,reason,grace:delay,lost:fresh ? row.health.lost : null });
  }
  return statuses;
}

export async function inspectCollector(db,target,tools) {
  const { environment,organization } = target;
  for (const status of await collectorStatus(target,tools)) await db(observe,{ environment,organization,...status });
}

// Monitoring is outside the collector's failure domain. A dead collector
// cannot refresh these checks, so the remote heartbeat deadline is authoritative.
export function createMonitoringHeartbeat(targets,monitoring,{ now=Date.now,fetcher=fetch } = {}) {
  const instance = randomUUID();
  let sequence = 0;
  let next = 0;
  return async () => {
    const observed = now();
    if (observed<next) return;
    next = observed+60_000;
    sequence++;
    const events = [];
    // The local health server admits at most eight simultaneous requests.
    for (let offset=0;offset<targets.length;offset+=4) {
      events.push(...await Promise.all(targets.slice(offset,offset+4).map(async (target) => {
        const failures = (await collectorStatus(target,{ now,fetcher })).filter((status) => status.reason);
        const reason = failures[0]?.reason;
        return { event_id:randomUUID(),observed_at:observed,service:monitoring.service,release:monitoring.release,
          kind:"heartbeat",operation:"security-collection",check_id:target.checkId,instance,sequence,
          outcome:reason ? "failure" : "success",error_code:"collection_gap",severity:reason ? "critical" : "warning",
          context:{ count:failures.length,reason:reason ?? "healthy" } };
      })));
    }
    const response = await fetcher(new URL("/v1/heartbeats",monitoring.origin),{
      method:"POST",redirect:"error",signal:AbortSignal.timeout(6000),
      headers:{ Authorization:`Bearer ${monitoring.token}`,"Content-Type":"application/json" },
      body:JSON.stringify({ major:1,events }),
    });
    if (!response.ok) throw new Error("monitoring_watchdog_unavailable");
    const { results } = await response.json();
    if (!Array.isArray(results) || events.some((event) => !results.some(
      (item) => item.eventId===event.event_id && item.recorded===true))) {
      throw new Error("monitoring_watchdog_receipt_invalid");
    }
  };
}
