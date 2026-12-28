import { publicFormAttributionSearch } from '../utils/public_form_location.js';
import { ACCOUNT_CONNECTIONS_PATH } from '../components/users/account_connections_links.js';
import { isEmbed } from './embed_context.js';
import { formLinkFromPath, replaceResolvedPublicLink } from './public_link.js';
import { resolveScannerRoute } from './scanner_routes.js';
import { scannerInputHistoryState } from '../components/scan/scanner_navigation.js';
import { AppConfig } from '../app_config.js';
import { WEBMAIL_SIGN_IN_PATH } from './webmail_sign_in_path.js';
import { prepareFlutterRuntime } from './flutter_runtime_handoff.js';
import { unsupportedOccasionAppRedirect } from './public_occasion_routes.js';


export class RouterService {

    static FORM_PATH_PREFIX = '/form/';

    static hasPersonalOrderLink() {
        return window.location.pathname === '/order';
    }

    static getFormLink(path) { return formLinkFromPath(path); }

    static canonicalizePublicLink(kind, requested, canonical) {
        replaceResolvedPublicLink(kind, requested, canonical);
        RouterService._lastPath = window.location.pathname;
    }

    static openExternalUrl(url, { inCurrentWindow = false } = {}) {
        if (inCurrentWindow) {
            window.location.href = url;
            return;
        }
        window.open(url, '_blank', 'noopener,noreferrer');
    }

    static async navigateToOccasionApp(link) {
        if (!AppConfig.isAppSupported) {
            RouterService.openExternalUrl('/', { inCurrentWindow: true });
            return;
        }
        await RouterService.navigateToFlutterRoute(
            RouterService.getOccasionAppPath(link),
        );
    }

    static getOccasionAppPath(link) {
        if (!AppConfig.isAppSupported) return '/';
        const cleanLink = link.split('?')[0].replace(/^\/+|\/+$/g, '');
        return `/${cleanLink}/event`;
    }

    static isPublicOccasionProgramPath(path) {
        return /^\/[^/]+\/event(?:\/.*)?$/.test(path);
    }

    static async navigateToForm(link) {
        const cleanLink = link.split('?')[0];
        const path = `${RouterService.FORM_PATH_PREFIX}${cleanLink}${isEmbed() ? window.location.search + window.location.hash : ''}`;
        RouterService._lastPath = `${RouterService.FORM_PATH_PREFIX}${cleanLink}`;
        RouterService.pushState(path);
        await RouterService.mountForm(cleanLink);
    }

    static preloadForm() { return import('../components/forms/form_page.js'); }

    static async mountForm(link) {
        const { FormPage } = await RouterService.preloadForm();
        RouterService._formPage?.clear();
        RouterService._formPage = new FormPage('form-page-container');
        await RouterService._formPage.init(link, { onBack: RouterService.goBackProgrammatically });
    }

    static getLoginUrl() {
        return '/login';
    }

    static getAdminUrl(unitId = null) {
        const normalizedUnitId = Number(unitId);
        if (Number.isInteger(normalizedUnitId) && normalizedUnitId > 0) {
            return `/unit/${normalizedUnitId}/edit`;
        }
        return '/login';
    }

    static async navigateToAdmin(unitId = null) {
        const url = RouterService.getAdminUrl(unitId);
        await RouterService.navigateToFlutterRoute(url);
    }

    static async navigateToHandover() {
        const url = RouterService.getHandoverUrl();
        await RouterService.navigateToFlutterRoute(url);
    }

    static async navigateToFlutterRoute(url) {
        if (isEmbed()) return;
        if (!AppConfig.isAppSupported) {
            const target = new URL(url, window.location.origin);
            const redirect = target.origin === window.location.origin
                ? unsupportedOccasionAppRedirect(target.pathname) : null;
            if (redirect === '/') {
                RouterService.openExternalUrl(redirect, { inCurrentWindow: true });
                return;
            }
            if (redirect) url = redirect;
        }
        await prepareFlutterRuntime();
        RouterService.openExternalUrl(url, { inCurrentWindow: true });
    }

    static getHandoverUrl() {
        let baseUrl = AppConfig.flutterAppUrl || '';
        if (baseUrl.endsWith('/')) {
            baseUrl = baseUrl.slice(0, -1);
        }
        return `${baseUrl}/transfer`;
    }

    // History Management
    static pushState(path) {
        RouterService.disposeMcpPage();
        RouterService.disposeWalletPage();
        window.history.pushState({}, '', path);
    }

