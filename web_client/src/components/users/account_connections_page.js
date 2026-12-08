import { MCP_PERMISSIONS } from '../../../../packages/festapp_contracts/mcp-permissions.mjs';
import { SupabaseService } from '../../services/supabase_service.js';
import { GoogleAuthService } from '../../services/google_auth_service.js';
import { LocalizationService } from '../../services/localization_service.js';
import { CommonStrings } from '../shared/common_strings.js';
import { AppConfig } from '../../app_config.js';
import { displayAuthEmail } from '../../logic/email_address.js';
import { AccountSecurityPanel } from './account_security_panel.js';
import { connectionPageStyles } from './connection_page_styles.js';



/** One account surface, with independent identity and delegation owners. */
export class AccountConnectionsPage {
    constructor(container, { client = SupabaseService.getClient(), google = GoogleAuthService,
        browser = globalThis.window, login = async () => { const { LoginModal } = await import('./login_modal.js'); document.body.appendChild(new LoginModal()); } } = {}) {
        this.browser = browser; this.container = container; this.client = client; this.google = google; this.login = login;
        this.generation = 0; this.state = 'loading'; this.appsState = 'loading'; this.googleState = 'loading';
    }
    text(key, args = {}) { return LocalizationService.tr(`AccountConnections.${key}`, args); }
    dispose() { this.generation++; this.security?.dispose(); this.subscription?.unsubscribe(); this.subscription = null; }
    async init() {
        const generation = ++this.generation;
        this.security?.dispose(); this.security = null;
        this.state = 'loading'; this.appsState = 'loading'; this.googleState = 'loading';
        this.connections = []; this.occasionTitles = new Map(); this.googleStatus = null; this.pendingRevoke = null;
        this.revoking = false; this.googleBusy = false; this.actionError = null; this.notice = null; this.googleActionFailed = false; this.render();
        if (!this.subscription) this.subscription = this.client.auth.onAuthStateChange?.((event, session) => {
            if (event === 'SIGNED_OUT') {
                this.security?.dispose(); this.security = null;
                this.generation++; this.user = null; this.connections = []; this.occasionTitles.clear(); this.state = 'login'; this.render();
            } else if (event === 'SIGNED_IN' && this.user?.id !== session?.user?.id) {
                queueMicrotask(() => { if (this.subscription) void this.init(); });
            }
        })?.data?.subscription;
        try {
            const { data, error } = await this.client.auth.getSession();
            if (generation !== this.generation) return;
            if (error) throw error;
            this.user = data.session?.user;
            this.state = this.user ? 'ready' : 'login';
        } catch { if (generation !== this.generation) return; this.state = 'error'; }
        this.render();
        if (this.state === 'ready') {
            if (this.client.auth.getUser) {
                this.security = new AccountSecurityPanel(this.client, this.user.id);
                void this.security.load().catch(() => {});
            }
            await Promise.all([this.loadApps(generation), this.loadGoogle(generation)]);
        }
    }
    async call(operation, connectionId) {
        const { data, error } = await this.client.functions.invoke('mcp-session-exchange', {
            headers: this.browser?.location?.href && new URL(this.browser.location.href).searchParams.has('issuer')
                ? { 'X-Festapp-Mcp-Issuer': new URL(this.browser.location.href).searchParams.get('issuer') } : {},
            body: { operation, ...(connectionId ? { connectionId } : {}) },
        });
        if (error || data?.error || !data) {
            let code = data?.error;
            if (!code && error?.context?.json) {
                try { code = (await error.context.json()).error; } catch { /* Not a public broker response. */ }
            }
            throw new Error(error?.context?.status === 403 && code === 'forbidden'
                ? 'connections_unavailable' : 'Connection management failed');
        }
        return data;
    }
    async loadApps(generation = this.generation) {
        this.appsState = 'loading'; this.actionError = null; this.render();
        try {
            const data = await this.call('connections.list');
            if (generation !== this.generation) return;
            if (!Array.isArray(data.connections) || data.connections.some(c =>
                typeof c.id !== 'string' || !/^[A-Za-z0-9_-]{1,200}$/.test(c.id) || typeof c.client !== 'string' || (c.name != null && (typeof c.name !== 'string' || c.name.length > 80)) ||
                !Number.isFinite(Date.parse(c.expiresAt)) || !Array.isArray(c.access?.units) || !Array.isArray(c.access?.occasionIds) ||
                c.access.units.some(u => !u || !Number.isSafeInteger(u.unitId) || u.unitId <= 0 || typeof u.canCreateOccasions !== 'boolean') ||
                c.access.occasionIds.some(id => !Number.isSafeInteger(id) || id <= 0) ||
                !Array.isArray(c.permissions) || c.permissions.some(p => !Object.hasOwn(MCP_PERMISSIONS, p)))) throw new Error();
            const occasionTitles = await this.loadOccasionTitles(data.connections);
            if (generation !== this.generation) return;
            this.connections = data.connections; this.occasionTitles = occasionTitles; this.appsState = 'ready';
        } catch (error) {
            if (generation !== this.generation) return;
            this.connections = [];
            this.occasionTitles.clear();
            this.appsState = error.message === 'connections_unavailable' ? 'unavailable' : 'error';
        }
        this.render();
    }
    async loadOccasionTitles(connections) {
        const ids = new Set(connections.flatMap(connection => connection.access.occasionIds));
        const titles = new Map();
        if (!ids.size) return titles;
        try {
            const { data, error } = await this.client.rpc('get_operator_access_v1', {
                p_organization: AppConfig.organization,
            }).abortSignal(AbortSignal.timeout(5000));
            if (!error && Array.isArray(data?.occasions)) {
                for (const occasion of data.occasions) {
                    if (ids.has(occasion?.id) && typeof occasion.title === 'string' && occasion.title.trim()) {
                        titles.set(occasion.id, occasion.title.trim());
                    }
                }
            }
        } catch { /* The connection can still be revoked while event titles are unavailable. */ }
        return titles;
    }
    async loadGoogle(generation = this.generation) {
        this.googleState = 'loading'; this.render();
        try {
            const status = await this.google.identityStatus();
            if (generation !== this.generation) return;
            if (typeof status.enabled !== 'boolean' || (status.enabled && typeof status.linked !== 'boolean')) throw new Error();
            this.googleStatus = status; this.googleState = 'ready';
        } catch { if (generation !== this.generation) return; this.googleState = 'error'; }
        this.render();
    }
    async startGoogle() {
        if (this.googleBusy || this.googleState !== 'ready' || !this.googleStatus?.enabled) return;
        const generation = this.generation; this.googleBusy = true; this.googleActionFailed = false; this.render();
        try { await this.google.start(this.googleStatus.linked ? 'unlink' : 'login'); }
        catch { if (generation === this.generation) this.googleActionFailed = true; }
        if (generation === this.generation) { this.googleBusy = false; this.render(); }
    }
    async revoke(id) {
        if (this.revoking || this.pendingRevoke !== id || !this.connections.some(c => c.id === id)) return;
        const generation = this.generation; this.revoking = true; this.actionError = null; this.render();
        try {
            const result = await this.call('connections.revoke', id);
            if (generation !== this.generation) return;
            if (result.connectionId !== id || result.revoked !== true) throw new Error();
            this.connections = this.connections.filter(c => c.id !== id); this.pendingRevoke = null;
            this.notice = this.text('revoked');
        } catch { if (generation !== this.generation) return; this.actionError = this.text('error'); }
        this.revoking = false; this.render();
        this.container.querySelector('[data-apps-heading]')?.focus();
    }
    render() {
        const root = document.createElement('main'); root.className = 'account-connections connection-page';
        root.setAttribute('aria-busy', String(this.state === 'loading'));
        const add = (tag, text = '', parent = root) => { const el = document.createElement(tag); el.textContent = text; parent.append(el); return el; };
        const button = (label, action, parent, disabled = false) => { const el = add('button', label, parent); el.type = 'button'; el.disabled = disabled; el.onclick = action; return el; };
        const back = add('a', CommonStrings.back); back.href = '/'; back.className = 'connection-back';
        add('h1', CommonStrings.accountConnections);
        if (this.state === 'loading') add('p', CommonStrings.loading).setAttribute('role', 'status');
        else if (this.state === 'login') {
            add('p', this.text('loginHint'));
            button(CommonStrings.signIn, () => this.login());
        } else if (this.state === 'error') {
            add('p', this.text('error')).setAttribute('role', 'alert');
            button(CommonStrings.retry, () => this.init());
        } else {
            add('p', displayAuthEmail(this.user.email ?? '', AppConfig.organization)).className = 'connection-identity';
            add('p', this.text('intro'));
            const methods = add('section'); methods.setAttribute('aria-labelledby', 'account-signin-heading');
            add('h2', this.text('signInMethods'), methods).id = 'account-signin-heading';
            if (this.googleState === 'loading') add('p', CommonStrings.loading, methods).setAttribute('role', 'status');
            else if (this.googleState === 'error') {
                add('p', this.text('error'), methods).setAttribute('role', 'alert');
                button(CommonStrings.retry, () => this.loadGoogle(), methods);
            } else if (!this.googleStatus?.enabled) add('p', this.text('googleUnavailable'), methods);
            else {
                add('p', this.text('googleHint', { appName: AppConfig.appName }), methods);
                add('h3', 'Google', methods);
                add('p', this.text(this.googleStatus.linked ? 'googleLinked' : 'googleUnlinked'), methods);
                if (this.googleActionFailed) add('p', this.text('error'), methods).setAttribute('role', 'alert');
                const action = button(this.text(this.googleStatus.linked ? 'unlinkGoogle' : 'linkGoogle'), () => this.startGoogle(), methods, this.googleBusy);
                action.dataset.googleAction = '';
                if (!this.googleStatus.linked) action.dataset.primary = '';
            }
            if (this.security) root.append(this.security.root);
            const apps = add('section'); apps.id = 'apps'; apps.setAttribute('aria-labelledby', 'account-apps-heading');
            const heading = add('h2', this.text('apps'), apps); heading.id = 'account-apps-heading'; heading.tabIndex = -1; heading.dataset.appsHeading = '';
            if (this.appsState !== 'unavailable') {
                add('p', this.text('appsHint'), apps);
                button(this.text('refresh'), () => this.loadApps(), apps, this.appsState === 'loading' || this.revoking).dataset.refreshConnections = '';
            }
            if (this.notice) add('p', this.notice, apps).setAttribute('role', 'status');
            if (this.actionError) add('p', this.actionError, apps).setAttribute('role', 'alert');
            if (this.appsState === 'loading') add('p', CommonStrings.loading, apps).setAttribute('role', 'status');
            else if (this.appsState === 'unavailable') add('p', this.text('appsUnavailable'), apps).setAttribute('role', 'status');
            else if (this.appsState === 'error') {
                add('p', this.text('error'), apps).setAttribute('role', 'alert');
                button(CommonStrings.retry, () => this.loadApps(), apps);
            } else if (!this.connections.length) add('p', this.text('empty'), apps);
            else for (const c of this.connections) {
                const item = add('article', '', apps); item.className = 'account-connection';
                add('h3', c.name ? `${c.client} · ${c.name}` : c.client, item);
                add('p', this.text('active'), item).className = 'connection-status';
                if (!c.access.units.some(u => u.canCreateOccasions) && c.permissions.every(p => p.endsWith(':read')))
                    add('p', this.text('readOnly'), item).className = 'connection-status';
                add('p', this.text('expires', { date: new Intl.DateTimeFormat(LocalizationService.currentLocale, { dateStyle: 'medium', timeStyle: 'short' }).format(new Date(c.expiresAt)) }), item);
                const scope = add('ul', '', item);
                for (const unit of c.access.units) add('li', this.text(unit.canCreateOccasions ? 'organizerCreate' : 'organizer', { id: unit.unitId }), scope);
                for (const id of c.access.occasionIds) add('li', this.occasionTitles.get(id) ?? this.text('occasionUnavailable'), scope);
                if (c.permissions.length) {
                    const permissions = add('ul', '', item);
                    for (const p of c.permissions) add('li', LocalizationService.tr(`McpConnection.${MCP_PERMISSIONS[p].label}`), permissions);
                }
                if (this.pendingRevoke === c.id) {
                    add('p', this.text('revokeConfirm', { client: c.name ? `${c.client} · ${c.name}` : c.client }), item);
                    const confirm = button(this.text('revoke'), () => this.revoke(c.id), item, this.revoking); confirm.dataset.confirmRevoke = '';
                    button(this.text('cancel'), () => { this.pendingRevoke = null; this.render(); this.container.querySelector(`[data-revoke="${c.id}"]`)?.focus(); }, item, this.revoking);
                } else {
                    const action = button(this.text('revoke'), () => { this.pendingRevoke = c.id; this.render(); this.container.querySelector('[data-confirm-revoke]')?.focus(); }, item, this.revoking);
                    action.dataset.revoke = c.id;
                }
            }
        }
        const style = document.createElement('style');
        style.textContent = connectionPageStyles + `
.account-connections section{margin-block:32px;padding-block-start:28px;border-block-start:1px solid var(--connection-line)}
.account-security img{display:block;max-inline-size:100%;block-size:auto}
.account-security label{display:block}
.account-security input{display:block;max-inline-size:100%;min-block-size:44px;margin-block:6px;padding:6px 10px;font:inherit;color:inherit;background:transparent;border:1px solid var(--connection-control-line);border-radius:6px}
.account-security .password-input{position:relative;display:inline-grid;max-inline-size:100%;align-items:center}
.account-security .password-input input{padding-inline-end:48px}
.account-security .password-input .toggle-password{position:absolute;inset-inline-end:0;display:grid;place-items:center;inline-size:44px;padding:0;margin:0;border:0}
.account-connections ul{padding-inline-start:22px;line-height:1.6}
.account-connection{margin-block:20px;padding:20px 0;border-block-start:1px solid var(--connection-line)}
.account-connection h3{margin:0 0 8px}
.account-connection [data-confirm-revoke]{border-width:2px}
`;
        this.container.hidden = false; this.container.style.display = 'block'; this.container.replaceChildren(style, root);
    }
}
