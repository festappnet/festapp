import { homedir } from 'node:os';
import path from 'node:path';

export function backendAdminExecutable() {
  const executable = process.env.FESTAPP_ADMIN_SSH ?? path.join(homedir(), '.config', 'festapp', 'bin', 'named-admin-ssh');
  if (!path.isAbsolute(executable)) throw new Error('FESTAPP_ADMIN_SSH must be an absolute executable path');
  return executable;
}
