import { createMonitoring } from "@festapp/monitoring";

const TARGETS = ["api.festapp.net"];
// Supabase Storage is retired; its intentional 410 is not backend health.
const CHECKS = [
  { path: "/auth/v1/health", expectedStatus: 401 },
  { path: "/rest/v1/", expectedStatus: 401 },
];
// Only public health codes may leave the protected RPC response.
const HEALTH_ALERT_CODES = [
  "email_paused", "quota_stale", "email_backlog", "email_provider_failed",
  "email_delivery_failed", "email_feedback_overdue", "first_login_poll_stale",
  "abuse_auth_backlog", "abuse_commitment_backlog", "abuse_ordinary_backlog",
  "abuse_cleanup_stale", "abuse_growth_stale",
];

async function probe(fetchImpl, host, check) {
  const started = Date.now();
  try {
    const response = await fetchImpl(`https://${host}${check.path}`, {
      method: "GET",
      redirect: "manual",
      signal: AbortSignal.timeout(10_000),
      headers: { "user-agent": "festapp-external-health/1" },
    });
    return {
      host,
      path: check.path,
      expected_status: check.expectedStatus,
      observed_status: response.status,
      duration_ms: Date.now() - started,
      pass: response.status === check.expectedStatus,
    };
  } catch (error) {
    return {
      host,
      path: check.path,
      expected_status: check.expectedStatus,
      observed_status: null,
      duration_ms: Date.now() - started,
      pass: false,
      error_class: error instanceof Error ? error.name : "UnknownError",
    };
  }
}

export async function probeEmailHealth(env, fetchImpl = fetch) {
  try {
    const response = await fetchImpl(new URL('/rest/v1/rpc/get_festapp_monitoring_health_v1', env.FESTAPP_API_URL), {
      method: 'POST', redirect: 'manual', signal: AbortSignal.timeout(10000),
      headers: { 'content-type': 'application/json', apikey: env.FESTAPP_ANON_KEY, Authorization: `Bearer ${env.FESTAPP_ANON_KEY}` },
      body: JSON.stringify({ p_token: env.FESTAPP_HEALTH_TOKEN }),
    });
    if (!response.ok) return { pass: false, reason: 'health_rpc_unavailable', http_status: response.status };
    const data = await response.json();
    if (typeof data.ok !== 'boolean' || !Array.isArray(data.alerts)) return { pass: false, reason: 'health_rpc_invalid' };
    const alerts = HEALTH_ALERT_CODES.filter(code => data.alerts.includes(code));
    if (data.alerts.some(code => !alerts.includes(code))) alerts.push('unknown_health_alert');
    return { pass: data.ok, reason: data.ok ? 'ok' : 'email_health_failed', count: data.alerts.length, alerts, stalled: alerts.includes('email_backlog') };
  } catch { return { pass: false, reason: 'health_rpc_unavailable' }; }
}

async function probeInbound(env, now) {
  try {
    const deadline = now.getTime() - 300_000;
    const state = await env.WEBMAIL_INBOUND_DB.prepare(`SELECT
      EXISTS(SELECT 1 FROM inbound_route_domains d
        JOIN inbound_route_versions v ON v.domain=d.domain AND v.version=d.active_version
        WHERE d.domain=? AND v.route_count=(SELECT count(*) FROM inbound_routes WHERE version=v.version)) AS routed,
      EXISTS(SELECT 1 FROM inbound_deliveries WHERE state='blocked') AS blocked,
      EXISTS(SELECT 1 FROM inbound_deliveries WHERE state='pending' AND accepted_at<=?) AS overdue,
      coalesce(scan_progress_at,0)<=? AS scan_stalled,
      EXISTS(SELECT 1 FROM inbound_deliveries WHERE event_seen_at IS NULL
        AND accepted_at>=events_enabled_at AND accepted_at<=?) AS event_overdue
      FROM inbound_control WHERE singleton=1`)
      .bind(env.WEBMAIL_INBOUND_DOMAIN, deadline, deadline, deadline).first();
    if (state?.routed !== 1) return 'inbound_routes_unavailable';
    if (state.blocked) return 'inbound_delivery_blocked';
    if (state.overdue) return 'inbound_delivery_overdue';
    if (state.scan_stalled) return 'inbound_scan_stalled';
    if (state.event_overdue) return 'inbound_event_overdue';
    return null;
  } catch {
    return 'inbound_ledger_unavailable';
  }
}

