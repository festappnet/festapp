import { isValidEmail } from '../../logic/email_address.js';
import { EmailSuffixConfirmation } from '../forms/email_suffix_confirmation.js';

import { GoogleAuthService, passkeySignInDestination } from '../../services/google_auth_service.js';
import { offersRecovery, recoveryForm, submitRecovery } from './passkey_recovery.js';
import { AccountRecoveryPanel } from './account_recovery_panel.js';
import { GOOGLE_AUTH_STYLES, GOOGLE_G } from './google_auth_styles.js';
import { PasskeyService } from '../../services/passkey_service.js';
import { AuthService } from '../../services/auth_service.js';
import { CommonStrings } from '../shared/common_strings.js';
import { passwordVisibilityIcon, togglePasswordVisibility } from '../shared/password_visibility.js';
import { ToastHelper } from '../ui/toast.js';
import { Modal } from '../ui/modal.js';
import { RightsService } from '../../services/rights_service.js';
import { LocalizationService } from '../../services/localization_service.js';
import { AppConfig } from '../../app_config.js';
import { SHARED_MODAL_STYLES } from '../shared/modal_styles.js';
import { RouterService } from '../../services/router_service.js';
// import './login_modal.css'; // Removed in favor of inline styles for test compatibility

const registrationEmailSyntax = input => isValidEmail(input.value);

const LOGIN_MODAL_STYLES = SHARED_MODAL_STYLES + GOOGLE_AUTH_STYLES + `
.auth-container .passkey-verification h2 { margin-block-end: 12px; }
.auth-container .passkey-verification p { margin: 0; text-align: start; }
.auth-container .passkey-verification .passkey-feedback:not(:empty) { margin-block-start: 12px; }
.auth-container .passkey-verification .btn-primary { margin-block-start: 20px; }
`;

export class LoginModal extends HTMLElement {
    constructor() {
        super();
        this.currentView = 'login'; // login, register, forgot
        this.emailSuffixConfirmations = new Map();
        this.isLoading = false;
        this.googleEnabled = false;
        this.passkeyEnabled = false;
        this.googleResult = null;
        this.googleError = '';
        
        // Bind methods
        this._render = this._render.bind(this);
        this._handleReset = this._handleReset.bind(this);
        this._handleChangePassword = this._handleChangePassword.bind(this);
        this._handleLogin = this._handleLogin.bind(this);
        this._handleRegister = this._handleRegister.bind(this);
    }

    _isRegistrationEnabled() {
        const orgSettings = RightsService.context?.organization;
        // Check exact boolean false to disable, otherwise default directly to enabled (legacy/fallback)
        if (orgSettings && typeof orgSettings.IS_REGISTRATION_ENABLED === 'boolean') {
            return orgSettings.IS_REGISTRATION_ENABLED;
        }
        return true; 
    }

    set resetToken(token) {
        this._resetToken = token?.trim() ?? '';
        this._resetLinkState = 'checking';
        this._setView('reset_password');
        void this._checkResetLink();
    }

    async _checkResetLink() {
        const check = AuthService.checkPasswordResetLink(this._resetToken);
        this._resetLinkCheck = check;
        this._resetLinkState = 'checking';
        this._updateContent();
        let state;
        try {
            state = await check ? 'valid' : 'invalid';
        } catch {
            state = 'unavailable';
        }
        if (this._resetLinkCheck !== check || this.currentView !== 'reset_password') return;
        this._resetLinkState = state;
        this._updateContent();
    }

    get _isMandatoryReset() {
        return this.currentView === 'reset_password';
    }

    connectedCallback() {
        this._handleKeyDown = this._handleKeyDown.bind(this);
        window.addEventListener('keydown', this._handleKeyDown);
        this._previousFocus = document.activeElement;
        if (this.currentView === 'login' && this.recoveryIntent?.action === 'recover-access') {
            this.currentView = 'forgot';
            this.recoveryIntent = null;
            this.webmailRecovery = true;
        }
        this._render();
        GoogleAuthService.capability().then(enabled => {
            if (!this.isConnected) return;
            this.googleEnabled = enabled;
            if (['login', 'register'].includes(this.currentView)) this._updateContent(true);
        });
        void offersRecovery().then(enabled => {
            if (!this.isConnected || !enabled) return;
            this.recoveryEnabled = true;
            const alternative = this.authContainer.querySelector('#recover-key[hidden]');
            if (alternative) {
                alternative.hidden = false;
                this.authContainer.querySelector('#lost-key-support')?.remove();
            }
            if (this.currentView !== 'login') return;
            if (this.recoveryIntent) this._setView('recover-key');
            else this._updateContent(true);
        });
        this._passkeyCapability = PasskeyService.capability();
        this._passkeyCapability.then(enabled => {
            if (!this.isConnected || !enabled) return;
            this.passkeyEnabled = true;
            if (this.currentView === 'login') this._updateContent(true);
        });
    }
    
    disconnectedCallback() {
        this._passkeyPrompt?.abort();
        this._disposeEmailSuffix?.();
        this.emailSuffixConfirmations.clear();
        window.removeEventListener('keydown', this._handleKeyDown);
    }
    
    _handleKeyDown(e) {
        if (e.key === 'Tab' && this.authContainer) {
            const items = [...this.authContainer.querySelectorAll('button:not(:disabled),input:not(:disabled),select:not(:disabled),a[href]')];
            const first = items[0], last = items.at(-1);
            if (e.shiftKey && document.activeElement === first) { e.preventDefault(); last?.focus(); }
            else if (!e.shiftKey && document.activeElement === last) { e.preventDefault(); first?.focus(); }
        }
        if (e.key === 'Escape') {
            // Respect the mandatory reset check inside modal.close()
            if (this.modal) this.modal.close();
        }
    }

