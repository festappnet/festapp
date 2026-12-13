import { useCallback, useLayoutEffect, useRef } from 'react';

// Periodic reads run in the foreground. A manual read supersedes any
// outstanding result, and a view change cancels all work from the old view.
export function useMailRefresh(
  scope: object | null,
  interval: number,
  read: (signal: AbortSignal, interactive: boolean) => Promise<void>,
  initial = true,
) {
  const reader = useRef(read);
  const refresh = useRef<() => Promise<void>>(async () => {});
  useLayoutEffect(() => { reader.current = read; }, [read]);

  useLayoutEffect(() => {
    if (!scope) return;
    let active = true;
    let request: { controller: AbortController; interactive: boolean } | undefined;
    let timer: ReturnType<typeof setTimeout>;
    const canRead = () => document.visibilityState === 'visible' && navigator.onLine;

    function schedule() {
      clearTimeout(timer);
      if (active && canRead()) timer = setTimeout(wake, interval);
    }

    async function run(interactive: boolean, restart = false) {
      if (!active || (!interactive && !canRead()) || (request && !restart)) return;
      clearTimeout(timer);
      request?.controller.abort();
      const controller = new AbortController();
      request = { controller, interactive };
      try {
        await reader.current(controller.signal, interactive);
      } finally {
        if (request?.controller === controller) {
          request = undefined;
          schedule();
        }
      }
    }

    function wake() { void run(false); }

    function reconnect() { if (canRead()) void run(request?.interactive ?? false, true); }

    function visibilityChanged() {
      if (document.visibilityState === 'visible') reconnect();
      else clearTimeout(timer);
    }

    refresh.current = () => run(true, true);
    document.addEventListener('visibilitychange', visibilityChanged);
    window.addEventListener('focus', wake);
    window.addEventListener('online', reconnect);
    if (initial) void run(true);
    else schedule();

    return () => {
      active = false;
      request?.controller.abort();
      clearTimeout(timer);
      refresh.current = async () => {};
      document.removeEventListener('visibilitychange', visibilityChanged);
      window.removeEventListener('focus', wake);
      window.removeEventListener('online', reconnect);
    };
  }, [scope, interval, initial]);

  return useCallback(() => refresh.current(), []);
}
