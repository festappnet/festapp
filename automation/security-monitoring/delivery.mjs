import { post } from "./sender.mjs";

const claim = `WITH due AS (
 SELECT d.incident,d.channel FROM security.delivery d
 JOIN security.incidents i ON i.id=d.incident
 WHERE next_attempt<=clock_timestamp() AND delivered_at IS NULL
 AND (channel<>'monitoring' OR submitted_at IS NULL)
 AND (lease_until IS NULL OR lease_until<=clock_timestamp())
 AND (channel<>'escalation' OR i.acknowledged_at IS NULL)
 ORDER BY CASE d.channel WHEN 'critical' THEN 0 WHEN 'escalation' THEN 1 ELSE 2 END,
  d.next_attempt,d.event_id LIMIT 8 FOR UPDATE OF d SKIP LOCKED
), claimed AS (
 UPDATE security.delivery d SET lease=gen_random_uuid(),lease_until=clock_timestamp()+interval '30 seconds',
 attempts=attempts+1 FROM due WHERE (d.incident,d.channel)=(due.incident,due.channel) RETURNING d.*
)
SELECT coalesce(jsonb_agg(jsonb_build_object('id',i.id,'severity',i.severity,'rule',i.rule,
 'observedAt',i.observed_at,'openedAt',i.opened_at,'organization',i.organization::text,
 'environment',i.environment,'eventId',d.event_id,'channel',d.channel,'lease',d.lease,'receipt',d.receipt)), '[]')
FROM claimed d JOIN security.incidents i ON i.id=d.incident;`;

const complete = `WITH v AS (SELECT $input j)
 UPDATE security.delivery d SET lease=NULL,lease_until=NULL,
  submitted_at=CASE WHEN j->>'receipt' IS NOT NULL THEN coalesce(submitted_at,clock_timestamp()) ELSE submitted_at END,
  receipt=coalesce(d.receipt,j->>'receipt'),
  delivered_at=CASE WHEN (j->>'delivered')::boolean THEN clock_timestamp() END,
  next_attempt=clock_timestamp()+make_interval(secs=>least(120,2^least(attempts,7)))
 FROM v WHERE d.event_id=(j->>'eventId')::uuid AND d.lease=(j->>'lease')::uuid
   AND d.lease_until>clock_timestamp() AND (d.receipt IS NULL OR j->>'receipt' IS NULL OR d.receipt=j->>'receipt')
 RETURNING to_jsonb(true);`;

async function reportMonitoring(job, target, fetcher) {
  const key = `security-${job.rule}`;
  const response = await fetcher(new URL("/v1/observations",target.origin),{
    method:"POST",redirect:"error",signal:AbortSignal.timeout(6000),
    headers:{ Authorization:`Bearer ${target.token}`,"Content-Type":"application/json" },
    body:JSON.stringify({ major:1,events:[{
      event_id:job.eventId,observed_at:Date.parse(job.openedAt),
      service:target.service,release:target.release,kind:"condition",outcome:"failure",
      check_id:key,operation:key,error_code:job.rule,severity:job.severity,
      context:{ stage:`org.${job.organization}`, reason:job.id },
    }] }),
  });
  if (![202,409].includes(response.status)) throw new Error("monitoring_unavailable");
  const { results } = await response.json();
  const receipt = results?.find((item) => item.eventId === job.eventId && item.recorded === true);
  if (!receipt) throw new Error("monitoring_receipt_invalid");
  return { receipt:job.eventId, delivered:false };
}

async function notify(job, target, evidence, transmit) {
  const result = await transmit(target.url,target.token,{
    code:job.rule,severity:job.severity,occurredAt:job.observedAt,
    environment:job.environment,organization:job.organization,
    evidence:new URL(`/v1/incidents/${job.id}`,evidence).href,
  },{ "Idempotency-Key":job.eventId });
  if (typeof result.receipt !== "string" || !/^[A-Za-z0-9._:-]{1,100}$/.test(result.receipt)
      || result.eventId !== job.eventId || !["accepted","delivered"].includes(result.status)) {
    throw new Error("critical_receipt_invalid");
  }
  return { receipt:result.receipt, delivered:result.status === "delivered" };
}

