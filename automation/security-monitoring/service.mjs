import { readFile, stat } from "node:fs/promises";
import { createArchive } from "./archive.mjs";
import { collector } from "./collector.mjs";
import { scope,label } from "./contract.mjs";
import { database } from "./db.mjs";
import { createDenialRelay } from "./db-log.mjs";
import { acknowledge,deliver,readIncident } from "./delivery.mjs";
import { createEvaluator } from "./evaluator.mjs";
import { listenRelayBroker,relayDatabase } from "./relay-broker.mjs";
import { sendAuth,sendOutbox } from "./sender.mjs";
import { createMonitoringHeartbeat,inspectCollector } from "./watchdog.mjs";

const permittedKinds = ["permission_changed","export_authorized","export_denied","export_page","auth","webmail_export"];
function validToken(token) {
  return typeof token === "string" && /^[A-Za-z0-9._~+/-]{32,160}$/.test(token);
}
function requireValue(condition) {
  if (!condition) throw new Error("invalid_service_configuration");
}
function scopeConfig(value) {
  requireValue(label(value?.environment) && scope(value?.organization));
}
function endpoint(value, origin = true) {
  const url = new URL(value);
  const local = ["127.0.0.1","[::1]","localhost"].includes(url.hostname);
  requireValue((url.protocol === "https:" || local && url.protocol === "http:")
    && !url.search && !url.hash && !url.username && !url.password && (!origin || url.pathname === "/"));
  return url;
}
function validateCredentials(config) {
  const credentials = [...config.writers,...config.operators,...config.observers];
  const tokens = new Set();
  for (const identity of credentials) {
    scopeConfig(identity);
    requireValue(validToken(identity.token) && !tokens.has(identity.token));
    tokens.add(identity.token);
  }
  const sources = new Set();
  for (const writer of config.writers) {
    const key = `${writer.environment}/${writer.source}`;
    requireValue(label(writer.source) && !sources.has(key) &&
      Array.isArray(writer.kinds) && writer.kinds.length && writer.kinds.every((kind) => permittedKinds.includes(kind)));
    sources.add(key);
  }
  for (const operator of config.operators) requireValue(label(operator.operator));
}
function validateDelivery(targets) {
  const monitoring = endpoint(targets.monitoring.origin);
  endpoint(targets.evidence);
  if (targets.viaMonitoring===true) {
    const destinations = [targets.critical,...(targets.escalation ? [targets.escalation] : [])];
    const identities = [targets.monitoring,...destinations];
    requireValue(identities.every((identity) => endpoint(identity.origin).origin===monitoring.origin
      && label(identity.service) && label(identity.release)));
    const tokens = [...identities.map(({ token }) => token),...destinations.map(({ readerToken }) => readerToken)];
    requireValue(tokens.every(validToken) && new Set(tokens).size===tokens.length);
    return;
  }
  requireValue(targets.viaMonitoring===undefined || targets.viaMonitoring===false);
  const critical = endpoint(targets.critical.url,false);
  const escalation = endpoint(targets.escalation.url,false);
  requireValue(monitoring.origin !== critical.origin && monitoring.origin !== escalation.origin
    && critical.href !== escalation.href && label(targets.monitoring.service) && label(targets.monitoring.release));
  const tokens = [targets.monitoring.token,targets.critical.token,targets.escalation.token];
  requireValue(tokens.every(validToken) && new Set(tokens).size === tokens.length);
}
function monitoringHealthJob(config) {
  const { monitoring,targets } = config.monitoringHealth;
  endpoint(monitoring.origin);
  requireValue(label(monitoring.service) && label(monitoring.release) && validToken(monitoring.token)
    && Array.isArray(targets) && targets.length>0 && targets.length<=50);
  const checks = new Set();
  const configured = targets.map((target) => {
    scopeConfig(target);
    const observer = config.observers.find((entry) => entry.environment===target.environment
      && entry.organization===target.organization);
    const checkId = `security-collection-${target.organization}`;
    requireValue(observer && !checks.has(checkId) && Number.isInteger(target.grace)
      && target.grace>=60 && target.grace<=3600 && Array.isArray(target.sources)
      && target.sources.length>0 && target.sources.every(label));
    checks.add(checkId);
    return { ...target,checkId,token:observer.token,origin:`http://127.0.0.1:${config.port}` };
  });
  return createMonitoringHeartbeat(configured,monitoring);
}

const [mode,configPath,execution] = process.argv.slice(2);
let shutdown = false;
let timer;
let unblock;
let server;
let closeBroker;
function stop() {
  shutdown = true;
  if (timer) clearTimeout(timer);
  unblock?.();
  server?.close();
  closeBroker?.();
}
process.once("SIGTERM",stop);
process.once("SIGINT",stop);

