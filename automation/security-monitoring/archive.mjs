import { spawn } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdtemp,readFile,rm,stat } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";

const digest = (value) => createHash("sha256").update(value).digest("hex");
const isDigest = (value) => typeof value==="string" && /^[0-9a-f]{64}$/.test(value);
const maximumArchive = 256_000;

function command(file,args,input) {
  return new Promise((resolve,reject) => {
    const child = spawn(file,args,{
      stdio:["pipe","pipe","ignore"],signal:AbortSignal.timeout(6000),
    });
    let bytes = 0;
    const output = [];
    child.stdout.on("data",(chunk) => {
      bytes+=chunk.length;
      if (bytes>maximumArchive) child.kill();
      else output.push(chunk);
    });
    child.stdin.on("error",() => {});
    child.on("error",() => reject(new Error("archive_tool_unavailable")));
    child.on("close",(status) => {
      if (status===0 && bytes<=maximumArchive) resolve(Buffer.concat(output));
      else reject(new Error("archive_operation_failed"));
    });
    child.stdin.end(input);
  });
}

function canonical(value) {
  if (Array.isArray(value)) return value.map(canonical);
  if (value!==null && typeof value==="object") {
    return Object.fromEntries(Object.keys(value).sort().map((key) => [key,canonical(value[key])]));
  }
  return value;
}

export async function createArchive({ remote,configFile,recipient }, { run=command } = {}) {
  if (!/^[a-zA-Z0-9_-]+:[a-z0-9-]+\/security-audit\/v1$/.test(remote)
      || !/^age1[a-z0-9]{58,100}$/.test(recipient) || typeof configFile!=="string" || !configFile.startsWith("/")) {
    throw new Error("invalid_archive_configuration");
  }
  const metadata = await stat(configFile);
  if (!metadata.isFile() || (metadata.mode&0o077)!==0) throw new Error("insecure_archive_configuration");
  const rclone = (verb,...args) => run("rclone",["--config",configFile,verb,...args,
    "--retries","1","--low-level-retries","1"]);
  async function verifiedObject(destination,bodyDigest) {
    const head = JSON.parse((await rclone("lsjson",destination,"--stat","--metadata")).toString());
    const cipherDigest = head?.Metadata?.["audit-cipher-sha256"];
    if (head?.Metadata?.["audit-body-sha256"]!==bodyDigest || !isDigest(cipherDigest)
        || !Number.isInteger(head.Size) || head.Size<=0 || head.Size>maximumArchive) {
      throw new Error("archive_identity_mismatch");
    }
    const remoteBytes = await rclone("cat",destination);
    if (remoteBytes.length!==head.Size || digest(remoteBytes)!==cipherDigest) {
      throw new Error("archive_readback_mismatch");
    }
  }
  return async (batch) => {
    const body = JSON.stringify(canonical({ version:1,...batch }));
    const bodyDigest = digest(body);
    const destination = `${remote}/${batch.environment}/${bodyDigest.slice(0,2)}/${bodyDigest}.json.age`;
    const staging = await mkdtemp(join(tmpdir(),"festapp-security-archive-"));
    try {
      const file = join(staging,"receipt.age");
      await run("age",["--recipient",recipient,"--output",file],body);
      const localCipher = await readFile(file);
      if (!localCipher.length || localCipher.length>maximumArchive) throw new Error("archive_size_invalid");
      try {
        await rclone("copyto",file,destination,"--immutable","--metadata",
          "--metadata-set",`audit-body-sha256=${bodyDigest}`,
          "--metadata-set",`audit-cipher-sha256=${digest(localCipher)}`);
      } catch {
        // A replay can hit an already-locked object with different randomized
        // ciphertext. Accept it only after checking both stored digests.
      }
      await verifiedObject(destination,bodyDigest);
    } finally { await rm(staging,{ recursive:true,force:true }); }
  };
}