    static pushOverlayState(hash) {
        // Personal capabilities must survive reload while an overlay is open.
        // Keep only the overlay name in state, never copy capability data.
        if (RouterService.hasPersonalOrderLink()) {
            window.history.pushState({ overlay: hash }, '', window.location.href);
        } else {
            window.history.pushState({}, '', `${window.location.pathname}${window.location.search}#${hash}`);
        }
    }

    static goBackProgrammatically() {
        window.history.back();
    }

    static flutterRoutes = [
        '/team-invitation',
        '/forgot-password',
        '/forgotPassword',
        '/signup',
        '/settings',
        '/install',
        '/unit',
        '/admin',
        // '/form', // Handled by Web Client
        '/transfer'
    ];

    // Initial Load Check
    static async handleInitialLoad() {
        RouterService.disposeMcpPage();
        RouterService.disposeWalletPage();
        RouterService._disposeWebmailEntry?.();
        RouterService._disposeWebmailEntry = null;
        RouterService._disposeVolunteerSignup?.();
        RouterService._disposeVolunteerSignup = null;
        const signup = /^\/shifts\/([a-z0-9][a-z0-9_-]*)\/?$/i.exec(window.location.pathname);
        if (signup && !isEmbed()) {
            const { mountVolunteerSignup } = await import('../components/volunteers/volunteer_signup_page.js');
            document.getElementById('app')?.style.setProperty('display', 'none');
            RouterService._disposeVolunteerSignup = await mountVolunteerSignup(
                document.getElementById('form-page-container'), signup[1]);
            RouterService._lastPath = window.location.pathname;
            return true;
        }

        if (window.location.pathname === '/wallet') {
            const {TicketWalletPage} = await import('../components/ticket_wallet_page.js');
            const {SupabaseService} = await import('./supabase_service.js');
            await SupabaseService.initialize();
            document.getElementById('app')?.style.setProperty('display','none');
            RouterService._walletPage = new TicketWalletPage(document.getElementById('form-page-container'), {
                locale: document.documentElement.lang,
                walletEndpoint: SupabaseService.endpoint + '/functions/v1/ticket-wallet',
                invoke: async (body,{signal}) => {
                    const {data,error} = await SupabaseService.getClient().functions.invoke('ticket-wallet',{body,signal});
                    if(error) {
                        try {return await error.context.json();} catch {throw new Error('wallet_retry');}
                    }
                    return data;
                },
            });
            await RouterService._walletPage.init();
            return true;
        }
        const mcpGeneration = RouterService._mcpGeneration;
        // The callback owns its continuation dialog until the user finishes or
        // cancels. App-supported tenants must not hand it off to Flutter.
        if (window.location.pathname === '/google-auth') return true;
        const isWebmailSignIn = () => window.location.pathname + window.location.search === WEBMAIL_SIGN_IN_PATH;
        if (isWebmailSignIn() && AppConfig.webmailEnabled && !isEmbed()) {
            const { mountWebmailEntry } = await import('../components/users/webmail_entry.js');
            if (mcpGeneration !== RouterService._mcpGeneration || !isWebmailSignIn()) return true;
            document.getElementById('app')?.style.setProperty('display', 'none');
            const dispose = await mountWebmailEntry(document.getElementById('form-page-container'));
            if (mcpGeneration === RouterService._mcpGeneration && isWebmailSignIn()) {
                RouterService._disposeWebmailEntry = dispose;
            } else dispose();
            return true;
        }
        if (window.location.pathname === ACCOUNT_CONNECTIONS_PATH) {
            const { AccountConnectionsPage } = await import('../components/users/account_connections_page.js');
            if (mcpGeneration !== RouterService._mcpGeneration || window.location.pathname !== ACCOUNT_CONNECTIONS_PATH) return true;
            document.getElementById('app')?.setAttribute('hidden', '');
            RouterService._accountConnectionsPage = new AccountConnectionsPage(document.getElementById('form-page-container'));
            await RouterService._accountConnectionsPage.init();
            return true;
        }
        if (/^\/unit\/[1-9]\d*\/?$/.test(window.location.pathname)) return false;
        if (window.location.pathname === '/settings/mcp-connect') {
            const { McpConnectionPage } = await import('../components/mcp/mcp_connection_page.js');
            if (mcpGeneration !== RouterService._mcpGeneration ||
                window.location.pathname !== '/settings/mcp-connect') return true;
            document.getElementById('app')?.setAttribute('hidden', '');
            RouterService._mcpPage = new McpConnectionPage(document.getElementById('form-page-container'));
            await RouterService._mcpPage.init();
            return true;
        }
        let path = window.location.pathname;
        const fullUrl = window.location.href;

        if (path === '/order') {
            await RouterService.mountForm(null);
            return true;
        }

        // 0. Normalize URL
        path = RouterService.normalizeUrl(fullUrl);

        // Public authentication is owned by web-client startup.
        if (path === '/login' || path === '/login/') return false;

        const scannerRoute = resolveScannerRoute(path);
        if (scannerRoute) {
            const requestedOccasion = new URL(fullUrl).searchParams.get('occasion');
            scannerRoute.returnTo = new URL(fullUrl).searchParams.get('returnTo');
            if (/^[1-9][0-9]*$/.test(requestedOccasion || '')) {
                scannerRoute.occasion = requestedOccasion;
            }
            const target = scannerRoute.canonical || path;
            if (!scannerRoute.code) window.history.replaceState(
                scannerRoute.page==='scan'?scannerInputHistoryState(window.history.state):null, '', target);
            RouterService._lastPath = target;
            await RouterService.mountScanner(scannerRoute);
            return true;
        }

        if (!AppConfig.isAppSupported) {
            const redirect = unsupportedOccasionAppRedirect(path);
            if (redirect === '/') {
                window.history.replaceState(null, '', '/');
                RouterService._lastPath = '/';
                // Main still owns rendering and revealing the catalogue.
                return false;
            }
            if (redirect) path = redirect;
        }

        // 1. Identify Route Type
        // Web Client Routes: / (Home), /index.html, /form/...
        const isWebClientRoute = path === '/' ||
                                 (path === '/events' && AppConfig.organizerLandingEnabled) ||
                                 path === '/index.html' ||
                                 path.startsWith(RouterService.FORM_PATH_PREFIX);

        const isFlutterRoute = RouterService.flutterRoutes.some(r => path.startsWith(r)) ||
            /^\/[^/]+\/(?:admin|reservations)(?:\/|$)/.test(path);

        let shouldRedirectToFlutter = false;
        const requested = new URL(fullUrl);
        const legacyRoute = requested.hash.startsWith('#/')
            ? new URL(requested.hash.slice(1), requested.origin) : null;
        const query = legacyRoute?.search || requested.search;
        let redirectPath = `${path}${query}`;

        if (/^\/(?:resetPassword|reset-password)\/?$/.test(path)) {
            const { SupabaseService } = await import('./supabase_service.js');
            await Promise.all([SupabaseService.initialize(), import('../components/users/login_modal.js')]);
            const modal = document.createElement('login-modal');
            modal.resetToken = new URLSearchParams(query).get('token');
            document.body.appendChild(modal);
            return true;
        }

        // 2. Data-Driven Decision Logic (Mirrors Flutter AppRouter.getDefaultLink)
        if (AppConfig.isAppSupported && !isEmbed()) {
            // Need to fetch data to make a decision
            const { RightsService } = await import('./rights_service.js'); // Lazy load to avoid cycle
            await RightsService.updateAppData();

            const currentLink = RightsService.currentLink;
            const currentUnit = RightsService.currentUnit;

            let defaultLink = "/";
            // Logic mirroring Flutter:
            // if (!AppConfig.isAppSupported) { return "/"; } // Handled by outer if
            // if (RightsService.useOfflineVersion) ... // Skipped for Web

            // An all-unit deployment owns a catalogue at `/`. Its database
            // still has a representative/default occasion for native clients,
            // but that occasion must not replace the web catalogue root.
            if (AppConfig.isAllUnit && path === '/') {
                 defaultLink = '/';
            } else if (currentLink) {
                 defaultLink = RouterService.getOccasionAppPath(currentLink);
            } else if (currentUnit?.id) {
                 // return "/${UnitPage.ROUTE}/${RightsService.currentUnit()?.id}";
                 defaultLink = `/unit/${currentUnit.id}`;
            }

            // Decision:
            if (isFlutterRoute) {
                // Explicit Flutter route -> Redirect
                shouldRedirectToFlutter = true;
            } else if (isWebClientRoute) {
                 // We are on a Web Client Route (Home, Form)
                 // If we are at root /, we might want to "redirect" (SPA navigate) to the default link
                 // BUT ONLY if the default link itself is ALSO a Web Client Route.

                 if (path === '/') {
                     if (defaultLink !== '/') {
                         const targetIsWebClient = defaultLink.startsWith(RouterService.FORM_PATH_PREFIX);

                         if (targetIsWebClient) {
                             // SPA Navigate (Stay in Web Client)
                             window.history.replaceState(null, '', defaultLink);
                             RouterService._lastPath = defaultLink; // Critical: Sync tracker to prevent re-init on popstate
                             path = defaultLink; // Update path for subsequent loading logic
                             shouldRedirectToFlutter = false;
                         } else {
                             // Target is (likely) an Event Occasion link (e.g. /my-fest) or Unit -> Redirect to Flutter
                             shouldRedirectToFlutter = true;
                             redirectPath = `${defaultLink}${query}`;
                         }
                     } else {
                         // Stay at root
                         shouldRedirectToFlutter = false;
                     }
                 } else {
                     // We are at /form/xyz -> Stay.
                     shouldRedirectToFlutter = false;
                 }

            } else {
                 // Unknown deep link (e.g. /my-fest) -> Redirect
                 shouldRedirectToFlutter = true;
            }

        } else {
            // Web Client Only Mode
             if (isWebClientRoute) {
                shouldRedirectToFlutter = false;
            } else if (isFlutterRoute) {
                shouldRedirectToFlutter = true;
            } else {
                // Unknown route -> Home
                window.history.replaceState(null, '', '/');
                RouterService._lastPath = '/';
                // Main still owns rendering and revealing the catalogue.
                return false;
            }
        }

        // 3. Execute Redirect Purpose
        if (shouldRedirectToFlutter) {
             await prepareFlutterRuntime();
             // 1. Handover Strategy:
             // If we are at /transfer in the Web Client, it means we need to perform the handover to Flutter.
             // (In Production, the server handles this, but in Localhost/SPA navigation, we handle it here).

             // The public program shares the same origin and stable Supabase
             // auth-storage namespace as Flutter. Sending it through the
             // authenticated /transfer flow can replace the requested event
             // route with a unit dashboard (or login for anonymous visitors).
             // Navigate directly; any existing session remains available.
             if (RouterService.isPublicOccasionProgramPath(redirectPath)) {
                 window.location.replace(redirectPath);
                 return true;
             }

             if (!path.endsWith('auth_bridge.html')) {
                 // Fetch session to pass fresh tokens
                 const { SupabaseService } = await import('./supabase_service.js');
                 const { data } = await SupabaseService.getClient().auth.getSession();
                 let sessionFragment = '';

                 if (data?.session) {
                     const { access_token, refresh_token } = data.session;
                     if (access_token && refresh_token) {
                         sessionFragment = `#access_token=${access_token}&refresh_token=${refresh_token}&token_type=bearer&type=recovery`;
                     }
                 }

                 let redirectUrl = `${window.location.origin}/auth_bridge.html`;
                 if (sessionFragment) {
                     redirectUrl += sessionFragment;
                 }
                 // pass the target path as a query param so auth_bridge.html can append it.
                 // The deep link callback in Flutter will handle the session.
                 const separator = redirectUrl.includes('#') ? '&' : '?';
                 redirectUrl += `${separator}redirect=${encodeURIComponent(redirectPath)}`;

                 window.location.replace(redirectUrl);
                 return true; // Stop SPA load
             }
        }

        // 4. Handle normalized path updates (UX polish)
        if (!shouldRedirectToFlutter) {
             // Clean URL if it contains query parameters or hash
             const hasPreview = window.location.search && window.location.search.includes('preview=true');
             const hasSearch = window.location.search && (window.location.search.includes('?q=') || window.location.search.includes('&q='));

             if (!isEmbed() && !hasPreview && !hasSearch && !RouterService.hasPersonalOrderLink() && (window.location.search || window.location.hash || fullUrl.includes('?'))) {
                  const attribution = publicFormAttributionSearch({pathname: path, search: query});
                  window.history.replaceState(null, '', path + attribution);
                  RouterService._lastPath = path; // Sync tracker
             }
             if (fullUrl.includes('https://') && window.location.pathname.startsWith('/https:')) {
                  window.history.replaceState(null, '', path);
                  RouterService._lastPath = path; // Sync tracker
             }
        }

        // 5. Load Component
        if (path.startsWith(RouterService.FORM_PATH_PREFIX)) {
            const cleanLink = RouterService.getFormLink(path);
            if (cleanLink) {
                await RouterService.mountForm(cleanLink);
                return true; // Handled
            }
        }

        return false;
    }

