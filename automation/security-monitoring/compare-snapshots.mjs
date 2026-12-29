import { pathToFileURL } from "node:url";
import { readFile } from "node:fs/promises";
import { scope,uuid } from "./contract.mjs";

function index(snapshot) {
  if (!snapshot?.complete || !scope(snapshot.organization)
    || !Number.isFinite(Date.parse(snapshot.observedAt)) || !Array.isArray(snapshot.grants)
    || snapshot.grants.length > 10_000) throw new Error("invalid_snapshot");
  const rows = new Map();
  for (const grant of snapshot.grants) {
    if (!scope(grant.id) || !uuid(grant.actor) || !["organization","unit","occasion"].includes(grant.kind)
      || !Array.isArray(grant.roles) || grant.roles.some((role) => !/^is_[a-z_]+$|^cleaning_access$/.test(role))) {
      throw new Error("invalid_grant");
    }
    const key = `${grant.kind}/${grant.id}/${grant.actor}`;
    if (rows.has(key)) throw new Error("duplicate_grant");
    rows.set(key,[...grant.roles].sort());
  }
  return rows;
}

export function compare(before,after) {
  const prior = index(before);
  const latest = index(after);
  if (before.organization !== after.organization || Date.parse(before.observedAt) >= Date.parse(after.observedAt)) {
    throw new Error("incomparable_snapshots");
  }
  const changes = [];
  for (const key of new Set([...prior.keys(),...latest.keys()])) {
    const oldRoles = prior.get(key) ?? [];
    const newRoles = latest.get(key) ?? [];
    if (oldRoles.join() !== newRoles.join()) {
      const [kind,scopeId,subject] = key.split("/");
      changes.push({ kind,scopeId,subject,before:oldRoles,after:newRoles });
    }
  }
  return { organization:before.organization,from:before.observedAt,to:after.observedAt,changes };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  try {
    const snapshots = await Promise.all(process.argv.slice(2).map(async (path) => JSON.parse(await readFile(path,"utf8"))));
    if (snapshots.length !== 2) throw new Error("two_snapshots_required");
    process.stdout.write(JSON.stringify(compare(...snapshots))+"\n");
  } catch {
    console.error("security_monitoring_snapshot_compare_failed");
    process.exitCode = 1;
  }
}
