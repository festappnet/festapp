import type { Connection, MailApi, Mailbox } from './api';
import { MailError } from './notice';
import { m } from './paraglide/messages.js';
import { requestPasskeySession, revokePasskeySession } from './passkey';

export type ExportScope = { folders: string[]; from: string | null; to: string | null };
export type ExportCounts = { original: number; reconstructed: number; skipped: number; missingAttachments: number };
export type ExportJob = {
  id: string;
  scope: ExportScope;
  state: 'queued' | 'running' | 'ready' | 'partial' | 'failed' | 'expired';
  total: number;
  createdAt: string;
  expiresAt: string;
  counts?: ExportCounts;
  failure?: string;
};
export type ExportChallenge = {
  challenge: string;
  scope: ExportScope;
  total: number;
  expiresAt: string;
  accountOrganization: number;
  accountId: string;
};

function report(error: { message?: string; code?: string }) {
  if (error.message === 'webmail_export_too_large') return new MailError(m.mailExportTooLarge);
  if (error.message === 'webmail_export_active') return new MailError(m.mailExportActive);
  if (error.message === 'webmail_export_proof_required') return new MailError(m.mailExportFreshProof);
  if (error.code === '42501') return new MailError(m.permissionDenied);
  if (error.code === '22023' || error.code === '22008' || error.code === '22007') return new MailError(m.invalidInput);
  return new MailError(m.operationFailed);
}

export async function exportRpc<T>(api: MailApi, action: string, data: object, signal?: AbortSignal): Promise<T> {
  const request = api.client.rpc('webmail_export', { p_action: action, p_data: data });
  const result = await (signal ? request.abortSignal(signal) : request);
  if (result.error) throw report(result.error);
  return result.data as T;
}

export async function confirmExportPasskey(api: MailApi, connection: Connection, challenge: ExportChallenge, signal: AbortSignal) {
  const { session } = await requestPasskeySession(connection, challenge.accountOrganization, challenge.accountId, signal,
    codeChallenge => exportRpc(api, 'bind_passkey', { challenge: challenge.challenge, codeChallenge }, signal));
  const headers = { apikey: connection.publicKey, authorization: `Bearer ${session.access_token}`, 'content-type': 'application/json' };
  try {
    const response = await fetch(new URL('/rest/v1/rpc/webmail_export', connection.origin), {
      method: 'POST', headers, cache: 'no-store', credentials: 'omit', redirect: 'error', signal,
      body: JSON.stringify({ p_action: 'verify', p_data: { challenge: challenge.challenge } }),
    });
    if (!response.ok) throw report(await response.json().catch(() => ({})));
  } finally {
    // The broker session carries only the new proof. Mail keeps its original
    // session, and this temporary session is revoked through canonical Auth.
    await revokePasskeySession(connection, session.access_token);
  }
}

export async function confirmExportTotp(api: MailApi, challenge: ExportChallenge, code: string, signal: AbortSignal) {
  const factors = await api.client.auth.mfa.listFactors();
  const factor = factors.data?.totp.find(item => item.status === 'verified');
  if (!factor) throw new MailError(m.factorUnavailable);
  const pending = await api.client.auth.mfa.challenge({ factorId: factor.id });
  if (pending.error) throw new MailError(m.factorUnavailable);
  await exportRpc(api, 'bind_totp', { challenge: challenge.challenge, factorChallenge: pending.data.id }, signal);
  const verified = await api.client.auth.mfa.verify({ factorId: factor.id, challengeId: pending.data.id, code });
  if (verified.error) throw new MailError(m.invalidCode);
  await exportRpc(api, 'verify', { challenge: challenge.challenge }, signal);
}

type SaveArchive = { createWritable(): Promise<WritableStream<Uint8Array>> };
type Picker = (options: { suggestedName: string }) => Promise<SaveArchive>;

export async function downloadMailExport(api: MailApi, mailbox: Mailbox, id: string, signal: AbortSignal) {
  const name = 'festapp-mail.zip';
  const picker = (window as Window & { showSaveFilePicker?: Picker }).showSaveFilePicker;
  const destination = picker ? await picker.call(window, { suggestedName: name }) : undefined;
  const query = new URLSearchParams({ organization: String(mailbox.organization), mailbox: mailbox.id });
  const result = await fetch(`/mail-api/exports/${id}?${query}`, {
    headers: { authorization: `Bearer ${await api.accessToken()}` }, cache: 'no-store', signal,
  });
  if (result.status === 401 || result.status === 403) throw new MailError(m.mailExportFreshProof);
  if (!result.ok || !result.body) throw new MailError(m.downloadFailed);
  if (destination) {
    await result.body.pipeTo(await destination.createWritable(), { signal });
    return;
  }
  const link = document.createElement('a');
  const url = URL.createObjectURL(await result.blob());
  link.href = url;
  link.download = name;
  link.click();
  setTimeout(() => URL.revokeObjectURL(url), 30_000);
}
