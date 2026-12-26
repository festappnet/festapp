import assert from "node:assert/strict";
import test from "node:test";
import { runProbes } from "../src/index.mjs";

function environment(writes) {
  return {
    MONITORING_URL: "https://monitor.example/", MONITORING_TOKEN: "fixture-monitoring-token-123456789012345",
    FESTAPP_API_URL: "https://api.festapp.net", FESTAPP_ANON_KEY: "fixture-anon", FESTAPP_HEALTH_TOKEN: "fixture-health",
    EVIDENCE_BUCKET: { async put(key, value) { writes.push({ key, value: JSON.parse(value) }); } },
  };
}
function transport({ requests, batches, backendFailed = false, emailFailed = false, unrecorded = false, emailAlerts = ["email_backlog"] }) {
  return async (target, init) => {
    const url = String(target); requests.push(url);
    if (url.startsWith("https://monitor.example/")) {
      const batch = JSON.parse(init.body); batches.push(batch);
      return Response.json({ results: unrecorded ? [] : batch.events.map(e => ({ eventId: e.event_id, recorded: true })) }, { status: 202 });
    }
    assert.equal(new URL(url).hostname, "api.festapp.net", "no external heartbeat destination is contacted");
    if (url.endsWith("/get_festapp_monitoring_health_v1")) return Response.json({ ok: !emailFailed, alerts: emailFailed ? emailAlerts : [] });
    return new Response("", { status: backendFailed ? 503 : 401 });
  };
}

test("healthy probes retain evidence and report only through Monitoring without Healthchecks configuration", async () => {
  const writes = [], requests = [], batches = [];
  const result = await runProbes(environment(writes), transport({ requests, batches }), new Date("2026-09-02T19:00:00Z"));
  assert.equal(result.pass, true);
  assert.equal(result.results.length, 2);
  assert.deepEqual(writes.map(({ key }) => key), ["monitoring/2026-09-02/2026-09-02T19-00-00.000Z.json", "monitoring/latest.json"]);
  assert.equal(batches.length, 1);
  assert.equal(batches[0].events.length, 2);
  assert.equal(requests.at(-1), "https://monitor.example/v1/observations");
});

test("failed backend probes are persisted and sent to Monitoring", async () => {
  const writes = [], requests = [], batches = [];
  await assert.rejects(runProbes(environment(writes), transport({ requests, batches, backendFailed: true })), /external health probe failed/);
  assert.equal(writes[0].value.pass, false);
  assert.equal(batches[0].events.find(e => e.check_id === "canonical-backend").outcome, "failure");
});

test("unrecorded observations fail collection without an external fallback", async () => {
  const writes = [], requests = [], batches = [];
  await assert.rejects(runProbes(environment(writes), transport({ requests, batches, unrecorded: true })), /shared Monitoring collection failed/);
  assert.equal(writes.length, 2);
  assert.equal(requests.at(-1), "https://monitor.example/v1/observations");
});

test("email queue health failure shares the same SDK batch", async () => {
  const writes = [], requests = [], batches = [];
  await assert.rejects(runProbes(environment(writes), transport({ requests, batches, emailFailed: true })), /external health probe failed/);
  assert.equal(batches.length, 1);
  assert.equal(batches[0].events.length, 3);
  assert.equal(batches[0].events.find(e => e.check_id === "email-delivery").outcome, "failure");
  const incident = batches[0].events.find(e => e.error_code === "email_queue_stalled");
  assert.equal(incident.kind, "error");
  assert.equal(incident.operation, "email_delivery");
  assert.deepEqual(incident.context, { reason: "due_over_five_minutes" });
});


test("other health failures retain heartbeat reporting without inventing a stalled queue", async () => {
  const writes = [], requests = [], batches = [];
  await assert.rejects(runProbes(environment(writes), transport({
    requests, batches, emailFailed: true, emailAlerts: ["unexpected-backend-string", "abuse_ordinary_backlog", "quota_stale"],
  })), /external health probe failed/);
  assert.equal(batches[0].events.length, 2);
  assert.equal(batches[0].events.some(e => e.error_code === "email_queue_stalled"), false);
  assert.deepEqual(batches[0].events.find(e => e.check_id === "email-delivery").context, { reason: "quota_stale", count: 3 });
  assert.deepEqual(writes[0].value.email.alerts, ["quota_stale", "abuse_ordinary_backlog", "unknown_health_alert"]);
});

