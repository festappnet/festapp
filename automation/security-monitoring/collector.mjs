import { createServer } from "node:http";
import { timingSafeEqual } from "node:crypto";
import { eventValid, healthValid, uuid } from "./contract.mjs";

const maxBody = 64_000;

export function authorize(header, credentials) {
  if (typeof header !== "string" || !header.startsWith("Bearer ")) return null;
  const incoming = Buffer.from(header.slice(7));
  return credentials.find(({ token }) => {
    const expected = Buffer.from(token);
    return expected.length === incoming.length && timingSafeEqual(expected, incoming);
  }) ?? null;
}

export async function bodyOf(request,maximum = maxBody) {
  if (request.headers["content-type"] !== "application/json") throw new Error("content_type");
  const parts = [];
  let size = 0;
  for await (const part of request.iterator({ destroyOnReturn: false })) {
    size += part.length;
    if (size > maximum) throw new Error("size");
    parts.push(part);
  }
  return JSON.parse(Buffer.concat(parts).toString("utf8"));
}

export function reply(response, status, value) {
  response.writeHead(status, { "Content-Type": "application/json", "Cache-Control": "no-store",
    "Connection": "close" });
  response.end(JSON.stringify(value));
}

const receive = `WITH config AS (SELECT $input j)
 SELECT jsonb_agg(security.receive(j->>'environment',j->>'source',(j->>'organization')::bigint,event) ORDER BY n)
 FROM config, jsonb_array_elements(j->'events') WITH ORDINALITY AS x(event,n);`;
const pulse = `WITH config AS (SELECT $input j)
 INSERT INTO security.pulses(environment,source,organization,observed_at,health)
 SELECT j->>'environment',j->>'source',(j->>'organization')::bigint,clock_timestamp(),j->'health' FROM config
 ON CONFLICT(environment,source,organization) DO UPDATE SET observed_at=excluded.observed_at,health=excluded.health
 RETURNING to_jsonb(observed_at);`;

export function collector({ db, writers, observers, operators, readIncident, acknowledge, archive }) {
  let active = 0;
  const server = createServer({ requestTimeout: 10_000, headersTimeout: 5000 }, async (request, response) => {
    if (active >= 8) return reply(response,503,{ error:"busy" });
    active++;
    try {
      const { method, url } = request;
      const header = request.headers.authorization;
      if (method === "GET" && url === "/v1/health") {
        const observer = authorize(header,observers);
        if (!observer) return reply(response,403,{ error:"forbidden" });
        const health = await db(`WITH config AS (SELECT $input j)
          SELECT jsonb_build_object(
            'sources',coalesce((SELECT jsonb_agg(jsonb_build_object(
              'environment',p.environment,'organization',p.organization::text,'source',p.source,
              'observedAt',p.observed_at,'health',p.health)) FROM security.pulses p
              WHERE (p.environment,p.organization)=(j->>'environment',(j->>'organization')::bigint)),'[]'),
            'evaluation',coalesce((SELECT jsonb_agg(jsonb_build_object(
              'environment',j->>'environment','organization',j->>'organization','oldestSeconds',lag)) FROM (
                SELECT extract(epoch FROM clock_timestamp()-min(received_at)) AS lag
                FROM security.events e WHERE evaluated_at IS NULL
                AND (e.environment,e.organization)=(j->>'environment',(j->>'organization')::bigint)
              ) stats WHERE lag IS NOT NULL),'[]'),
            'sourceLagSeconds',coalesce((SELECT jsonb_object_agg(lag.source,lag.seconds) FROM (
              SELECT source,greatest(0,extract(epoch FROM max(e.received_at-e.occurred_at))) AS seconds
              FROM security.events e WHERE (e.environment,e.organization)=(j->>'environment',(j->>'organization')::bigint)
               AND e.received_at>=clock_timestamp()-interval '15 minutes' GROUP BY e.source
            ) lag),'{}'),
            'deliveryOldestSeconds',coalesce((SELECT extract(epoch FROM clock_timestamp()-min(d.first_due_at))
              FROM security.delivery d JOIN security.incidents i ON i.id=d.incident
              WHERE (i.environment,i.organization)=(j->>'environment',(j->>'organization')::bigint)
               AND d.first_due_at<=clock_timestamp() AND d.delivered_at IS NULL
               AND (d.channel<>'monitoring' OR d.submitted_at IS NULL)
               AND (d.channel<>'escalation' OR i.acknowledged_at IS NULL)),0)
          ) FROM config;`,{ environment:observer.environment,organization:observer.organization });
        return reply(response,200,health);
      }
      const match = /^\/v1\/incidents\/([0-9a-f-]+)(\/ack)?$/.exec(url);
      if (match && uuid(match[1])) {
        const operator = authorize(header,operators);
        if (!operator) return reply(response,403,{ error:"forbidden" });
        if (method === "GET" && !match[2]) {
          const incident = await readIncident(db,operator,match[1]);
          return reply(response,incident ? 200 : 404,incident);
        }
        if (method === "POST" && match[2]) {
          const receipt = await acknowledge(db,operator,match[1]);
          return reply(response,receipt ? 200 : 404,receipt);
        }
      }
      if (method !== "POST" || !["/v1/events","/v1/pulse"].includes(url)) {
        return reply(response,404,{ error:"unknown_route" });
      }
      const writer = authorize(header,writers);
      if (!writer) return reply(response,403,{ error:"forbidden" });
      const { environment, organization, source, kinds } = writer;
      let payload;
      try { payload = await bodyOf(request); }
      catch { return reply(response,400,{ error:"invalid_body" }); }
      if (url === "/v1/pulse") {
        if (!healthValid(payload)) return reply(response,422,{ error:"invalid_health" });
        const observedAt = await db(pulse,{ environment,organization,source,health:payload });
        return reply(response,202,{ observedAt });
      }
      if (!Array.isArray(payload) || payload.length < 1 || payload.length > 100) {
        return reply(response,422,{ error:"invalid_batch" });
      }
      // Canonical key order also gives overlapping sender batches one lock order.
      const events = payload.filter((event) => eventValid(event,kinds)).sort((a,b) => a.id.localeCompare(b.id));
      const outcomes = events.length ? await db(receive,{ environment,organization,source,events }) : [];
      if (archive) {
        const accepted = events.filter((_,index) => outcomes[index]==="recorded");
        if (accepted.length) await archive({ environment,organization,source,events:accepted });
      }
      const results = payload.map(() => "invalid");
      const positions = new Map(payload.map((value,index) => [value,index]));
      events.forEach((value,i) => { results[positions.get(value)] = outcomes[i]; });
      return reply(response,202,{ results });
    } catch {
      return reply(response,503,{ error:"temporarily_unavailable" });
    } finally { active--; }
  });
  server.maxConnections = 32;
  return server;
}
