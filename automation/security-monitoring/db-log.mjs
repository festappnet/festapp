import { spawn } from "node:child_process";
import { createHmac,randomUUID,timingSafeEqual } from "node:crypto";
import { open,readFile,rename,unlink } from "node:fs/promises";
import { dirname } from "node:path";
import { eventValid,scope } from "./contract.mjs";
import { post } from "./sender.mjs";

const envelope = /\bLOG:\s+festapp_security_export_denied_v1 ([0-9a-f]{64}) (\{[^\r\n]+\})$/;
const maxOutputBytes = 4_000_000;
const overlap = 15_000;
const window = 60_000;

export function authenticatedDenial(line,key) {
  const match = envelope.exec(line);
  if (!match) return null;
  const got = Buffer.from(match[1],"hex");
  const expected = createHmac("sha256",key).update(match[2],"utf8").digest();
  if (!timingSafeEqual(expected,got)) return null;
  const decoded = JSON.parse(match[2]);
  if (!scope(decoded.organization) || !eventValid(decoded.event,["export_denied"])) throw new Error("invalid_signed_denial");
  return decoded;
}

function readBoundedDockerLogs(container,from,to,reader) {
  return new Promise((resolve,reject) => {
    const args = ["logs","--since",new Date(from).toISOString(),"--until",new Date(to).toISOString(),container];
    const child = spawn(reader ? "/usr/bin/sudo" : "docker",reader ? ["-n",reader,...args] : args,{
      stdio:["ignore","pipe","pipe"],signal:AbortSignal.timeout(10_000),
    });
    let count = 0;
    const chunks = [];
    function consume(chunk) {
      count+=chunk.length;
      if (count>maxOutputBytes) child.kill();
      else chunks.push(chunk);
    }
    child.stdout.on("data",consume);
    child.stderr.on("data",consume);
    child.on("error",() => reject(new Error("postgres_logs_unavailable")));
    child.on("close",(status) => {
      if (count>maxOutputBytes || reader && status===75) reject(new Error("postgres_logs_window_too_large"));
      else if (status!==0) reject(new Error("postgres_logs_unavailable"));
      else resolve(Buffer.concat(chunks).toString("utf8"));
    });
  });
}

async function checkpoint(path,last) {
  const temporary = `${path}.${randomUUID()}.incoming`;
  const handle = await open(temporary,"wx",0o600);
  try {
    try {
      await handle.writeFile(JSON.stringify({ last })+"\n");
      await handle.sync();
    } finally { await handle.close(); }
    await rename(temporary,path);
    const dir = await open(dirname(path),"r");
    try { await dir.sync(); } finally { await dir.close(); }
  } finally { await unlink(temporary).catch((error) => { if (error.code!=="ENOENT") throw error; }); }
}

export function createDenialRelay(config,{ read,transmit=post,now=Date.now } = {}) {
  const key = Buffer.from(config.signatureKey,"hex");
  let batchWindow = window;
  return async () => {
    const saved = await readFile(config.cursor,"utf8").then(JSON.parse).catch((error) => {
      if (error.code!=="ENOENT") throw error;
      return { last:Date.parse(config.startAt) };
    });
    const from = saved.last;
    if (!Number.isSafeInteger(from) || from>now() || from<=0) throw new Error("invalid_db_log_cursor");
    const until = Math.min(now()-3000,from+batchWindow);
    if (until<=from) return;
    let lines;
    try { lines=await (read ?? readBoundedDockerLogs)(config.container,from-overlap,until,config.logReader); }
    catch (error) {
      if (error.message==="postgres_logs_window_too_large") batchWindow=Math.max(1000,batchWindow/2);
      throw error;
    }
    const byScope = new Map(config.scopes.map((value) => [value.organization,new Map()]));
    for (const line of lines.split("\n")) {
      const row = authenticatedDenial(line,key);
      if (row && byScope.has(row.organization)) byScope.get(row.organization).set(row.event.id,row.event);
    }
    for (const { organization,token } of config.scopes) {
      const events = [...byScope.get(organization).values()];
      for (let index=0; index<events.length; index+=50) {
        const batch = events.slice(index,index+50);
        const result = await transmit(new URL("/v1/events",config.origin),token,batch,{},24_000);
        if (!Array.isArray(result.results) || result.results.length!==batch.length
            || result.results.some((status) => status!=="recorded")) throw new Error("db_log_receipt_invalid");
      }
    }
    await checkpoint(config.cursor,until);
    batchWindow=Math.min(window,batchWindow*2);
    for (const { token } of config.scopes) {
      await transmit(new URL("/v1/pulse",config.origin),token,{
        pending:0,lost:"0",quarantined:0,oldestSeconds:0,cursorStalled:now()-until>=180_000,
        remainingPriority:null,remainingStandard:null,
      });
    }
  };
}