    static async mountScanner(route) {
        this._scannerPage?.clear();
        document.getElementById('app')?.style.setProperty('display', 'none');
        const host = document.getElementById('form-page-container');
        host.style.display = 'block';
        const { SupabaseService } = await import('./supabase_service.js');
        const domain = ['program', 'reception'].includes(route.page);
        if (domain) await SupabaseService.initialize();
        const client = domain ? SupabaseService.getClient() : {
            get supabaseUrl() { return SupabaseService._backend.supabaseUrl; },
            get scannerBackendContext() {
                const backend = SupabaseService._backend;
                return {
                    generation: backend.isCanonical ? 1 : 0,
                    origin: backend.supabaseUrl,
                    organization: backend.organizationId,
                };
            },
            async rpc(...args) {
                await SupabaseService.initialize();
                return SupabaseService.getClient().rpc(...args);
            },
        };
        const { ScanPage } = await import('../components/scan/scan_page.js');
        const { ScannerDomainPage } = await import('../components/scan/scanner_domain_page.js');
        this._scannerPage = domain
            ? new ScannerDomainPage(host, { client })
            : new ScanPage(host, { client });
        await this._scannerPage.init(route);
        this._lastPath = window.location.pathname;
    }

    static normalizeUrl(url) {
        let path = url;

        // Absolute URLs can come from any valid deployment origin, including
        // Cloudflare preview domains. Routing depends on their path, never on
        // whether the origin happens to be listed in compatibleUrls.
        try {
            const uri = new URL(url);
            path = `${uri.pathname}${uri.search}${uri.hash}`;
        } catch (_) {
            // Relative and legacy malformed paths are normalized below.
        }

        // Handle malformed paths e.g. /https://domain.com/path
        if (path.match(/^\/https?:/)) {
             const matchedBaseInternal = AppConfig.compatibleUrls.find(u => u && path.includes(u));
             if (matchedBaseInternal) {
                 const index = path.indexOf(matchedBaseInternal);
                 path = path.substring(index + matchedBaseInternal.length);
             }
        }

        // 2. Identify and Extract Legacy Hash /#/ regardless of preceding query params
        // Example: /?fbclid=123/#/form/slug  -> should extract /form/slug

        // Strategy: First split by # to isolate potential legacy hash
        const parts = path.split('#');
        if (parts.length > 1) {
            // Check if the part after # starts with / (Legacy Hash pattern)
            // or if it's the specific pattern we support
            const fragment = parts[1];
            if (fragment.startsWith('/')) {
                path = fragment; // Take the hash path as the new root
            } else {
                 // It's a normal fragment (e.g. #section), so we just want the path part before it.
                 // BUT wait, if we had /path#section, we want /path.
                 // If we had /?query#section, we want / (and query stripped later).
                 path = parts[0];
            }
        }

        // 2.5 Strip Query Parameters (Strict Sanitization)
        // Now that we've potentially re-rooted to the hash path, strip queries from it.
        // Also strip queries from the original path if we didn't re-root (e.g. /path?q=1)
        path = path.split('?')[0];

        // 3. Ensure leading slash
        if (!path.startsWith('/')) {
            path = '/' + path;
        }

        return path;
    }