async function main() {
  requireValue(["collector","relay","relay-broker","watchdog","denial-relay"].includes(mode) && configPath);
  const oneShot = execution==="--once" && mode==="relay";
  requireValue(execution===undefined || oneShot);
  const metadata = await stat(configPath);
  requireValue(metadata.isFile() && (metadata.mode & 0o077) === 0);
  const config = JSON.parse(await readFile(configPath,"utf8"));
  if (mode==="relay-broker") {
    closeBroker = await listenRelayBroker(config.identities);
    if (shutdown) await closeBroker();
    return;
  }
  if (mode==="relay") requireValue(Boolean(config.socket)!==Boolean(config.database));
  const db = mode==="denial-relay" ? null : mode==="relay" && config.socket
    ? relayDatabase(config.socket) : database(config.database);
  requireValue(oneShot || Number.isInteger(config.intervalMs) && config.intervalMs>=1000 && config.intervalMs<=60_000);
  let jobs;
  if (mode === "denial-relay") {
    endpoint(config.origin);
    requireValue(/^[0-9a-f]{64}$/.test(config.signatureKey) && config.container==="supabase-db"
      && typeof config.cursor==="string" && config.cursor.startsWith("/")
      && Number.isFinite(Date.parse(config.startAt)) && Array.isArray(config.scopes) && config.scopes.length);
    requireValue(config.logReader===undefined || typeof config.logReader==="string"
      && /^\/opt\/festapp-security-monitoring\/releases\/[a-f0-9]{40}\/automation\/security-monitoring\/export-denial-logs\.py$/.test(config.logReader));
    const organizations = new Set();
    for (const entry of config.scopes) {
      requireValue(scope(entry.organization) && validToken(entry.token) && !organizations.has(entry.organization));
      organizations.add(entry.organization);
    }
    jobs = [createDenialRelay(config)];
  } else if (mode === "relay") {
    const origin = endpoint(config.origin);
    requireValue(validToken(config.token) && (!config.authToken || validToken(config.authToken) && config.authToken !== config.token));
    jobs = [() => sendOutbox(db,origin,config.token)];
    if (config.authToken) jobs.push(() => sendAuth(db,origin,config.authToken));
  } else {
    validateCredentials(config);
    if (config.delivery) validateDelivery(config.delivery);
    else requireValue(!await db("SELECT to_jsonb(EXISTS(SELECT FROM security.policies WHERE mode='alert'));"));
    requireValue(Number.isInteger(config.port) && config.port > 0 && config.port <= 65535);
    await db("SELECT to_jsonb(count(*)) FROM security.policies;");
    const productionWriter = config.writers.some((writer) => writer.environment==="production");
    if (mode==="collector" && productionWriter) requireValue(config.archive);
    const archive = config.archive && await createArchive(config.archive);
    server = collector({ ...config,db,acknowledge,readIncident,archive });
    await new Promise((resolve,reject) => {
      server.once("error",reject);
      server.listen(config.port,"127.0.0.1",resolve);
    });
    jobs = config.delivery ? [() => deliver(db,config.delivery)] : [];
    if (mode === "collector") {
      jobs.unshift(createEvaluator(db));
      if (config.monitoringHealth) jobs.push(monitoringHealthJob(config));
    }
    if (mode === "watchdog") {
      requireValue(Array.isArray(config.targets) && config.targets.length);
      for (const target of config.targets) {
        scopeConfig(target);
        endpoint(target.origin);
        requireValue(validToken(target.token) && Number.isInteger(target.grace) && target.grace >= 60
          && target.grace <= 3600 && Array.isArray(target.sources) && target.sources.length
          && target.sources.every(label));
      }
      jobs.unshift(() => Promise.all(config.targets.map((target) => inspectCollector(db,target))));
    }
  }
  let lastError = 0;
  while (!shutdown) {
    const results = await Promise.allSettled(jobs.map((job) => job()));
    const failed = results.some((result) => result.status === "rejected");
    if (failed && Date.now()-lastError>=60_000) {
      console.error(JSON.stringify({ event:"security_monitoring_tick_failed",mode }));
      lastError=Date.now();
    }
    if (oneShot) {
      process.exitCode = failed ? 1 : 0;
      return;
    }
    if (!shutdown) await new Promise((resolve) => {
      unblock=resolve;
      timer=setTimeout(resolve,config.intervalMs);
    });
  }
}
try { await main(); }
catch {
  console.error(JSON.stringify({ event:"security_monitoring_start_failed" }));
  stop();
  process.exitCode=1;
}