export async function runProbes(env, fetchImpl = fetch, now = new Date()) {
  const results = await Promise.all(TARGETS.flatMap((host) =>
    CHECKS.map((check) => probe(fetchImpl, host, check))));
  const [email, inboundIssue] = await Promise.all([
    probeEmailHealth(env, fetchImpl),
    env.WEBMAIL_INBOUND_DOMAIN ? probeInbound(env, now) : null,
  ]);
  const failed = results.some((result) => !result.pass) || !email.pass || Boolean(inboundIssue);
  const observedAt = now.toISOString();
  const record = {
    version: 1,
    observed_at: observedAt,
    probe_location: "cloudflare-worker",
    pass: !failed,
    results,
    email,
    ...(env.WEBMAIL_INBOUND_DOMAIN && { webmail_inbound: { pass: !inboundIssue, reason: inboundIssue ?? 'ok' } }),
  };
  const encoded = JSON.stringify(record);
  const key = `monitoring/${observedAt.slice(0, 10)}/${observedAt.replaceAll(":", "-")}.json`;
  await Promise.all([
    env.EVIDENCE_BUCKET.put(key, encoded, { httpMetadata: { contentType: "application/json" } }),
    env.EVIDENCE_BUCKET.put("monitoring/latest.json", encoded, { httpMetadata: { contentType: "application/json" } }),
  ]);
  // Monitoring owns incident alerts and missed-heartbeat detection.
  try {
    const monitor = createMonitoring({
      baseUrl: env.MONITORING_URL, token: env.MONITORING_TOKEN,
      service: 'festapp-probes', release: env.MONITORING_RELEASE ?? 'v1',
      fetch: env.MONITORING_SERVICE?.fetch.bind(env.MONITORING_SERVICE) ?? fetchImpl,
    });
    for (const host of TARGETS) {
      const checks = results.filter((result) => result.host === host);
      monitor.heartbeat('canonical-backend', {
        status: checks.every((check) => check.pass) ? 'ok' : 'failed',
        code: 'backend_health', context: { count: checks.filter((check) => !check.pass).length },
      });
    }
    monitor.heartbeat('email-delivery', {
      status: email.pass ? 'ok' : 'failed', code: 'email_health',
      context: {
        reason: email.alerts?.[0] ?? email.reason,
        count: email.count ?? 0,
      },
    });
    if (email.stalled) {
      // Report an error incident without the heartbeat warning delay. The
      // independent health RPC covers pending, retries, preparation and sends.
      monitor.reportError(new Error('Email queue stalled'), {
        code: 'email_queue_stalled', operation: 'email_delivery',
        context: { reason: 'due_over_five_minutes' },
      });
    }
    if (inboundIssue) {
      monitor.reportError(new Error('Webmail inbound delivery needs attention'), {
        code: 'webmail_inbound_unhealthy', operation: 'webmail_inbound',
        context: { reason: inboundIssue },
      });
    }
    const receipt = await monitor.close({ timeoutMs: 1000 });
    const expected = TARGETS.length + 1 + Number(Boolean(email.stalled)) + Number(Boolean(inboundIssue));
    if (receipt.status !== 'flushed' || receipt.receipts.length !== expected || receipt.dropped) throw new Error('monitoring_collection_failed');
  } catch {
    throw new Error('Festapp shared Monitoring collection failed');
  }
  if (failed) {
    console.error(JSON.stringify({ event: "festapp_self_hosted_probe_failed", observed_at: observedAt, results, email }));
    throw new Error("Festapp external health probe failed");
  }
  console.log(JSON.stringify({ event: "festapp_self_hosted_probe_passed", observed_at: observedAt }));
  return record;
}

export default {
  async scheduled(_controller, env, ctx) {
    ctx.waitUntil(runProbes(env));
  },
};