test("a stalled queue incident must be recorded, not just its heartbeat", async () => {
  const writes = [], requests = [], batches = [];
  const base = transport({ requests, batches, emailFailed: true });
  const fetchImpl = async (target, init) => {
    const response = await base(target, init);
    if (!String(target).startsWith("https://monitor.example/")) return response;
    const batch = JSON.parse(init.body);
    return Response.json({ results: batch.events.filter(e => e.kind !== "error").map(e => ({ eventId: e.event_id, recorded: true })) }, { status: 202 });
  };
  await assert.rejects(runProbes(environment(writes), fetchImpl), /shared Monitoring collection failed/);
});


test("retired Storage returning 410 does not fail active backend monitoring", async () => {
  const writes = [], requests = [], batches = [];
  const base = transport({ requests, batches });
  const result = await runProbes(environment(writes), async (target, init) => {
    if (new URL(String(target)).pathname.startsWith("/storage/v1")) {
      requests.push(String(target));
      return new Response("Gone", { status: 410 });
    }
    return base(target, init);
  });
  assert.equal(result.pass, true);
  assert.deepEqual(result.results.map(({ path }) => path), ["/auth/v1/health", "/rest/v1/"]);
  assert.equal(requests.some(url => new URL(url).pathname.startsWith("/storage/v1")), false);
  assert.equal(batches[0].events.find(e => e.check_id === "canonical-backend").outcome, "success");
});


test("inbound backlog is reported outside Webmail even when the backend is unavailable", async () => {
  const writes = [], requests = [], batches = [];
  const now = new Date("2026-12-14T19:00:00Z");
  const env = {
    ...environment(writes),
    WEBMAIL_INBOUND_DOMAIN: "absolventskyvelehrad.cz",
    WEBMAIL_INBOUND_DB: {
      prepare(query) {
        assert.match(query, /state='pending' AND accepted_at<=/);
        return { bind(domain, threshold) {
          assert.equal(domain, env.WEBMAIL_INBOUND_DOMAIN);
          assert.equal(threshold, now.getTime() - 300_000);
          return { async first() { return { routed: 1, blocked: 0, overdue: 1 }; } };
        } };
      },
    },
  };
  await assert.rejects(runProbes(env, transport({ requests, batches, backendFailed: true }), now), /external health probe failed/);
  const event = batches[0].events.find(item => item.error_code === "webmail_inbound_unhealthy");
  assert.deepEqual(event.context, { reason: "inbound_delivery_overdue" });
  assert.deepEqual(writes[0].value.webmail_inbound, { pass: false, reason: "inbound_delivery_overdue" });
});

test("the inbound watchdog detects stale scans and missing object-create events without exposing mail", async () => {
  const { DatabaseSync } = await import("node:sqlite");
  const { readFileSync } = await import("node:fs");
  const now = new Date("2026-12-26T19:00:00Z");
  const db = new DatabaseSync(":memory:");
  try {
    for (const migration of ["0001_inbound", "0002_inbound_recovery"]) {
      db.exec(readFileSync(new URL(`../../../apps/webmail/d1/${migration}.sql`, import.meta.url), "utf8"));
    }
    db.exec("INSERT INTO inbound_route_versions VALUES(1,'mail.invalid',1);" +
      "INSERT INTO inbound_routes VALUES(1,'mail.invalid','inbox@mail.invalid','private-box');" +
      "INSERT INTO inbound_route_domains VALUES('mail.invalid',1);");
    const writes = [], requests = [], batches = [];
    const env = {
      ...environment(writes), WEBMAIL_INBOUND_DOMAIN: "mail.invalid",
      WEBMAIL_INBOUND_DB: { prepare: query => ({ bind: (...args) => ({
        first: async () => db.prepare(query).get(...args),
      }) }) },
    };
    const check = () => runProbes(env, transport({ requests, batches }), now);
    await assert.rejects(check(), /external health probe failed/);
    assert.equal(writes.at(-1).value.webmail_inbound.reason, "inbound_scan_stalled");
    db.prepare("UPDATE inbound_control SET scan_progress_at=?,events_enabled_at=?").run(now.getTime(), now.getTime() - 600000);
    db.prepare("INSERT INTO inbound_deliveries (id, mailbox_id, raw_hash, route_version, accepted_at, state, next_at) VALUES('private-id','private-box','hash',1,?,'delivered',0)").run(now.getTime() - 300000);
    await assert.rejects(check(), /external health probe failed/);
    assert.equal(writes.at(-1).value.webmail_inbound.reason, "inbound_event_overdue");
    assert.ok(!JSON.stringify(batches).includes("private-"));
    db.prepare("UPDATE inbound_deliveries SET event_seen_at=?").run(now.getTime());
    assert.equal((await check()).pass, true);
  } finally { db.close(); }
});
