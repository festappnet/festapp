import { useCallback, useEffect, useMemo, useState } from 'react';

export type RemoteImagePreference = 'ask' | 'always' | 'never';
export type MailImageSettings = {
  preference: RemoteImagePreference;
  change: (preference: RemoteImagePreference) => void;
};

function readPreference(key: string): RemoteImagePreference {
  try {
    const value = localStorage.getItem(key);
    if (value === 'always' || value === 'never') return value;
  } catch { /* Continue with the private default if browser storage is unavailable. */ }
  return 'ask';
}

// Desk is keyed by the authenticated user. A decision to load remote content
// must not carry over to another account using the same browser.
export function useMailImagePreferences(userId: string): MailImageSettings {
  const key = `festapp-webmail-remote-images:${userId}`;
  const [preference, setPreference] = useState(() => readPreference(key));
  const change = useCallback((next: RemoteImagePreference) => {
    try { localStorage.setItem(key, next); }
    catch { /* Still apply the choice in this tab. */ }
    setPreference(next);
  }, [key]);

  useEffect(() => {
    function update(event: StorageEvent) {
      if (event.key === key || event.key === null) setPreference(readPreference(key));
    }
    window.addEventListener('storage', update);
    return () => window.removeEventListener('storage', update);
  }, [key]);

  return useMemo(() => ({ preference, change }), [preference, change]);
}