    _render() {
        this.innerHTML = `<style>${LOGIN_MODAL_STYLES}</style>`;
        
        this.modal = document.createElement('app-modal');
        // Create container programmatically to ensure we have a reference and it's attached correctly
        this.authContainer = document.createElement('div');
        this.authContainer.className = 'auth-container';
        
        this.modal.appendChild(this.authContainer);
        this.appendChild(this.modal);
        
        this.modal.open();
        
        this._updateContent();
        this.authContainer.tabIndex = -1;
        this.authContainer.focus();
        
        const originalClose = this.modal.close.bind(this.modal);
        this.modal.close = () => {
            // Prevent closing if we are in the middle of a forced reset
            if (this._isMandatoryReset || ((this._verification || this._passkeyPrompt) && this.isLoading)) {
                return;
            }
            
            // Dismiss sticky toast if exists
            if (this._stickyToast) {
                this._stickyToast.hide();
                this._stickyToast = null;
            }

            GoogleAuthService.cancel();
            this._passkeyReturnPath = undefined;
            const verification = this._verification;
            this._verification = null;
            this.authContainer.querySelector('account-recovery-panel')?.remove();
            if (verification && !verification.recovery) void AuthService.cancelVerification(verification).catch(() => {});
            originalClose();
            this._previousFocus?.focus?.();
            setTimeout(() => {
                if(this.parentNode) this.parentNode.removeChild(this);
            }, 300);
        };
    }
    
    _updateContent(preserveFields = false) {
        const previousFields = preserveFields && this.authContainer ? [...this.authContainer.querySelectorAll('input[id]:not([id=""])')].map(input => ({ id: input.id, value: input.value, checked: input.checked, focused: input === document.activeElement })) : [];

        if (!this.authContainer) return;
        const activeModeButton = preserveFields && this.authContainer.contains(document.activeElement)
            ? document.activeElement.closest('[data-auth-mode]') : null;
        const modeGroup = activeModeButton?.closest('.auth-switch-footer') ? '.auth-switch-footer' : '.auth-modes';
        const scrollTop = preserveFields ? this.authContainer.querySelector('.auth-body')?.scrollTop : 0;
        this._disposeEmailSuffix?.();

        try {
            this.modal?.classList.toggle('account-entry', ['login', 'register'].includes(this.currentView));
            this.authContainer.innerHTML = this._getContent();
            
            // Re-add Close Button as innerHTML wipe removes it
            // Only show if closable (not mandatory reset)
            if (!this._isMandatoryReset) {
                const closeBtn = document.createElement('button');
                closeBtn.className = 'modal-close-btn';
                closeBtn.type = 'button';
                closeBtn.setAttribute('aria-label', CommonStrings.googleClose);
                closeBtn.textContent = '×';
                closeBtn.onclick = () => this.modal.close();
                const header = this.authContainer.querySelector('.auth-header');
                (header || this.authContainer).appendChild(closeBtn);
            }

            this.authContainer.setAttribute('role', 'dialog');
            this.authContainer.setAttribute('aria-modal', 'true');
            this.authContainer.setAttribute('aria-label', this.authContainer.querySelector('h2')?.textContent || CommonStrings.signIn);
            this.authContainer.setAttribute('aria-busy', String(this.isLoading));
            this._attachListeners();
            this._initPasswordToggles();
            if (scrollTop) this.authContainer.querySelector('.auth-body').scrollTop = scrollTop;
            if (activeModeButton) {
                this.authContainer.querySelector(`${modeGroup} [data-auth-mode="${activeModeButton.dataset.authMode}"]`)?.focus();
            }
            for (const previous of previousFields) {
                const input = this.authContainer.querySelector(`#${previous.id}`);
                if (input) { input.value = previous.value; input.checked = previous.checked; if(previous.focused) input.focus(); }
            }
            if (this.currentView === 'register') this._disposeEmailSuffix = EmailSuffixConfirmation.install(this.authContainer.querySelector('#register-form'), this.emailSuffixConfirmations, undefined, registrationEmailSyntax);
        } catch (e) {
            console.error("LoginModal render error:", e);
            this.authContainer.innerHTML = `<p class="error">Error rendering form. Please try again.</p>`;
        }
    }

