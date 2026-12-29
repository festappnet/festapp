const live = new Set([
  'webmail_resolve_recipient', 'webmail_register_upload', 'webmail_receive',
  'webmail_reserve_classification', 'webmail_inbound_receipts', 'webmail_inbound_inventory', 'webmail_export_worker', 'webmail_purge_batch', 'webmail_purge_ack',
]);
const archive = new Set([
  'webmail_workspace_target', 'webmail_workspace_receipts', 'webmail_import_workspace',
]);

type Options = {
  token?: string;
  archiveOrganization?: number;
  invoke(name: string, args: Record<string, unknown>): Promise<unknown>;
};

function reply(data: unknown, status = 200) {
  return Response.json(data, { status, headers: { 'cache-control': 'no-store' } });
}

async function validToken(req: Request, token?: string) {
  if (!token || token.length < 32) return false;
  const value = req.headers.get('authorization')?.match(/^Bearer (\S+)$/)?.[1];
  if (!value || value.length > 256) return false;
  const encoder = new TextEncoder();
  const [expected, received] = await Promise.all([token, value].map(async (item) =>
    new Uint8Array(await crypto.subtle.digest('SHA-256', encoder.encode(item)))));
  let different = 0;
  for (let i = 0; i < expected.length; i++) different |= expected[i] ^ received[i];
  return different === 0;
}

function object(input: unknown): input is Record<string, unknown> {
  return Boolean(input && typeof input === 'object' && !Array.isArray(input));
}

export async function webmailTransport(req: Request, options: Options) {
  if (req.method !== 'POST') return reply({ error: 'method_not_allowed' }, 405);
  if (!await validToken(req, options.token)) return reply({ error: 'transport_denied' }, 401);
  const name = new URL(req.url).pathname.split('/').at(-1) ?? '';
  const isArchive = archive.has(name);
  if (!live.has(name) && !isArchive) return reply({ error: 'unsupported_operation' }, 404);
  if (Number(req.headers.get('content-length')) > 2_500_000) return reply({ error: 'message_too_large' }, 413);
  let args: unknown;
  try {
    const body = await req.text();
    if (body.length > 2_500_000) return reply({ error: 'message_too_large' }, 413);
    args = JSON.parse(body);
  } catch { return reply({ error: 'invalid_message' }, 400); }
  if (!object(args)) return reply({ error: 'invalid_message' }, 400);
  if (isArchive) {
    if (!Number.isSafeInteger(options.archiveOrganization) || !options.archiveOrganization || options.archiveOrganization <= 0) {
      return reply({ error: 'archive_disabled' }, 403);
    }
    if (name === 'webmail_import_workspace') {
      if (!object(args.p_data)) return reply({ error: 'invalid_message' }, 400);
      if (args.p_data.organization !== options.archiveOrganization) return reply({ error: 'archive_scope_mismatch' }, 403);
    } else if (args.p_organization !== options.archiveOrganization) return reply({ error: 'archive_scope_mismatch' }, 403);
  }
  try { return reply(await options.invoke(name, args)); }
  catch (error) {
    // Only explicit data-validation failures stop retries. Infrastructure,
    // permission and unclassified SQL failures must remain recoverable.
    if (name === 'webmail_receive' && error instanceof Error &&
      ['webmail_invalid_delivery', 'webmail_invalid_route'].includes(error.message)) {
      return reply({ error: 'invalid_payload' }, 422);
    }
    return reply({ error: 'transport_failed' }, 503);
  }
}
