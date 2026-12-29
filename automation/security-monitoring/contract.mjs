const uuidPattern = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/;
export const uuid = (value) => typeof value === "string" && uuidPattern.test(value);
export const label = (value) => typeof value === "string" && /^[a-z][a-z0-9_-]{0,47}$/.test(value);
export const scope = (value) => typeof value === "string" && /^[1-9][0-9]{0,18}$/.test(value)
  && BigInt(value) <= 9223372036854775807n;
export const object = (value) => value !== null && typeof value === "object" && !Array.isArray(value);
const keys = (value, names) => object(value) && Object.keys(value).length === names.length
  && names.every((key) => Object.hasOwn(value, key));
const nullable = (value, check) => value === null || check(value);
const time = (value) => typeof value === "string"
  && /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,6})?(?:Z|\+00:00)$/.test(value)
  && !value.startsWith("0000") && Number.isFinite(Date.parse(value))
  && new Date(value).toISOString().slice(0,19) === value.slice(0,19)
  && Date.parse(value) <= Date.now() + 60_000;
const permissions = new Set(["is_manager","is_editor","is_editor_view","is_editor_order",
  "is_editor_order_view","is_receptionist","is_approver","is_cleaning_crew","cleaning_access"]);
const roleSet = (value) => Array.isArray(value) && new Set(value).size === value.length
  && value.every((role) => permissions.has(role));
const datasets = new Set(["orders","people","feedback","report","events","speakers","places"]);
const permissionPaths = new Set(["occasion_edit","unit_edit","invitation","occasion_remove","unit_remove"]);

export function eventValid(e, kinds) {
  if (!keys(e, ["id","version","occurredAt","kind","outcome","unit","occasion","actor","service","delegatedActor","subject","correlation","context"])
      || !uuid(e.id) || e.version !== 1 || !time(e.occurredAt) || !kinds.includes(e.kind)
      || !nullable(e.unit,scope) || !nullable(e.occasion,scope) || (e.occasion !== null && e.unit === null)
      || ![e.actor,e.delegatedActor,e.subject,e.correlation].every((id) => nullable(id,uuid))
      || ![null,"gotrue","service_role"].includes(e.service)
      || (e.delegatedActor !== null && e.service !== "service_role")) return false;
  const c = e.context;
  const outcome = e.kind === "export_denied" ? "denied" : e.kind === "auth" && c?.action === "failure" ? "failure"
    : e.kind === "auth" && c?.action === "mfa_enroll_started" ? "attempt" : e.kind === "webmail_export" && c?.state !== "stream_complete" ? "failure" : "success";
  if (e.outcome !== outcome) return false;
  if (e.kind === "permission_changed") {
    return e.unit !== null && e.subject !== null && keys(c,["before","after","path"])
      && roleSet(c.before) && roleSet(c.after) && permissionPaths.has(c.path)
      && [...c.before].sort().join() !== [...c.after].sort().join();
  }
  if (e.kind === "export_authorized" || e.kind === "export_denied") {
    return e.occasion !== null && keys(c,["dataset"]) && datasets.has(c.dataset);
  }
  if (e.kind === "export_page") {
    return e.occasion !== null && keys(c,["dataset","rows"]) && datasets.has(c.dataset)
      && Number.isInteger(c.rows) && c.rows >= 0 && c.rows <= 50;
  }
  if (e.kind === "webmail_export") {
    return e.correlation !== null && keys(c,["state","bytes"])
      && ["stream_complete","stream_error","stream_cancelled","object_missing"].includes(c.state)
      && Number.isSafeInteger(c.bytes) && c.bytes>=0 && c.bytes<=2147483648
      && (c.state!=="object_missing" || c.bytes===0);
  }
  return e.kind === "auth" && keys(c,["action","privilege","contextChanged"])
    && ["login","password_verified","failure","mfa_enrolled","mfa_enroll_started","mfa_removed"].includes(c.action)
    && [true,false,null].includes(c.privilege) && [true,false,null].includes(c.contextChanged)
    && (e.actor !== null || c.privilege === null);
}

export function healthValid(value) {
  return keys(value, ["pending","lost","quarantined","oldestSeconds","cursorStalled","remainingPriority","remainingStandard"])
    && [value.pending,value.quarantined,value.oldestSeconds].every((n) => Number.isSafeInteger(n) && n >= 0)
    && typeof value.lost === "string" && /^\d{1,19}$/.test(value.lost)
    && typeof value.cursorStalled === "boolean"
    && [value.remainingPriority,value.remainingStandard].every((n) => n === null || Number.isSafeInteger(n) && n >= 0);
}
