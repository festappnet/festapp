import { AppConfig } from '../../app_config.js';
import { SupabaseService } from '../../services/supabase_service.js';

const requestNonce = /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;

// Only compare the identity of the installed session. The server verifies the
// JWT, account assurance and current mailbox grants on each webmail operation.
function sessionIdentity(session, userId) {
    if (!session?.access_token || session.user?.id !== userId) return null;
    try {
        const encoded = session.access_token.split('.')[1].replaceAll('-', '+').replaceAll('_', '/');
        const claims = JSON.parse(atob(encoded));
        return claims.sub === userId && typeof claims.session_id === 'string' ? claims.session_id : null;
    } catch { return null; }
}

export async function webmailLauncher(userId, organization, { allowAdministration = false } = {}) {
    if (!AppConfig.webmailEnabled || !SupabaseService.isCanonicalBackend || !userId) return null;
    const origin = AppConfig.webmailOrigin;
    const client = SupabaseService.getClient();
    const current = () => AppConfig.webmailEnabled && origin === AppConfig.webmailOrigin && organization === AppConfig.organization &&
        SupabaseService.isCanonicalBackend && SupabaseService.getClient() === client;
    const { data: initial, error: authError } = await client.auth.getSession();
    const sessionId = sessionIdentity(initial?.session, userId);
    if (authError || !sessionId) return null;
    const { data, error } = await client.rpc('webmail', { p_action: 'context' });
    const settings = data?.organizations?.find(row => row.id === organization && row.enabled === true);
    if (error || !current() || !settings) return null;
    const hasMailbox = data.mailboxes?.some(box => box.organization === organization);
    const admin = !hasMailbox && allowAdministration && settings.admin === true;
    if (!hasMailbox && !admin) return null;

    const confirmed = await client.auth.getSession();
    if (confirmed.error || sessionIdentity(confirmed.data?.session, userId) !== sessionId) return null;

    return () => {
        if (!current()) return;
        // The popup must be created synchronously inside the user's click.
        const url = new URL('/', origin);
        url.searchParams.set('festapp', '1');
        url.searchParams.set('organization', String(organization));
        if (admin) url.searchParams.set('view', 'admin');
        const popup = window.open(url.href, '_blank');
        if (!popup) return;
        let stopped = false;
        const matches = session => !stopped && current() && sessionIdentity(session, userId) === sessionId;
        function stop() {
            if (stopped) return;
            stopped = true;
            window.removeEventListener('message', receive);
            window.clearInterval(timer);
            subscription.unsubscribe();
        }
        async function receive(event) {
            if (stopped || event.origin !== origin || event.source !== popup ||
                event.data?.type !== 'festapp-mail:token-request') return;
            const nonce = event.data.nonce;
            if (typeof nonce !== 'string' || !requestNonce.test(nonce)) return;
            const response = { type: 'festapp-mail:token', nonce };
            try {
                // Supabase's session store owns automatic refresh and rotation.
                const { data, error } = await client.auth.getSession();
                if (!error && matches(data?.session) && data.session.expires_at * 1000 > Date.now() + 10_000) {
                    response.accessToken = data.session.access_token;
                }
            } catch { /* Fail closed without exposing any credentials. */ }
            if (popup.closed) return stop();
            popup.postMessage(response, origin);
            if (!response.accessToken) stop();
        }
        const timer = window.setInterval(() => { if (popup.closed || !current()) stop(); }, 5000);
        window.addEventListener('message', receive);
        const { data: { subscription } } = client.auth.onAuthStateChange((event, session) => {
            if (event === 'SIGNED_OUT' || !matches(session)) queueMicrotask(stop);
        });
    };
}
