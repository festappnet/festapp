type MobilePlatform = 'ios' | 'android';

export const mobileMailResumed = 'festapp-mail:mobile-resume';

export function mobileFestapp(): MobilePlatform | undefined {
  const platform = new URLSearchParams(location.search).get('mobile');
  return platform === 'ios' || platform === 'android' ? platform : undefined;
}

export function postToMobile(message: object): boolean {
  const host = (window as Window & { FestappMobileMail?: { postMessage(message: string): void } }).FestappMobileMail;
  if (!host || window !== window.top || !mobileFestapp()) return false;
  host.postMessage(JSON.stringify(message));
  return true;
}

// Keep unconfirmed drafts and mailbox position in the embedded document's
// memory. Confirmed drafts remain available on the server after closing Mail.
const mobileValues = new Map<string, string>();

export function mailStorage() {
  if (typeof location === 'undefined' || !mobileFestapp()) {
    return {
      getItem: (key: string) => localStorage.getItem(key),
      setItem: (key: string, value: string) => localStorage.setItem(key, value),
      removeItem: (key: string) => localStorage.removeItem(key),
      keys: () => Object.keys(localStorage),
    };
  }
  return {
    getItem: (key: string) => mobileValues.get(key) ?? null,
    setItem: (key: string, value: string) => { mobileValues.set(key, value); },
    removeItem: (key: string) => { mobileValues.delete(key); },
    keys: () => [...mobileValues.keys()],
  };
}

export function clearMobileMailStorage() {
  mobileValues.clear();
}