    _getContent() {
        // Helper to generate a validated field wrapper
        const validatedField = (id, label, type = 'text', required = true, minlength = 0, placeholder = '', autocomplete = 'on') => {
            const isPassword = type === 'password';
            const example = placeholder || ({
                email: CommonStrings.emailExample,
                firstName: CommonStrings.firstNameExample,
                lastName: CommonStrings.lastNameExample,
                password: CommonStrings.passwordPlaceholder,
            })[id] || '';

            
            return `
            <div class="form-field-container" data-field="${id}">
                <div class="form-group ${isPassword ? 'password-group' : ''}">
                    <label for="${id}">${label}</label>
                    <div class="input-wrapper">
                        <input 
                            type="${type}" 
                            id="${id}" 
                            name="${id}" 
                            ${required ? 'required' : ''} 
                            ${minlength > 0 ? `minlength="${minlength}"` : ''}
                            ${example ? `placeholder="${example}"` : ''}
                            autocomplete="${autocomplete}"
                            ${type === 'email' ? 'inputmode="email" autocapitalize="none" spellcheck="false"' : ''}
                        >
                        ${isPassword ? `
                        <button type="button" class="btn-icon toggle-password" data-target="${id}" aria-label="${CommonStrings.googlePasswordVisibility}" aria-pressed="false">
                            ${passwordVisibilityIcon()}
                        </button>
                        ` : ''}
                    </div>
                </div>
                <div class="form-field-error" id="${id}-error"></div>
            </div>
            `;
        };

        const registrationInformation = `<p class="auth-registration-info">${CommonStrings.signupLegalNotice(
            `<a href="${AppConfig.termsUrl}" target="_blank" rel="noopener noreferrer">${CommonStrings.signupTerms}</a>`,
            `<a href="${AppConfig.privacyUrl}" target="_blank" rel="noopener noreferrer">${CommonStrings.signupPrivacy}</a>`,
        )}</p>`;

        const googleAction = this.googleEnabled ? `<button type="button" class="google-button" id="google-start" ${this.isLoading ? 'disabled' : ''}>${GOOGLE_G}<span>${this.isLoading ? CommonStrings.googleOpening : CommonStrings.googleContinue}</span></button><div class="auth-divider">${CommonStrings.emailAlternative}</div>` : '';
        const passkeyAction = this.passkeyEnabled ? `<button type="button" class="btn-primary" id="passkey-start" ${this.isLoading ? 'disabled' : ''}>${CommonStrings.passkeySignIn}</button><div class="passkey-feedback" aria-live="polite"></div>` : '';
        const feedback = this.googleError ? `<div class="auth-feedback" role="alert">${this._googleErrorText()}</div>` : '';
        if (this.currentView === 'google_completing') return `<h2>${CommonStrings.signIn}</h2><p role="status">${CommonStrings.googleCompleting}</p>`;
        if (this.currentView === 'recover-key') return recoveryForm(this.recoveryIntent?.action);
        if (this.currentView === 'account_recovery') return `<h2>${LocalizationService.tr('AccountSecurity.recoveryTitle')}</h2>`;
        if (this.currentView === 'mfa') {
            const enrollment = this._verification?.passkeyEnrollmentRequired;
            if (enrollment || this._verification?.passkeyRequired || this._passkeyReturnPath !== undefined) {
                const text = key => LocalizationService.tr(`AccountSecurity.${key}`);
                const stepUp = this._verification?.passkeyRequired;
                const capable = enrollment ? PasskeyService.supportsRegistration() :
                    stepUp ? PasskeyService.credentialSupport() : this.passkeyEnabled;
                const title = enrollment ? text('passkeyEnrollmentTitle')
                    : stepUp ? text('passkeyVerificationTitle') : CommonStrings.passkeySignIn;
                const hint = text(!capable ? 'passkeyRequiredBrowser'
                    : enrollment ? 'passkeyEnrollmentHint' : 'passkeyRequiredSignIn');
                const action = capable ? `<button type="button" class="btn-primary" id="passkey-start" aria-describedby="passkey-hint" ${this.isLoading ? 'disabled' : ''}>${text(enrollment ? 'passkeyEnrollmentAction' : 'verifyWithPasskey')}</button>` : '';
                const signOut = this._verification ? `<button type="button" class="btn-secondary" id="passkey-sign-out" ${this.isLoading ? 'disabled' : ''}>${CommonStrings.signOut}</button>` : '';
                const password = enrollment ? `<button type="button" class="btn-secondary" id="passkey-password" ${this.isLoading ? 'disabled' : ''}>${text('passkeyEnrollmentPassword')}</button>` : '';
                return `<div class="passkey-verification">
                    <h2>${title}</h2>
                    <p>${text('passkeyAccountRequired')}</p>
                    <p class="auth-subtitle" id="passkey-hint">${hint}</p>
                    <div class="passkey-feedback" aria-live="polite"></div>
                    ${action}${password}
                    ${stepUp && !enrollment ? this._lostKeyOption() : ''}
                    ${signOut}
                </div>`;
            }
            const googleKey = this.googleResult?.mfaMethod === 'webauthn';
            const showCode = this._verification ? this._verification.factors.length > 0 : !googleKey;
            const keys = this._verification?.webauthn ?? [];
            const codeForm = showCode ? `<p id="mfa-hint">${this._verification ? CommonStrings.mfaEnterAuthenticatorCode : CommonStrings.googleMfa}</p>
                <form id="mfa-form" method="post">
                    ${this._verification?.factors.length > 1 ? `<label for="mfa-factor">${CommonStrings.mfaAuthenticator}</label><select id="mfa-factor"></select>` : ''}
                    <label for="mfa-code">${CommonStrings.googleCode}</label>
                    <input type="text" id="mfa-code" name="otp" autocomplete="one-time-code" inputmode="numeric"
                        pattern="[0-9]{6}" maxlength="6" aria-describedby="mfa-hint" required>
                    <button type="submit" class="btn-primary" ${this.isLoading ? 'disabled' : ''}>${CommonStrings.googleVerifyCode}</button>
                </form>` : '';
            const keyAction = keys.length || googleKey ? `
                ${keys.length > 1 ? `<label for="webauthn-factor">${CommonStrings.mfaSecurityKey}</label><select id="webauthn-factor"></select>` : ''}
                <button type="button" class="btn-secondary" id="webauthn-verify" ${this.isLoading ? 'disabled' : ''}>${CommonStrings.mfaVerifySecurityKey}</button>` : '';
            return `<h2>${CommonStrings.signIn}</h2>${feedback}${codeForm}${keyAction}`;
        }
        if (this.currentView === 'google_proof') return `<h2>${this.googleResult?.intent === 'unlink' ? CommonStrings.googleUnlink : CommonStrings.googleLink}</h2><p class="auth-subtitle">${this.googleResult?.intent === "unlink" ? CommonStrings.googleUnlinkProof : CommonStrings.googleProof}</p>${feedback}<form id="google-proof-form" novalidate>${validatedField('email', CommonStrings.email, 'email', true, 0, '', 'username')}${validatedField('password', CommonStrings.password, 'password', true, 0, '', 'current-password')}<button type="submit" class="btn-primary" ${this.isLoading ? 'disabled' : ''}>${this.isLoading ? CommonStrings.loading : this.googleResult?.intent === 'unlink' ? CommonStrings.googleUnlink : CommonStrings.googleLink}</button><div class="auth-links"><button type="button" class="btn-link" id="link-forgot">${CommonStrings.forgotPassword}</button><button type="button" class="btn-link" id="google-restart">${CommonStrings.googleRetry}</button></div></form>`;
        if (this.currentView === 'google_profile') return `<h2>${CommonStrings.googleProfile}</h2>${feedback}<form id="google-profile-form" novalidate><div class="form-row">${validatedField('firstName', CommonStrings.firstName, 'text', true, 0, '', 'given-name')}${validatedField('lastName', CommonStrings.lastName, 'text', true, 0, '', 'family-name')}</div><p id="google-profile-email"></p>${this.googleResult?.mailboxRequired ? `<p>${CommonStrings.googleMailbox}</p><button type="button" class="btn-secondary" id="google-send-code">${CommonStrings.googleSendCode}</button>${validatedField('mailbox-code',CommonStrings.googleCode,'text',false)}<button type="button" class="btn-secondary" id="google-verify-code">${CommonStrings.googleVerifyCode}</button>` : ''}<label class="auth-consent"><input type="checkbox" id="google-consent" required><span>${CommonStrings.googleConsent} <a href="${AppConfig.termsUrl}" target="_blank" rel="noopener noreferrer">${CommonStrings.googleTerms}</a> <a href="${AppConfig.privacyUrl}" target="_blank" rel="noopener noreferrer">${CommonStrings.googlePrivacy}</a></span></label><div class="google-profile-actions"><button type="submit" class="btn-primary" ${this.isLoading || this.googleResult?.mailboxRequired ? 'disabled' : ''}>${this.isLoading ? CommonStrings.loading : CommonStrings.googleCreate}</button><button type="button" class="btn-link" id="google-link">${CommonStrings.googleLink}</button></div></form>`;
        const entryHeader = title => `
            <header class="auth-header"><h2>${title}</h2></header>
            ${this._isRegistrationEnabled() ? `
                <div class="auth-modes" role="group" aria-label="${title}">
                    <button type="button" data-auth-mode="login" aria-pressed="${this.currentView === 'login'}" ${this.isLoading ? 'disabled' : ''}>${CommonStrings.existingAccountMode}</button>
                    <button type="button" data-auth-mode="register" aria-pressed="${this.currentView === 'register'}" ${this.isLoading ? 'disabled' : ''}>${CommonStrings.newAccountMode}</button>
                </div>` : ''}
        `;
        if (this.currentView === 'login') {
            return `
                ${entryHeader(CommonStrings.loginTitle)}
                <div class="auth-body">
                    ${feedback}${passkeyAction}${googleAction || (passkeyAction ? `<div class="auth-divider">${CommonStrings.emailAlternative}</div>` : '')}
                    <form id="login-form" novalidate>
                        ${validatedField('email', CommonStrings.email, 'email', true, 0, ' ', 'username')}
                        ${validatedField('password', CommonStrings.password, 'password', true, 0, ' ', 'current-password')}
                        <button type="submit" class="${this.passkeyEnabled ? 'btn-secondary' : 'btn-primary'}" ${this.isLoading ? 'disabled' : ''}>
                            ${this.isLoading ? CommonStrings.loading : CommonStrings.signIn}
                        </button>
                        <div class="auth-links">
                            ${this.recoveryEnabled ? `<button type="button" class="btn-link" id="recover-key">${LocalizationService.tr('AccountSecurity.recoverKey')}</button>` : ''}
                            <button type="button" class="btn-link" id="link-forgot">${CommonStrings.forgotPassword}</button>
                        </div>
                    </form>
                </div>
                ${this._isRegistrationEnabled() ? `<div class="auth-switch-footer"><span>${CommonStrings.newAccountPrompt}</span><button type="button" class="btn-link" id="link-register" data-auth-mode="register" ${this.isLoading ? 'disabled' : ''}>${CommonStrings.createAccount}</button></div>` : ''}
            `;
        } else if (this.currentView === 'register') {
             return `
                ${entryHeader(CommonStrings.createAccount)}
                <div class="auth-body">
                    ${feedback}${googleAction}
                    <form id="register-form" autocomplete="on" novalidate>
                        ${validatedField('email', CommonStrings.email, 'email', true, 0, '', 'email')}
                        <div class="form-row">
                            <div style="flex:1">
                                ${validatedField('firstName', CommonStrings.firstName, 'text', true, 0, '', 'given-name')}
                            </div>
                            <div style="flex:1">
                                ${validatedField('lastName', CommonStrings.lastName, 'text', true, 0, '', 'family-name')}
                            </div>
                        </div>
                        <button type="submit" class="btn-primary" ${this.isLoading ? 'disabled' : ''}>
                            ${this.isLoading ? CommonStrings.loading : CommonStrings.createAccount}
                        </button>
                        ${registrationInformation}
                    </form>
                </div>
                <div class="auth-switch-footer"><span>${CommonStrings.existingAccountPrompt}</span><button type="button" class="btn-link" data-auth-mode="login" ${this.isLoading ? 'disabled' : ''}>${CommonStrings.signIn}</button></div>
            `;
        } else if (this.currentView === 'reset_password') {
            if (this._resetLinkState !== 'valid') {
                const checking = this._resetLinkState === 'checking';
                const unavailable = this._resetLinkState === 'unavailable';
                const message = checking ? CommonStrings.loading
                    : unavailable ? CommonStrings.resetLinkCheckFailed : CommonStrings.resetLinkInvalid;
                return `
                    <h2>${CommonStrings.newPassword}</h2>
                    <p role="${checking ? 'status' : 'alert'}">${message}</p>
                    ${checking ? '' : `<button type="button" class="btn-primary" id="reset-link-action">
                        ${unavailable ? CommonStrings.retry : CommonStrings.sendResetEmail}
                    </button>
                    <button type="button" class="btn-secondary" id="reset-link-sign-in">${CommonStrings.signIn}</button>`}
                `;
            }
            return `
                <h2>${CommonStrings.newPassword}</h2>
                <div style="font-weight: 500; font-size: 18px; text-align: center; margin-bottom: 24px;">
                    ${CommonStrings.createAPassword}
                </div>
                <form id="reset-password-form" novalidate>
                     <!-- Hidden username field to help browser password managers identify the user -->
                     <input type="text" name="username" autocomplete="username" style="display:none;" aria-hidden="true">
                     ${validatedField('newPassword', CommonStrings.newPassword, 'password', true, 8, '', 'new-password')}
                     <button type="submit" class="btn-primary" ${this.isLoading ? 'disabled' : ''}>
                        ${this.isLoading ? CommonStrings.loading : CommonStrings.changePassword}
                    </button>
                </form>
            `;
        } else if (this.currentView === 'forgot') {
            return `
                <h2>${CommonStrings.resetPassword}</h2>
                <p>${CommonStrings.existingAccountRecoveryHelp}</p>
                <form id="forgot-form" novalidate>
                    ${validatedField('email', CommonStrings.email, 'email', true)}
                    <button type="submit" class="btn-primary" ${this.isLoading ? 'disabled' : ''}>
                        ${this.isLoading ? CommonStrings.loading : CommonStrings.sendResetEmail}
                    </button>
                    <p id="reset-request-feedback" role="status" hidden></p>
                    ${this.webmailRecovery ? this._lostKeyOption() : ''}
                    <button type="button" class="btn-secondary" id="btn-back">${CommonStrings.back}</button>
                </form>
            `;
        }
    }

