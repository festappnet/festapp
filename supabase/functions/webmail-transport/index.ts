import { supabaseAdmin } from '../_shared/supabaseUtil.ts';
import { webmailTransport } from './handler.ts';

Deno.serve((request) => webmailTransport(request, {
  token: Deno.env.get('WEBMAIL_TRANSPORT_TOKEN'),
  archiveOrganization: Number(Deno.env.get('WEBMAIL_WORKSPACE_ORGANIZATION')),
  async invoke(name, args) {
    const { data, error } = await supabaseAdmin.rpc(name, args).abortSignal(AbortSignal.timeout(15_000));
    if (error) throw new Error('webmail_database_unavailable');
    return data;
  },
}));
