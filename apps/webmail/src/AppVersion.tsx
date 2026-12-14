import { useEffect, useState } from 'react';
import { m } from './paraglide/messages.js';

export function AppVersion({ organization }: { organization: number }) {
  const [result, setResult] = useState<{ organization: number; version: string | null }>();
  useEffect(() => {
    const request = new AbortController();
    fetch(`/mail-api/app-version?organization=${organization}`, {
      signal: request.signal, cache: 'no-store',
    }).then(async (response) => {
      if (!response.ok) throw new Error('version_unavailable');
      const { version } = await response.json() as { version: string };
      if (!request.signal.aborted) setResult({ organization, version });
    }).catch(() => {
      if (!request.signal.aborted) setResult({ organization, version: null });
    });
    return () => request.abort();
  }, [organization]);

  if (result?.organization !== organization) return null;
  return <p className="settings-app-version">{m.appVersion()} <span>{result.version ?? m.appVersionUnavailable()}</span></p>;
}