    _lostKeyOption() {
        const text = key => LocalizationService.tr(`AccountSecurity.${key}`);
        return `<button type="button" class="btn-link" id="recover-key" ${this.recoveryEnabled ? '' : 'hidden'}>${text('recoverLostPasskey')}</button>
            ${this.recoveryEnabled ? '' : `<p id="lost-key-support">${text('lostPasskeySupport')}</p>`}`;
    }

    _attachListeners() {
        const attach = (selector, handler, event = 'click') => {
            // Use authContainer to ensure we find elements inside our specific container
            const el = this.authContainer ? this.authContainer.querySelector(selector) : null;
            if (el) {
                // Remove existing listeners to be safe (though usually new elements)
                el.removeEventListener(event, handler);
                el.addEventListener(event, handler);
            } else {
                console.warn(`LoginModal: Could not find element ${selector} to attach listener`);
            }
        };

        this.authContainer.querySelector('#recover-key')?.addEventListener('click', () => {
            if (!this.recoveryEnabled || this.isLoading) return;
            this.recoveryIntent = null;
            if (this._verification?.passkeyRequired) return this._leaveVerification('recover-key');
            this._setView('recover-key');
        });
        this.authContainer.querySelector('#recover-key-form')?.addEventListener('submit', event =>
            submitRecovery(event, this.recoveryIntent));
        this.authContainer.querySelector('#google-start')?.addEventListener('click', () => this._startGoogle());
        this.authContainer.querySelector('#google-restart')?.addEventListener('click', () => this._startGoogle());
        this.authContainer.querySelector('#passkey-start')?.addEventListener('click', () => this._startPasskey());
        this.authContainer.querySelector('#passkey-sign-out')?.addEventListener('click', () => this.modal.close());
        this.authContainer.querySelector('#passkey-password')?.addEventListener('click', () => this._leaveVerification('login'));

        if (this.currentView === 'mfa') {
            const addOptions = (selector, factors, name) => {
                const selection = this.authContainer.querySelector(selector);
                if (!selection) return;
                factors.forEach((factor, index) => {
                    const option = document.createElement('option');
                    option.value = factor.id;
                    option.textContent = CommonStrings.mfaFactorName(factor.friendly_name, `${name} ${index + 1}`);
                    selection.append(option);
                });
            };
            addOptions('#mfa-factor', this._verification?.factors, CommonStrings.mfaAuthenticator);
            addOptions('#webauthn-factor', this._verification?.webauthn, CommonStrings.mfaSecurityKey);
            this.authContainer.querySelector('#mfa-form')?.addEventListener('submit', event => this._advanceMfa(event));
            this.authContainer.querySelector('#webauthn-verify')?.addEventListener('click', () => this._advanceWebAuthn());
        } else if (this.currentView === 'google_proof') {
            const email = this.authContainer.querySelector('#email');
            email.value = this._proofEmail ?? this.googleResult?.email ?? '';
            email.addEventListener('input', () => { this._proofEmail = email.value; });
            attach('#google-proof-form', e => this._advanceGoogle(e, 'prove_existing'), 'submit');
            attach('#link-forgot', () => this._setView('forgot'));
        } else if (this.currentView === 'google_profile') {
            const names = (this.googleResult?.name || '').split(' ');
            this.authContainer.querySelector('#firstName').value = this._profileDraft?.name ?? names.shift() ?? '';
            this.authContainer.querySelector('#lastName').value = this._profileDraft?.surname ?? names.join(' ');
            this.authContainer.querySelector('#google-consent').checked = this._profileDraft?.consent === true;
            this.authContainer.querySelector('#google-profile-email').textContent = this.googleResult?.email || '';
            attach('#google-profile-form', e => this._advanceGoogle(e, 'register'), 'submit');
            attach('#google-link', () => this._setView('google_proof'));
            this.authContainer.querySelector('#google-send-code')?.addEventListener('click', e => this._advanceGoogle(e, 'mailbox_send'));
            this.authContainer.querySelector('#google-verify-code')?.addEventListener('click', e => this._advanceGoogle(e, 'mailbox_verify'));
        }
        this.authContainer.querySelectorAll('[data-auth-mode]').forEach(button => {
            button.addEventListener('click', () => {
                const mode = button.dataset.authMode;
                if (this.isLoading || mode === this.currentView) return;
                this._setView(mode);
                this.authContainer.focus();
            });
        });
        if (this.currentView === 'login') {
            attach('#login-form', this._handleLogin, 'submit');
            attach('#link-forgot', (e) => { e.preventDefault(); this._setView('forgot'); });
            
        } 
        else if (this.currentView === 'register') {
            attach('#register-form', this._handleRegister, 'submit');
        }
        else if (this.currentView === 'forgot') {
            attach('#forgot-form', this._handleReset, 'submit');
            attach('#email', () => {
                this.authContainer.querySelector('#reset-request-feedback').hidden = true;
            }, 'input');
            attach('#btn-back', (e) => { e.preventDefault(); this._setView(this.googleResult?.status === 'needs_account_proof' ? 'google_proof' : 'login'); });
        }
        else if (this.currentView === 'reset_password') {
            if (this._resetLinkState === 'valid') {
                attach('#reset-password-form', this._handleChangePassword, 'submit');
            } else if (this._resetLinkState !== 'checking') {
                attach('#reset-link-sign-in', () => {
                    this._resetToken = null;
                    this._setView('login');
                });
                attach('#reset-link-action', () => {
                    if (this._resetLinkState === 'unavailable') {
                        void this._checkResetLink();
                    } else {
                        this._resetToken = null;
                        this._setView('forgot');
                    }
                });
            }
        }
    }