async function monitoringCritical(job,target,fetcher,checkDelivery) {
  const expected = job.channel==="escalation" ? job.eventId : job.id;
  let incidentId = job.receipt;
  if (!incidentId) {
    const response = await fetcher(new URL("/v1/observations",target.origin),{
      method:"POST",redirect:"error",signal:AbortSignal.timeout(6000),
      headers:{ Authorization:`Bearer ${target.token}`,"Content-Type":"application/json" },
      body:JSON.stringify({ major:1,events:[{
        event_id:expected,observed_at:Date.parse(job.openedAt),service:target.service,
        release:target.release,kind:"error",outcome:"failure",operation:`security-${job.rule}`,
        error_code:job.rule,severity:"critical",stack_signature:expected.replaceAll("-",""),
        context:{ stage:`org.${job.organization}`,reason:job.id },
      }] }),
    });
    if (![202,409].includes(response.status)) throw new Error("monitoring_unavailable");
    const { results } = await response.json();
    incidentId = results?.find((item) => item.eventId===expected && item.recorded===true)?.incidentId;
  }
  if (incidentId!==expected) throw new Error("monitoring_incident_receipt_invalid");
  if (!checkDelivery) return { receipt:incidentId,delivered:false };
  let delivered = false;
  try {
    const response = await fetcher(new URL(`/v1/deliveries/${incidentId}`,target.origin),{
      headers:{ Authorization:`Bearer ${target.readerToken}` },redirect:"error",signal:AbortSignal.timeout(6000),
    });
    if (response.ok) {
      const readback = await response.json();
      delivered = readback.incidentId===incidentId && readback.delivered===true;
    }
  } catch { /* The receipt survives; retry provider readback with the same incident ID. */ }
  return { receipt:incidentId,delivered };
}

export async function deliver(db, targets, { fetcher=fetch, transmit=post } = {}) {
  const jobs = await db(claim);
  await Promise.all(jobs.map(async (job) => {
    let outcome = { receipt:null, delivered:false };
    try {
      if (targets.viaMonitoring && job.severity==="critical") {
        const target = job.channel==="escalation" ? targets.escalation ?? targets.critical : targets.critical;
        outcome = await monitoringCritical(job,target,fetcher,job.channel!=="monitoring");
      } else {
        outcome = job.channel==="monitoring" ? await reportMonitoring(job,targets.monitoring,fetcher)
          : await notify(job,targets[job.channel],targets.evidence,transmit);
      }
    } catch { /* No receipt. A fenced retry keeps the original event ID. */ }
    if (!await db(complete,{ eventId:job.eventId,lease:job.lease,...outcome })) {
      throw new Error("stale_or_conflicting_delivery_receipt");
    }
  }));
  return jobs.length;
}

export function readIncident(db, operator, id) {
  return db(`WITH v AS (SELECT $input j)
    SELECT to_jsonb(i)-'episode'-'acknowledged_by' || jsonb_build_object(
      'organization',i.organization::text,'evidence',coalesce((
        SELECT jsonb_agg(jsonb_build_object('source',e.source,'receivedAt',e.received_at,'event',e.body) ORDER BY e.occurred_at)
        FROM security.evidence l JOIN security.events e
         ON (e.environment,e.source,e.id,e.organization)=(l.environment,l.source,l.event,i.organization)
        WHERE l.incident=i.id),'[]'),
      'delivery',coalesce((SELECT jsonb_agg(to_jsonb(d)-'lease'-'lease_until')
       FROM security.delivery d WHERE d.incident=i.id),'[]'))
    FROM security.incidents i,v WHERE (i.id,i.environment,i.organization)
      =((j->>'id')::uuid,j->>'environment',(j->>'organization')::bigint);`,
  { id,environment:operator.environment,organization:operator.organization });
}

export function acknowledge(db, operator, id) {
  return db(`WITH v AS (SELECT $input j)
   UPDATE security.incidents i SET acknowledged_at=coalesce(acknowledged_at,clock_timestamp()),
    acknowledged_by=coalesce(acknowledged_by,j->>'operator')
   FROM v WHERE (i.id,i.environment,i.organization)=((j->>'id')::uuid,j->>'environment',(j->>'organization')::bigint)
    AND EXISTS (SELECT FROM security.delivery d WHERE d.incident=i.id AND d.channel IN ('critical','escalation')
      AND d.delivered_at IS NOT NULL)
   RETURNING jsonb_build_object('id',i.id,'acknowledgedAt',acknowledged_at,'operator',acknowledged_by);`,
  { id,environment:operator.environment,organization:operator.organization,operator:operator.operator });
}