    // Listen for PopState
    static _lastPath = window.location.pathname;
    static _scannerPage = null;
    static _disposeWebmailEntry = null;
    static _mcpPage = null;
    static _mcpGeneration = 0;

    static disposeWalletPage() {
        RouterService._walletPage?.clear();
        RouterService._walletPage = null;
    }

    static disposeMcpPage() {
        RouterService._mcpGeneration++;
        RouterService._mcpPage?.dispose();
        RouterService._mcpPage = null;
        RouterService._accountConnectionsPage?.dispose();
        RouterService._accountConnectionsPage = null;
    }

    static initPopStateListener() {
        window.addEventListener('popstate', async (event) => {
            const path = window.location.pathname;

            // Scanner input modes own their same-document history, before route
            // comparisons: secret-link entry may have canonicalized its URL.
            if (RouterService._scannerPage?.handleInputHistory?.(event)) {
                RouterService._lastPath = path;
                return;
            }

            // Ignore hash changes (SPA overlays)
            if (path === RouterService._lastPath) {
                return;
            }
            RouterService._lastPath = path;
            RouterService.disposeMcpPage();
            RouterService.disposeWalletPage();
            RouterService._disposeVolunteerSignup?.();
            RouterService._disposeVolunteerSignup = null;

            const scannerRoute = resolveScannerRoute(path);
            if (scannerRoute) {
                await RouterService.mountScanner(scannerRoute);
                return;
            }
            RouterService._scannerPage?.clear();
            RouterService._scannerPage = null;

            if (path.startsWith(RouterService.FORM_PATH_PREFIX)) {
                 const link = RouterService.getFormLink(path);
                 await RouterService.mountForm(link);
            } else {
                 window.location.reload();
            }
        });
    }

    static get onPopState() {
        return {
            listen: (callback) => {
                window.addEventListener('popstate', callback);
                return { cancel: () => window.removeEventListener('popstate', callback) };
            }
        };
    }
}