    _initPasswordToggles() {
        if (!this.authContainer) return;
        this.authContainer.querySelectorAll('.toggle-password').forEach(btn => {
            btn.removeEventListener('click', togglePasswordVisibility);
            btn.addEventListener('click', togglePasswordVisibility);
        });
    }
    

    _setView(view) {
        if (view !== this.currentView) this.emailSuffixConfirmations.clear();
        this.currentView = view;
        this._updateContent();
    }
    
    _setLoading(loading) {
        this.isLoading = loading;
        if (!this.authContainer) return;

        const submitBtn = this.authContainer.querySelector('button[type="submit"]');
        if (submitBtn) {
            submitBtn.disabled = loading;
            submitBtn.textContent = loading ? CommonStrings.loading : this._getSubmitButtonLabel();
        }

        const inputs = this.authContainer.querySelectorAll('input, select, #passkey-start, #passkey-sign-out, #passkey-password, #recover-key, #webauthn-verify, #google-start, [data-auth-mode]');
        inputs.forEach(input => input.disabled = loading);
    }

    _getSubmitButtonLabel() {
        switch (this.currentView) {
            case 'login': return CommonStrings.signIn;
            case 'mfa': return CommonStrings.googleVerifyCode;
            case 'register': return CommonStrings.createAccount;
            case 'forgot': return CommonStrings.sendResetEmail;
            case 'recover-key': return LocalizationService.tr('AccountSecurity.requestKeyEmail');
            case 'reset_password': return CommonStrings.changePassword;
            default: return CommonStrings.signIn;
        }
    }

