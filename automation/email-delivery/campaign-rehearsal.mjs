import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

export function campaignSink(input) {
  const result = spawnSync('deno', ['run', '--frozen', '--lock=supabase/functions/deno.lock',
    '--allow-env', '--allow-read', 'automation/email-delivery/campaign-rehearsal-render.ts'], {
    cwd: fileURLToPath(new URL('../../', import.meta.url)),
    env: {
      PATH: process.env.PATH, HOME: process.env.HOME, DENO_DIR: process.env.DENO_DIR,
      SUPABASE_URL: 'http://127.0.0.1:1', SUPABASE_SERVICE_ROLE_KEY: 'fixture',
    },
    input: JSON.stringify(input), encoding: 'utf8',
  });
  assert.equal(result.status, 0, result.stderr);
  return JSON.parse(result.stdout.trim().split('\n').at(-1));
}
