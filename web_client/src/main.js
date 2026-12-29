import './startup/consent_link_prepare.js';
import { isEmbed, applyEmbedContext } from './services/embed_context.js';
import './embed.css';
import './html_gallery.css';
import { handleHelpAction } from './startup/help_action.js';
import { handleOrganizerIntent } from './startup/organizer_intent.js';
import { GoogleAuthService, takePasskeySignInHandoff } from './services/google_auth_service.js';
import { LoginModal } from './components/users/login_modal.js';
import { AuthService } from './services/auth_service.js';
import { takeRecoveryIntent } from './components/users/passkey_recovery.js';
applyEmbedContext();
const recoveryIntent = isEmbed() ? null : takeRecoveryIntent();
const googleCallback = isEmbed() || window.__festappPrivateTicketTransfer || window.__festappVolunteerSignupInvite
    ? null : GoogleAuthService.takeCallback();
import './theme_config.css';
import { AppConfig } from './app_config.js';
import { SupabaseService } from './services/supabase_service.js';
import { RightsService } from './services/rights_service.js';
import { RouterService } from './services/router_service.js';
import { LocalizationService } from './services/localization_service.js';
import { ThemeService } from './services/theme_service.js';
import { UnitPage } from './components/unit/unit_page.js';
import { UserHeader } from './components/users/user_header.js';
import { FeedbackFab } from './components/feedback/feedback_fab.js';
import { ImageLoader } from './utils/image_loader.js';
import { initializeCoreServices } from './startup/initialize_core_services.js';
import { resolveScannerRoute } from './services/scanner_routes.js';
import { publicCheckoutLocation } from './utils/public_form_location.js';
import { earlyFormLoad } from './startup/early_form_load.js';
import { DbForms } from './components/forms/db_forms.js';

class Main {
    static async init() {
        try {
            ThemeService.init();
            if (window.__festappPrivateTicketTransfer) {
                window.FestappRuntime?.protectDraft();
                const token = window.__festappTicketTransferToken;
                delete window.__festappTicketTransferToken;
                const [{mountTicketTransferRecipient}] = await Promise.all([
                    import('./components/forms/ticket_transfer_recipient.js'),
                    import('./components/forms/form_component.css'),
                    LocalizationService.init({persist: false}),
                    SupabaseService.initialize(),
                ]);
                const host = document.getElementById('form-page-container');
                host.style.display = 'block';
                document.getElementById('public-seo-summary')?.remove();
                document.getElementById('app').style.display = 'none';
                void mountTicketTransferRecipient(host, SupabaseService.getGuestClient(), token);
                window.markFestappAppReady?.();
                return;
            }
            if (window.__festappVolunteerSignupInvite) {
                await Promise.all([LocalizationService.init({persist: false}), SupabaseService.initialize()]);
                await RouterService.handleInitialLoad();
                RouterService.initPopStateListener();
                window.markFestappAppReady?.();
                return;
            }
            // Vite also preloads the chunk's CSS. Failure leaves routing's normal retry.
            if (/^\/form\/[^/]+\/?$/.test(window.location.pathname)) RouterService.preloadForm().catch(() => {});
            if (window.location.pathname === '/wallet' || /^\/(?:resetPassword|reset-password)\/?$/.test(window.location.pathname)) {
                await LocalizationService.init();
                await RouterService.handleInitialLoad();
                RouterService.initPopStateListener();
                window.markFestappAppReady?.();
                return;
            }
            // A prepared scanner must mount its local shell before optional
            // account refresh or rights startup can require network access.
            const scannerRoute = resolveScannerRoute(RouterService.normalizeUrl(window.location.href));
            if (scannerRoute) {
                await LocalizationService.init();
                SupabaseService.initializeScannerOffline();
                await RouterService.handleInitialLoad();
                RouterService.initPopStateListener();
                window.markFestappAppReady?.();
                return;
            }
            const publicCheckout = publicCheckoutLocation(window.location);
            // 1. Init Core Services
            await initializeCoreServices({
                localizationService: LocalizationService,
                supabaseService: SupabaseService,
                rightsService: RightsService,
                // Content pages need account context without a later router fetch.
                isAppSupported: AppConfig.isAppSupported && document.body.dataset.page !== 'organizers',
                // FormPage owns its scoped rights; public forms do not need catalogue context.
                deferAppContext: isEmbed() || publicCheckout,
                onBackendReady: () => earlyFormLoad.start({win: window, service: SupabaseService, load: link => DbForms.getFormByLink(link)}),
            });
            ImageLoader.init(); // Initialize Image Loader

            let resumedVerification = false;
            if (recoveryIntent) {
                const modal = new LoginModal();
                modal.recoveryIntent = recoveryIntent;
                document.body.appendChild(modal);
                resumedVerification = true;
            } else if (googleCallback) {
                const modal = new LoginModal();
                document.body.appendChild(modal);
                modal._setView('google_completing');
                try { modal.showGoogleResult(await GoogleAuthService.complete(googleCallback)); }
                catch (error) { modal.googleError = error.message; modal._setView('login'); }
            } else if (!isEmbed() && !publicCheckout) {
                const pending = await AuthService.resumeVerification().catch(() => null);
                const passkeyHandoff = takePasskeySignInHandoff();
                if (pending || passkeyHandoff !== null) {
                    const modal = new LoginModal();
                    document.body.appendChild(modal);
                    if (pending) modal._showVerification(pending);
                    else void modal.showPasskeySignIn(passkeyHandoff);
                    resumedVerification = true;
                }
            }

            // Static public content owns this document; only shared account services run.
            if (document.body.dataset.page === 'organizers') {
                window.markFestappAppReady?.();
                return;
            }

            // The callback owns the current dialog, including recoverable errors.
            // Do not mount a second organizer dialog after restoring its URL.
            const entryIntent = isEmbed() || googleCallback || resumedVerification ? null :
                await handleHelpAction() || await handleOrganizerIntent();
            if (entryIntent === 'navigated') {
                window.markFestappAppReady?.();
                return;
            }

            // 2. Check Routing (SPA Support)
            if (!entryIntent && !resumedVerification && await RouterService.handleInitialLoad()) {
                 RouterService.initPopStateListener();
                 window.markFestappAppReady?.();
                 return;
            }

            // 3. Init UI Components
            // UserHeader is now a web component and auto-inits via tag in HTML
            const eventDiscovery = AppConfig.webLink === 'https://vstupenky.online'
                && /^\/events\/?$/.test(window.location.pathname);
            const unitPage = new UnitPage('events-grid', { eventDiscovery });
            unitPage.init('event-search');
            FeedbackFab.init('feedback-fab');

            // 4. Initial Fetch
            const unitMatch = window.location.pathname.match(/^\/unit\/([1-9]\d*)\/?$/);
            await unitPage.loadOccasions(AppConfig.organization, unitMatch ? Number(unitMatch[1]) : null);

            // Reveal the catalogue after the styled cards or retry state are ready.
            const app = document.getElementById('app');
            if (app) app.style.display = 'flex';

            // Init PopState forভাগে logic
            RouterService.initPopStateListener();
            window.markFestappAppReady?.();



        } catch (e) {
            console.error("Initialization Error:", e);
            window.failFestappWebClientStartup?.('web-initialization-error');
        }
    }
}

// Start
if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', Main.init, { once: true });
} else {
    Main.init();
}