    /* Validation Logic */
    _validateForm(formId) {
        const form = this.authContainer.querySelector('#' + formId);
        if (!form) return false;
        
        let isValid = true;
        const inputs = form.querySelectorAll('input');
        
        // Reset errors
        form.querySelectorAll('.invalid').forEach(el => el.classList.remove('invalid'));
        if (formId === 'login-form') {
            inputs.forEach(input => {
                input.removeAttribute('aria-invalid');
                input.removeAttribute('aria-describedby');
            });
        }
        form.querySelectorAll('.form-field-error').forEach(el => el.style.display = 'none');
        
        inputs.forEach(input => {
             // Skip optional if logic allows, assuming all here are required for now based on 'required' attr
             if (input.hasAttribute('required') && !input.value.trim()) {
                 let msg = CommonStrings.fieldRequired;
                 if (input.type === 'password') {
                     msg = CommonStrings.passwordRequired || msg;
                 } else if (input.type === 'email') {
                     // For email, we might use "Email is required" if available, or just the generic "Invalid" one if that's what we have
                     msg = CommonStrings.emailRequired || msg;
                 }
                 this._showError(input, msg); 
                 isValid = false;
                 return;
             }
             
             // Email
             if (input.type === 'email' && input.value) {
                 if (!isValidEmail(input.value)) {
                     this._showError(input, CommonStrings.invalidEmail);
                     isValid = false;
                 }
             }
             
             // Password Length
             if (input.type === 'password' && input.hasAttribute('minlength')) {
                 const min = parseInt(input.getAttribute('minlength'));
                 if (input.value.length < min) {
                      this._showError(input, (CommonStrings.passwordLength || "Password too short").replace('6', min));
                      isValid = false;
                 }
             }
        });
        
        return isValid;
    }

    _showError(input, message) {
        input.classList.add('invalid');
        // Find wrapper parent if exists (input-wrapper)
        const wrapper = input.closest('.input-wrapper');
        if (wrapper) wrapper.classList.add('invalid');
        
        const container = input.closest('.form-field-container');
        if (container) {
            const errorDiv = container.querySelector('.form-field-error');
            if (errorDiv) {
                errorDiv.textContent = message;
                errorDiv.style.display = 'block';
                if (this.currentView === 'login') {
                    input.setAttribute('aria-invalid', 'true');
                    input.setAttribute('aria-describedby', errorDiv.id);
                }
            }
        }
    }

    async _handleLogin(e) {
        e.preventDefault();
        if (this.isLoading) return;
        
        if (!this._validateForm('login-form')) {
            this.authContainer.querySelector('#login-form input.invalid')?.focus();
            return;
        }
        
        const emailInput = this.authContainer.querySelector('#email');
        const passwordInput = this.authContainer.querySelector('#password');

        if (!emailInput || !passwordInput) {
            console.error("Login inputs not found");
            return;
        }

        const email = emailInput.value;
        const password = passwordInput.value;

        if (!email || !password) return;

        // Apply logic to match flutter: prefix login email with organization id
        const finalEmail = `${AppConfig.organization}+${email}`;

        this._setLoading(true);
        try {
            const result = await AuthService.login(finalEmail, password);
            if (result?.verification) this._showVerification(result.verification);
            else await this._finishSignIn();
        } catch (err) {
            console.error("Login Error:", err);
            let msg = err.message || CommonStrings.error;
            
            if (msg.includes("Invalid login credentials") || msg.includes("Invalid credentials")) {
                msg = CommonStrings.invalidCredentials;
            }
            
            ToastHelper.showError(msg);
        } finally {
            this._setLoading(false);
        }
    }

    _showVerification(verification) {
        this._verification = verification;
        this.googleError = '';
        if (verification.recovery) {
            this._setView('account_recovery');
            const panel = new AccountRecoveryPanel();
            this.authContainer.append(panel);
            panel.open(verification);
            this.authContainer.focus();
            return;
        }
        this._setView('mfa');
        this.authContainer.querySelector('#passkey-start, #mfa-code, #webauthn-verify')?.focus();
    }

    async showPasskeySignIn(returnPath) {
        const target = passkeySignInDestination(returnPath);
        this._passkeyReturnPath = target;
        this.googleResult = null;
        this.googleError = '';
        this.isLoading = false;
        this._setView('google_completing');
        const enabled = await this._passkeyCapability;
        if (!this.isConnected || this._passkeyReturnPath !== target) return;
        this._setView('mfa');
        if (enabled) await this._startPasskey();
    }

