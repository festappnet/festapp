import { chmod, chown, realpath, stat } from "node:fs/promises";
import { createServer, request } from "node:http";
import { dirname, isAbsolute, normalize } from "node:path";
import { bodyOf, reply } from "./collector.mjs";
import { uuid } from "./contract.mjs";
import { database } from "./db.mjs";
import { sourceStatements } from "./sender.mjs";

const operations = new Map(Object.entries(sourceStatements).map(([name, sql]) => [sql, name]));
const outcomes = new Set(["confirmed","retry","invalid","conflict"]);

function validInput(operation,input) {
  if (!input || Object.getPrototypeOf(input)!==Object.prototype) return false;
  const count = Object.keys(input).length;
  if (operation==="finish") {
    return count===3 && uuid(input.id) && uuid(input.lease) && outcomes.has(input.outcome);
  }
  if (operation==="auth-finish") return count===1 && uuid(input.lease);
  return count===0;
}

function restrictedServer(db) {
  let active = 0;
  const server = createServer({ headersTimeout:3000,requestTimeout:5000,connectionsCheckingInterval:1000 },async (req,res) => {
    const operation = req.url.slice(1);
    if (req.method!=="POST" || !Object.hasOwn(sourceStatements,operation)) {
      return reply(res,404,{ error:"unknown_source_operation" });
    }
    if (active >= 2) return reply(res,503,{ error:"relay_busy" });
    active++;
    try {
      let input;
      try { input = await bodyOf(req,256); }
      catch { return reply(res,422,{ error:"invalid_source_input" }); }
      if (!validInput(operation,input)) return reply(res,422,{ error:"invalid_source_input" });
      return reply(res,200,await db(sourceStatements[operation],input));
    } catch {
      return reply(res,503,{ error:"source_db_unavailable" });
    } finally { active--; }
  });
  server.maxConnections = 4;
  return server;
}

function socketPath(path) {
  if (typeof path!=="string" || !isAbsolute(path) || normalize(path)!==path || Buffer.byteLength(path)>100
      || path.includes("\0")) throw new Error("invalid_relay_socket");
  return path;
}

// Each socket gets its own OS group and fixed PostgreSQL login. Relay
// processes have no database credentials or socket permissions for other scopes.
export async function listenRelayBroker(identities) {
  if (!Array.isArray(identities) || identities.length===0) throw new Error("invalid_relay_identities");
  const uid = process.getuid();
  const paths = new Set();
  const groups = new Set();
  const roles = new Set();
  const servers = [];
  const close = () => Promise.all(servers.map((server) => new Promise((resolve) => server.close(resolve))));
  for (const { path,gid,dsn } of identities) {
    const parent = dirname(socketPath(path));
    const dir = await stat(parent);
    const role = decodeURIComponent(new URL(dsn).username);
    if (paths.has(path) || !Number.isInteger(gid) || gid<1 || groups.has(gid) || !role || roles.has(role)
        || !dir.isDirectory() || dir.uid!==uid || (dir.mode&0o022)!==0 || await realpath(parent)!==parent) {
      throw new Error("invalid_relay_identity");
    }
    paths.add(path); groups.add(gid); roles.add(role);
  }
  for (const { path,gid,dsn } of identities) {
    try {
      const server = restrictedServer(database(dsn));
      // Start owner-only before granting the exact organization group.
      const originalMask = process.umask(0o077);
      let listening;
      try {
        listening = new Promise((resolve,reject) => {
          server.once("error",reject);
          server.listen(path,resolve);
        });
      } finally { process.umask(originalMask); }
      await listening;
      servers.push(server);
      await chown(path,uid,gid);
      await chmod(path,0o660);
    } catch (error) {
      await close();
      throw error;
    }
  }
  return close;
}

export function relayDatabase(path) {
  socketPath(path);
  return (sql,input = {}) => new Promise((resolve,reject) => {
    const operation = operations.get(sql);
    if (!operation || !validInput(operation,input)) {
      return reject(new Error("invalid_source_operation"));
    }
    const body = JSON.stringify(input);
    const outgoing = request({ socketPath:path,path:`/${operation}`,method:"POST",agent:false,
      signal:AbortSignal.timeout(20_000),
      headers:{ "Content-Type":"application/json","Content-Length":Buffer.byteLength(body) } },async (res) => {
      try {
        const parts = [];
        let length = 0;
        if (res.statusCode!==200) throw new Error();
        for await (const part of res) {
          length+=part.length;
          if (length>1_000_000) throw new Error();
          parts.push(part);
        }
        resolve(JSON.parse(Buffer.concat(parts).toString("utf8")));
      } catch {
        res.destroy();
        reject(new Error("relay_broker_unavailable"));
      }
    });
    outgoing.on("error",() => reject(new Error("relay_broker_unavailable")));
    outgoing.end(body);
  });
}
