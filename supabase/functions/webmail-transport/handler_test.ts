import { assertEquals } from 'jsr:@std/assert@1';
import { webmailTransport } from './handler.ts';

const token = 'workbench-testing-shared-credential-X1';
function request(action: string, value: unknown, authorization = token) {
  return new Request('https://example.net/functions/v1/webmail-transport/' + action, {
    method: 'POST', headers: { authorization: 'Bearer ' + authorization }, body: JSON.stringify(value),
  });
}
Deno.test('the Cloudflare integration cannot call unrelated RPCs or act without proof', async () => {
  const options = { token, invoke: () => { throw new Error('RPC must not run'); } };
  assertEquals((await webmailTransport(request('webmail_receive', {}, 'incorrect'), options)).status, 401);
  assertEquals((await webmailTransport(request('get_all_users', {}), options)).status, 404);
  assertEquals((await webmailTransport(request('webmail_workspace_target', { p_organization: 7 }), options)).status, 403);
});
Deno.test('historical import is only available to the configured Workspace organization', async () => {
  let called: unknown = null;
  const options = { token, archiveOrganization: 8, async invoke(name: string, args: object) { called = [name, args]; return { ok: true }; } };
  const bad = await webmailTransport(request('webmail_import_workspace', { p_data: { organization: 7 } }), options);
  assertEquals(bad.status, 403);
  assertEquals(called, null);
  const good = await webmailTransport(request('webmail_import_workspace', { p_data: { organization: 8 } }), options);
  assertEquals(good.status, 200);
  assertEquals(called, ['webmail_import_workspace', { p_data: { organization: 8 } }]);
});
Deno.test('only authenticated transport can reserve a classification', async () => {
  let calls = 0;
  const options = { token, async invoke() { calls++; return { allowed: true }; } };
  const action = 'webmail_reserve_classification';
  assertEquals((await webmailTransport(request(action, {}, 'incorrect'), options)).status, 401);
  assertEquals((await webmailTransport(request(action, {}), options)).status, 200);
  assertEquals(calls, 1);
});

Deno.test('the export worker endpoint accepts only the transport credential and only its worker RPC', async () => {
  const calls: unknown[] = [];
  const options = { token, async invoke(name: string, args: object) { calls.push([name, args]); return {}; } };
  const args = { p_action: 'sweep', p_data: {} };
  assertEquals((await webmailTransport(request('webmail_export_worker', args, 'incorrect'), options)).status, 401);
  assertEquals((await webmailTransport(request('webmail_export', args), options)).status, 404);
  assertEquals((await webmailTransport(request('webmail_export_worker', args), options)).status, 200);
  assertEquals(calls, [['webmail_export_worker', args]]);
});

Deno.test('inbound validation is distinguishable from backend faults without leaking exception text', async () => {
  for (const [message, status] of [['webmail_invalid_delivery', 422], ['private database detail', 503]] as const) {
    const options = { token, invoke() { throw new Error(message); } };
    const result = await webmailTransport(request('webmail_receive', {}), options);
    assertEquals(result.status, status);
    assertEquals((await result.text()).includes(message), false);
  }
});