    async _finishSignIn() {
        const returnPath = this._passkeyReturnPath;
        this._passkeyPrompt = null;
        this.modal.close();
        if (AppConfig.standalonePublicWeb && /^\/login\/?$/.test(window.location.pathname)) {
            window.location.replace('/');
            return;
        }
        if (returnPath !== undefined) {
            return this._navigateAfterExternalLogin(returnPath, true);
        }
        // Generic organizer sign-in resumes administration; checkout stays in place.
        if (!AppConfig.standalonePublicWeb && window.location.pathname === '/' && RightsService.canSeeAdmin()) {
            await RouterService.navigateToAdmin();
        } else {
            window.location.reload();
        }
    }

    async _leaveVerification(view) {
        if (this.isLoading) return;
        this._setLoading(true);
        try {
            const pending = this._verification;
            await AuthService.cancelVerification(pending);
            if (!this.isConnected || this._verification !== pending) return;
            this._verification = null;
            this._setView(view);
        } catch {
            ToastHelper.showError(CommonStrings.error);
        } finally {
            this._setLoading(false);
        }
    }

    async _startPasskey() {
        if (this.isLoading) return;
        await this._runCredentialPrompt(async signal => {
            if (this._verification?.passkeyEnrollmentRequired) {
                this._showVerification(await AuthService.enrollRequiredPasskey(this._verification, signal));
                return;
            }
            const result = await AuthService.loginWithPasskey(signal, this._verification);
            if (result?.verification) this._showVerification(result.verification);
            else {
                this._verification = null;
                await this._finishSignIn();
            }
        });
    }

    async _advanceWebAuthn() {
        if (this.isLoading) return;
        const google = this.googleResult;
        if (!this._verification && google?.mfaMethod === 'webauthn') {
            let result;
            await this._runCredentialPrompt(async signal => {
                const assertion = await PasskeyService.assertion(google.webAuthnOptions, signal);
                signal.throwIfAborted();
                if (this.googleResult !== google) return;
                result = await GoogleAuthService.advance('mfa_verify', { mfaAssertion: assertion }, signal);
            });
            if (result && this.isConnected) this.showGoogleResult(result);
            return;
        }
        if (!this._verification?.webauthn?.length) return;
        const verification = this._verification;
        const factor = this.authContainer.querySelector('#webauthn-factor')?.value || verification.webauthn[0].id;
        await this._runCredentialPrompt(async signal => {
            const pending = await AuthService.verifyWebAuthn(verification, factor, signal);
            if (pending) return this._showVerification(pending);
            this._verification = null;
            await this._finishSignIn();
        });
    }

    async _runCredentialPrompt(run) {
        const controller = new AbortController();
        this._passkeyPrompt = controller;
        this._setLoading(true);
        const feedback = this.authContainer?.querySelector('.passkey-feedback');
        if (feedback) feedback.textContent = '';
        try {
            await run(controller.signal);
        } catch (error) {
            if (controller.signal.aborted || !this.isConnected) return;
            if (error.message === 'invalid_session' && this._passkeyReturnPath === undefined) {
                this._verification = null;
                this._setView('login');
            }
            const message = error.message === 'registration_proof_required'
                ? LocalizationService.tr('AccountSecurity.passkeyEnrollmentHint') : error.name === 'NotAllowedError'
                ? CommonStrings.passkeyCancelled
                : ['passkey_verification_failed', 'passkey_account_mismatch'].includes(error.message)
                    ? CommonStrings.passkeyRetry : CommonStrings.passkeyFailed;
            if (feedback?.isConnected) feedback.textContent = message;
            else ToastHelper.showError(message);
        } finally {
            this._passkeyPrompt = null;
            this._setLoading(false);
            if (this.isConnected && ['login', 'mfa'].includes(this.currentView)) {
                this.authContainer.querySelector('#passkey-start, #mfa-code, #webauthn-verify')?.focus();
            }
        }
    }

    async _advanceMfa(event) {
        if (!this._verification) return this._advanceGoogle(event, 'mfa_verify');
        event.preventDefault();
        if (this.isLoading) return;
        const verification = this._verification;
        const input = this.authContainer.querySelector('#mfa-code');
        if (!input?.reportValidity()) return;
        const factorId = this.authContainer.querySelector('#mfa-factor')?.value || verification.factors[0].id;
        this._setLoading(true);
        try {
            const pending = await AuthService.verifyLogin(verification, factorId, input.value);
            if (pending) return this._showVerification(pending);
            this._verification = null;
            await this._finishSignIn();
        } catch (error) {
            if (error.message === 'invalid_session') {
                this._verification = null;
                this._setView('login');
            }
            ToastHelper.showError(CommonStrings.googleError);
        } finally {
            this._setLoading(false);
        }
    }

    _googleErrorText() {
        if (this.googleError === 'provider_cancelled') return CommonStrings.googleCancelled;
        if (this.googleError === 'attempt_expired') return CommonStrings.googleExpired;
        if (this.googleError === 'passkey_enrollment_required') return LocalizationService.tr('AccountSecurity.passkeyEnrollmentHint');
        if (this.googleError === 'account_proof_failed') return CommonStrings.googleProofError;
        return CommonStrings.googleError;
    }

    async _startGoogle() {
        if (this.isLoading) return;
        // Full redirect must not silently discard an in-progress checkout/form.
        const otherForms = [...document.querySelectorAll('form')].filter(form => !this.authContainer.contains(form));
        if (otherForms.some(form => [...form.elements].some(el => el.value && el.type !== 'hidden')) && !window.confirm(CommonStrings.googleLeaveDraft)) return;
        this._proofEmail = null;
        this.isLoading = true; this.googleError = ''; this._updateContent();
        try { await GoogleAuthService.start(); }
        catch (error) { this.googleError = error.message; this.isLoading = false; this._updateContent(); }
    }

