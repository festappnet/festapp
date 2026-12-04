// Spread checks across visitors waiting for the same form.
const CHECK_INTERVAL_MS = 15_000;
const CHECK_JITTER_MS = 10_000;

export function watchManualFormOpening({ read, onChanged, doc = document, win = window }) {
    let timer = null;
    let checking = false;
    let stopped = false;
    let backoff = 1;
    const canCheck = () => doc.visibilityState === 'visible' && win.navigator.onLine !== false;

    function schedule(delay = (CHECK_INTERVAL_MS + Math.random() * CHECK_JITTER_MS) * backoff) {
        if (!stopped && !checking && timer === null && canCheck()) {
            timer = win.setTimeout(check, delay);
        }
    }

    async function check() {
        timer = null;
        if (stopped || !canCheck()) return;
        checking = true;
        let model;
        try {
            model = await read();
            backoff = 1;
        } catch {
            backoff = Math.min(4, backoff * 2);
        } finally {
            checking = false;
        }
        if (stopped) return;
        if (model !== undefined && !model?.manuallyClosed && canCheck()) {
            stop();
            onChanged(model);
            return;
        }
        schedule();
    }

    function clearTimer() {
        if (timer !== null) win.clearTimeout(timer);
        timer = null;
    }

    function resume() {
        clearTimer();
        schedule(backoff === 1 ? 0 : undefined);
    }

    function stop() {
        stopped = true;
        clearTimer();
        doc.removeEventListener('visibilitychange', resume);
        win.removeEventListener('online', resume);
        win.removeEventListener('offline', resume);
    }

    doc.addEventListener('visibilitychange', resume);
    win.addEventListener('online', resume);
    win.addEventListener('offline', resume);
    schedule();
    return stop;
}
