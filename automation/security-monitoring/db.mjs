import { spawn } from "node:child_process";
import { normalize } from "node:path";

// SQL source is fixed. Untrusted values travel as a single encoded JSON
// parameter. Keep DSNs and customer data out of argv and diagnostics.
export function database(dsn, { fixtureDiagnostics } = {}) {
  if (!dsn) throw new Error("database_configuration_required");
  const url = new URL(dsn);
  if (!["postgresql:","postgres:"].includes(url.protocol) || !url.hostname || !url.username
    || url.pathname.length < 2 || url.hash) throw new Error("invalid_database_configuration");
  const env = Object.fromEntries(Object.entries(process.env).filter(([key]) => !key.startsWith("PG")));
  Object.assign(env,{
    PGHOST:url.hostname.replace(/^\[|\]$/g,""), PGPORT:url.port || "5432",
    PGUSER:decodeURIComponent(url.username), PGPASSWORD:decodeURIComponent(url.password),
    PGDATABASE:decodeURIComponent(url.pathname.slice(1)), PGCONNECT_TIMEOUT:"5",
    PGOPTIONS:"-c statement_timeout=10000 -c lock_timeout=5000",
    PGSSLMODE:"verify-full",
  });
  const loopback = ["127.0.0.1","localhost","[::1]"].includes(url.hostname);
  const socket = url.searchParams.get("socket");
  if (socket!==null) {
    if (!loopback || !/^\/[A-Za-z0-9._/-]+$/.test(socket) || normalize(socket)!==socket
      || url.searchParams.getAll("socket").length!==1 || url.searchParams.has("sslrootcert")
      || url.searchParams.has("sslmode") && url.searchParams.get("sslmode")!=="disable") {
      throw new Error("invalid_database_socket");
    }
    env.PGHOST = socket;
    env.PGSSLMODE = "disable";
  }
  for (const [key,value] of url.searchParams) {
    if (key === "sslmode" && (value === "verify-full" || (loopback && value === "disable"))) env.PGSSLMODE = value;
    else if (key === "sslrootcert") env.PGSSLROOTCERT = value;
    else if (key!=="socket") throw new Error("invalid_database_option");
  }
  return (statement, input = {}) => new Promise((resolve, reject) => {
    const encoded = Buffer.from(JSON.stringify(input)).toString("base64");
    const param = `(convert_from(decode('${encoded}','base64'),'UTF8')::jsonb)`;
    const sql = statement.replaceAll("$input", () => param);
    const child = spawn("psql", ["-XqAt", "-v", "ON_ERROR_STOP=1"], {
      env,
      stdio: ["pipe", "pipe", fixtureDiagnostics ? "pipe" : "ignore"],
      signal: AbortSignal.timeout(17_000),
    });
    let stdout = "";
    child.stderr?.setEncoding("utf8");
    child.stderr?.on("data", fixtureDiagnostics);
    child.stdout.setEncoding("utf8");
    child.stdout.on("data", (chunk) => { stdout += chunk; });
    child.stdin.on("error", () => {});
    child.on("error", () => reject(new Error("database_unavailable")));
    child.on("close", (code) => {
      if (code !== 0) return reject(new Error("database_operation_failed"));
      try { resolve(stdout.trim() ? JSON.parse(stdout) : null); }
      catch { reject(new Error("invalid_database_reply")); }
    });
    child.stdin.end(sql);
  });
}