    showGoogleResult(result) {
        this.googleResult = result;
        this.googleError = '';
        this.isLoading = false;
        if (result.status === 'needs_passkey_enrollment') {
            this._passkeyReturnPath = passkeySignInDestination(result.returnPath);
            this.googleResult = null;
            this.googleError = 'passkey_enrollment_required';
            this._setView('login');
            this.authContainer.querySelector('#email')?.focus();
            return;
        }
        if (result.status === 'needs_passkey') {
            void this.showPasskeySignIn(result.returnPath);
            return;
        }
        if (result.status === 'authenticated' || result.status === 'unlinked') {
            void this._navigateAfterExternalLogin(result.returnPath || '/', result.status === 'authenticated');
            return;
        }
        this._setView(result.status === 'needs_mfa' ? 'mfa' : result.status === 'needs_profile' ? 'google_profile' : 'google_proof');
        this.authContainer.querySelector('input,button')?.focus();
    }

    _navigateAfterExternalLogin(target, authenticated) {
        if (authenticated && target === '/' && RightsService.canSeeAdmin()) {
            return RouterService.navigateToAdmin();
        }
        window.location.replace(target);
    }

    async _advanceGoogle(event, operation) {
        event.preventDefault();
        if (this.isLoading) return;
        const value = id => this.authContainer.querySelector(`#${id}`)?.value || '';
        const payload = operation === 'prove_existing' ? { email: value('email'), password: value('password'), supportsWebAuthn: PasskeyService.credentialSupport() }
            : operation === 'register' ? { profile: { name: value('firstName'), surname: value('lastName') }, consent: this.authContainer.querySelector('#google-consent').checked }
            : operation === 'mfa_verify' ? { mfaCode: value('mfa-code') } : { mailboxCode: value('mailbox-code') };
        if (this.currentView === 'google_profile') this._profileDraft = { name: value('firstName'), surname: value('lastName'), consent: this.authContainer.querySelector('#google-consent').checked };
        if (operation === 'prove_existing' && !this._validateForm('google-proof-form')) return;
        if (operation === 'register' && (!this._validateForm('google-profile-form') || !payload.consent)) return;
        this.isLoading = true;
        this.authContainer.setAttribute('aria-busy', 'true');
        this.authContainer.querySelectorAll('button').forEach(button => { button.disabled = true; });
        try { this.showGoogleResult(await GoogleAuthService.advance(operation, payload)); }
        catch (error) {
            this.googleError = error.message;
            this.isLoading = false;
            this._updateContent();
        }
    }

    async _handleRegister(e) {
        e.preventDefault();
        
        if (this.isLoading || !this._validateForm('register-form')) return;
        if (!EmailSuffixConfirmation.validate(this.authContainer.querySelector('#register-form'), this.emailSuffixConfirmations, undefined, registrationEmailSyntax)) return;
        
        const firstNameInput = this.authContainer.querySelector('#firstName');
        const lastNameInput = this.authContainer.querySelector('#lastName');
        const emailInput = this.authContainer.querySelector('#email');

        const firstName = firstNameInput ? firstNameInput.value : '';
        const lastName = lastNameInput ? lastNameInput.value : '';
        const email = emailInput ? emailInput.value : '';

        this._setLoading(true);
        try {
            // Match Flutter's logic: Flat structure with 'name' and 'surname'
            const data = {
                email,
                name: firstName,
                surname: lastName,
                // Add language if available
                lang: LocalizationService.currentLocale
            };
            await AuthService.register(data);
            this._stickyToast = ToastHelper.showSuccess(`${CommonStrings.checkEmail} ${email}`, 0); // 0 = sticky/persistent
            this._setView('login');
        } catch (err) {
            console.error("Register Error:", err);
            let msg = err.message || CommonStrings.error;
            
            // Try to match specific backend errors to localized strings
            if (err.code === 409 || msg.includes("already in use") || msg.includes("already registered")) {
                msg = CommonStrings.emailInUse.replace("{email}", email);
            } else if (msg.includes("Registration failed")) {
                msg = CommonStrings.registrationFailed;
            }
            
            ToastHelper.showError(msg);
        } finally {
            this._setLoading(false);
        }
    }

    async _handleReset(e) {
        e.preventDefault();
        if (this.isLoading || !this._validateForm('forgot-form')) return;

        const form = e.currentTarget;
        const email = form.querySelector('#email').value.trim();
        const feedback = form.querySelector('#reset-request-feedback');
        feedback.hidden = true;

        this._setLoading(true);
        try {
            await AuthService.resetPasswordForEmail(email);
            if (form.isConnected) {
                feedback.textContent = CommonStrings.passwordResetRequestAccepted;
                feedback.hidden = false;
            }
        } catch {
            ToastHelper.showError(CommonStrings.unexpectedError);
        } finally {
            this._setLoading(false);
        }
    }

    async _handleChangePassword(e) {
        e.preventDefault();
        if (this.isLoading || this._resetLinkState !== 'valid'
            || !this._validateForm('reset-password-form')) return;

        const token = this._resetToken;
        const password = this.authContainer.querySelector('#newPassword').value;
        this._setLoading(true);
        try {
            const result = await AuthService.changePassword(token, password);
            if (this._resetToken !== token || !this.isConnected) return;

            if (result.code === 403 || result.code === 404) {
                this._resetLinkState = 'invalid';
                this._updateContent();
                return;
            }
            if (result.code !== 200 || !result.email) {
                ToastHelper.showError(CommonStrings.error);
                return;
            }

            // The token is spent even if the follow-up sign-in fails.
            this._resetToken = null;
            this._setView('login');
            try {
                const login = await AuthService.login(`${AppConfig.organization}+${result.email}`, password);
                if (login?.verification) {
                    this._showVerification(login.verification);
                    return;
                }
            } catch {
                ToastHelper.showSuccess(CommonStrings.passwordChangedSignInRequired);
                return;
            }
            ToastHelper.showSuccess(CommonStrings.passwordChanged);
            this.modal.close();
            RouterService.openExternalUrl('/', { inCurrentWindow: true });
        } catch {
            ToastHelper.showError(CommonStrings.error);
        } finally {
            this._setLoading(false);
        }
    }

}

customElements.define('login-modal', LoginModal);
