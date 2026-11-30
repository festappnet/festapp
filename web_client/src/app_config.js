import { APP_VERSION } from './version.js';

export class AppConfig {
  static organizerLandingEnabled = false;
    static maxTicketsPerOrder = 20;
    static version = APP_VERSION;
    static appName = 'GoPay pilot - vstupenky.online';
    static appTitleShort = 'GoPay pilot';
    static supabaseUrl = 'https://milk-fcc-telecom-acquisitions.trycloudflare.com';
    static anonKey = 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJvbGUiOiJhbm9uIiwiZXhwIjoxOTgzODEyOTk2fQ.wtjgMUeeqKnEpDXTocG5FSxZuKGVDGLbgJjyVFEo8C8';
    static backendActivationTenantId = '';
    static backendActivationManifestUrl = '';
    static backendActivationCanonicalManifestSha256 = '';
    static backendActivationCanonicalSupabaseUrl = '';
    static backendActivationCanonicalAnonKey = '';
    static backendActivationCanonicalOrganizationId = 0;
    static backendActivationCanonicalProfileSha256 = '';
    static organization = 1;
    static forceOccasionLink = null;
    static isAllUnit = false;
    static isAppSupported = false;
    static flutterAppUrl = '';
    static webLink = "https://prodej-gopay.vstupenky.online";
    static privacyUrl = "https://prodej-gopay.vstupenky.online/privacy/";
    static privacyChoicesUrl = "https://prodej-gopay.vstupenky.online/privacy/choices/";
    static termsUrl = "https://prodej-gopay.vstupenky.online/terms/";
    static supportUrl = "https://prodej-gopay.vstupenky.online/support/";
    static deleteAccountUrl = "https://prodej-gopay.vstupenky.online/delete-account/";
    static imageApiUrl = 'https://milk-fcc-telecom-acquisitions.trycloudflare.com';
    static imageProjectId = 'default';
    static compatibleUrls = [AppConfig.webLink];

    
    // Localization
    static supportedLanguages = ['cs', 'sk'];
    static legacyAutoLanguage = 'cs';
    static defaultLanguage = 'cs';

    // Local Storage Keys
    static Keys = {
        theme: 'theme',
        auth: 'sb-gopay-pilot-v1-auth-token'
    };
}
