
import { test, describe, it, before, beforeEach, after, afterEach } from 'node:test';
import assert from 'node:assert';
import { JSDOM, VirtualConsole } from 'jsdom';


describe('LoginModal Conditional Registration', () => {
    let LoginModal;
    let RightsService;
    let CommonStrings;

    before(async () => {
        console.log('DEBUG: Setup JSDOM...');
        const virtualConsole = new VirtualConsole();
        
        const dom = new JSDOM('<!DOCTYPE html><html><body></body></html>', {
            url: 'http://localhost/',
            // pretendToBeVisual: true // CAUSES HANGS via requestAnimationFrame
        });
        global.window = dom.window;
        global.document = dom.window.document;
        global.HTMLElement = dom.window.HTMLElement;
        global.customElements = dom.window.customElements;
        global.Event = dom.window.Event;
        
        // Polyfill rAF to prevent crash but avoid indefinite loop
        global.requestAnimationFrame = (cb) => setTimeout(cb, 0);
        global.cancelAnimationFrame = (id) => clearTimeout(id);

        process.on('uncaughtException', (err) => {
            console.error('UNCAUGHT EXCEPTION:', err);
        });
        process.on('unhandledRejection', (reason) => {
            console.error('UNHANDLED REJECTION:', reason);
        });
        
        
        console.log('DEBUG: Importing CommonStrings...');
        const commonStringsModule = await import('../../src/components/shared/common_strings.js');
        CommonStrings = commonStringsModule.CommonStrings;

        console.log('DEBUG: Importing RightsService...');
        const rightsModule = await import('../../src/services/rights_service.js');
        RightsService = rightsModule.RightsService;
        
        console.log('DEBUG: Importing LoginModal...');
        try {
            const module = await import('../../src/components/users/login_modal.js');
            LoginModal = module.LoginModal;
            console.log('DEBUG: LoginModal Imported');
        } catch (e) {
            console.error('DEBUG: Failed to import LoginModal', e);
        }

        if (!customElements.get('app-modal')) {
             console.log('DEBUG: Defining app-modal mock');
            class AppModal extends HTMLElement {
                connectedCallback() {}
                open() {}
                close() {}
            }
            customElements.define('app-modal', AppModal);
        }
    });

    beforeEach(() => {
        console.log('DEBUG: beforeEach');
        RightsService._context = null;
        document.body.innerHTML = '';
    });

    afterEach(() => {
        // Cleanup DOM
        document.body.innerHTML = '';
    });

    after(() => {
        if (global.window) global.window.close();
    });

    it('should SHOW registration link when IS_REGISTRATION_ENABLED is true', async () => {
        try {
            console.log('DEBUG: Test 1 Start');
            // Mock Context
            RightsService._context = {
                organization: { IS_REGISTRATION_ENABLED: true }
            };

            const modal = new LoginModal();
            document.body.appendChild(modal);
            if (!modal.authContainer) modal._render();

            console.log('DEBUG: Test 1 Rendered');
            const html = modal.authContainer.innerHTML;
            console.log('DEBUG: Test 1 HTML Length:', html.length);
            
            assert.match(html, /id="link-register"/, 'Registration link should be visible');
            assert.match(html, /FeatureUser.createAccount/, 'Link text should be present');
            console.log('DEBUG: Test 1 Passed');
        } catch (e) {
            console.error('DEBUG: Test 1 FAILED', e);
            throw e;
        }
    });

    for (const managed of [false, true]) {
        it(`opens one general webmail recovery form with managed recovery ${managed ? 'available' : 'offline'}`, async t => {
            const { AppConfig } = await import('../../src/app_config.js');
            const { SupabaseService } = await import('../../src/services/supabase_service.js');
            const { takeRecoveryIntent } = await import('../../src/components/users/passkey_recovery.js');
            const { GoogleAuthService } = await import('../../src/services/google_auth_service.js');
            t.mock.method(GoogleAuthService, 'capability', async () => false);
            const previous = AppConfig.organization;
            AppConfig.organization = 8;
            t.after(() => {
                AppConfig.organization = previous;
                window.history.replaceState(null, '', '/');
            });
            const calls = [];
            t.mock.method(SupabaseService, 'getGuestClient', () => ({
                rpc: async (name, args) => {
                    calls.push([name, args]);
                    if (!managed) throw new Error('managed recovery unavailable');
                    return { data: window.location.origin };
                },
            }));
            t.mock.method(SupabaseService, 'getClient', () => ({
                functions: { invoke: async (name, args) => { calls.push([name, args]); return { data: {} }; } },
            }));
            window.history.replaceState(null, '', '/login#recover-access');
            const modal = new LoginModal();
            modal.recoveryIntent = takeRecoveryIntent();
            assert.equal(window.location.hash, '');
            document.body.append(modal);
            const form = modal.authContainer.querySelector('#forgot-form');
            form.querySelector('#email').value = 'member@example.test';
            await new Promise(resolve => setImmediate(resolve));
            assert.equal(form.querySelector('#recover-key'), null);
            assert.equal(modal.authContainer.querySelector('h2').textContent, 'AccountSecurity.recoverKey');
            assert.equal(calls.length, 1);
            form.requestSubmit();
            await new Promise(resolve => setImmediate(resolve));
            assert.deepEqual(calls, [
                ['passkey_recovery_origin_v1', { p_organization: 8 }],
                ['send-reset-password-link', { body: { email: 'member@example.test', organization: 8 } }],
            ]);
            assert.equal(form.querySelector('[role=status]').textContent, 'AccountSecurity.requestSent');

        });
    }

    it('handles a lost-key request reached from passkey verification without a public account lookup', async t => {
        const { AppConfig } = await import('../../src/app_config.js');
        const { SupabaseService } = await import('../../src/services/supabase_service.js');
        const { recoveryForm, submitRecovery } = await import('../../src/components/users/passkey_recovery.js');
        const previous = AppConfig.organization;
        AppConfig.organization = 8;
        t.after(() => { AppConfig.organization = previous; });
        const invoke = t.mock.fn(async () => ({ data: { accepted: true } }));
        t.mock.method(SupabaseService, 'getClient', () => ({ functions: { invoke } }));
        t.mock.method(SupabaseService, 'getGuestClient', () => assert.fail('no public account lookup'));
        document.body.innerHTML = recoveryForm('recover-key');
        const form = document.querySelector('#recover-key-form');
        form.elements.email.value = 'member@example.test';
        await submitRecovery({ preventDefault() {}, currentTarget: form }, { action: 'recover-key' });
        assert.deepEqual(invoke.mock.calls.map(call => call.arguments), [[
            'send-reset-password-link',
            { body: { email: 'member@example.test', organization: 8, recovery: 'lost_passkey' } },
        ]]);
        assert.equal(form.querySelector('[role=status]').textContent, 'AccountSecurity.requestSent');
    });

    it('keeps recovery off by default and requires explicit email confirmation', async t => {
        const { SupabaseService } = await import('../../src/services/supabase_service.js');
        const { takeRecoveryIntent } = await import('../../src/components/users/passkey_recovery.js');
        const calls = [];
        t.mock.method(SupabaseService, 'getGuestClient', () => ({
            rpc: async (name, args) => {
                calls.push([name, args]);
                return { data: name === 'passkey_recovery_origin_v1' ? window.location.origin : true };
            },
        }));
        const token = 'a'.repeat(43);
        window.history.replaceState(null, '', '/login#confirm-key=' + token);
        t.after(() => window.history.replaceState(null, '', '/'));
        const modal = new LoginModal();
        assert.doesNotMatch(modal._getContent(), /id="recover-key"/);
        modal.recoveryIntent = takeRecoveryIntent();
        assert.equal(window.location.hash, '');
        assert.equal(takeRecoveryIntent(), null);
        document.body.append(modal);
        await new Promise(resolve => setTimeout(resolve, 0));
        assert.deepEqual(calls.map(([name]) => name), ['passkey_recovery_origin_v1']);
        const form = modal.authContainer.querySelector('#recover-key-form');
        assert.ok(form);
        assert.equal(form.innerHTML.includes(token), false);
        form.requestSubmit();
        form.requestSubmit();
        assert.equal(calls.length, 2);
        assert.equal(calls[1][0], 'confirm_passkey_recovery_v1');
        assert.equal(calls[1][1].p_token, token);
    });

    for (const factor_type of ['totp', 'webauthn']) {
        it(`requires the existing ${factor_type} before registering a recovered key`, async t => {
            const { recoveryForm, submitRecovery } = await import('../../src/components/users/passkey_recovery.js');
            const { PasskeyService } = await import('../../src/services/passkey_service.js');
            const intent = { action: 'replace-key', token: 'mail-link' };
            const calls = [];
            t.mock.method(PasskeyService, 'supportsRegistration', () => true);
            t.mock.method(PasskeyService, 'creation', async () => ({ id: 'new-key' }));
            t.mock.method(PasskeyService, 'assertion', async () => ({ id: 'verified-key' }));
            t.mock.method(PasskeyService, 'registrationReceipt', async (method, settings, code) => {
                calls.push([method, settings.token, code]);
                return 'receipt';
            });
            t.mock.method(PasskeyService, 'request', async (path, body, settings) => {
                calls.push([path, settings?.token, body]);
                if (path.endsWith('/recover')) return { token: 'held', recoveryCode: 'single-use' };
                if (path === 'user') return { factors: [
                    { id: 'unverified', factor_type, status: 'unverified' },
                    { id: 'existing', factor_type, status: 'verified' },
                ] };
                if (path.endsWith('/challenge')) return { id: 'challenge',
                    webauthn: { type: 'request', credential_options: { publicKey: {} } } };
                if (path === 'factors/existing/verify') return { access_token: 'upgraded', refresh_token: 'discard' };
                if (path.endsWith('/options')) return { options: {}, challenge_id: 'registration' };
                return {};
            });
            document.body.innerHTML = recoveryForm(intent.action);
            const form = document.querySelector('#recover-key-form');
            const submit = () => submitRecovery({ preventDefault() {}, currentTarget: form }, intent);
            await submit();
            assert.equal(calls.length, 2);
            assert.equal(form.elements.factor.options.length, 1);
            assert.equal(form.elements.otp.disabled, factor_type === 'webauthn');
            if (factor_type === 'totp') form.elements.otp.value = '012345';
            await submit();
            assert.deepEqual(calls[2], ['factors/existing/challenge', 'held', {}]);
            assert.deepEqual(calls[3], ['factors/existing/verify', 'held', {
                challenge_id: 'challenge',
                ...(factor_type === 'totp' ? { code: '012345' }
                    : { webauthn: { type: 'request', credential_response: { id: 'verified-key' } } }),
            }]);
            assert.deepEqual(calls[4], ['passkey', 'upgraded', 'single-use']);
            assert.equal(calls.at(-1)[2].recovery, true);
            assert.equal(form.querySelector('a').getAttribute('href'), '/login');
            assert.doesNotMatch(form.innerHTML, /single-use|upgraded|mail-link|discard/);
        });
    }

    it('gives supported passkey sign-in priority and keeps password sign-in available', () => {
        const modal = new LoginModal();
        const container = document.createElement('div');
        container.innerHTML = modal._getContent();
        assert.equal(container.querySelector('#passkey-start'), null);
        assert.ok(container.querySelector('#login-form .btn-primary[type="submit"]'));

        modal.passkeyEnabled = true;
        container.innerHTML = modal._getContent();
        const preferred = container.querySelector('#passkey-start.btn-primary');
        const password = container.querySelector('#login-form');
        assert.ok(preferred);
        assert.ok(preferred.compareDocumentPosition(password) & window.Node.DOCUMENT_POSITION_FOLLOWING);
        assert.ok(password.querySelector('.btn-secondary[type="submit"]'));
    });

    it('opens registration directly and switches both ways inside the same modal', async () => {
        RightsService._context = { organization: { IS_REGISTRATION_ENABLED: true } };
        const { LocalizationService } = await import('../../src/services/localization_service.js');
        LocalizationService.translations = { FeatureUser: {
            signupLegalNotice: 'By clicking {button}, you agree to {terms} and acknowledge {privacy}.',
            signupTerms: 'terms of use', signupPrivacy: 'privacy policy',
        } };
        const modal = new LoginModal();
        modal.currentView = 'register';
        modal.googleEnabled = true;
        document.body.appendChild(modal);
        const dialog = modal.modal;

        assert.ok(modal.authContainer.querySelector('#register-form'));
        assert.ok(modal.authContainer.querySelector('#google-start'));
        const legalInfo = modal.authContainer.querySelector('.auth-registration-info');
        assert.doesNotMatch(legalInfo.textContent, /Michael Bujnovský/);
        assert.match(legalInfo.textContent, /agree to terms of use and acknowledge privacy policy/);
        assert.equal(legalInfo.previousElementSibling.type, 'submit');
        assert.deepEqual([...legalInfo.querySelectorAll('a')].map(link => link.href), [
            'https://vstupenky.online/terms/',
            'https://vstupenky.online/privacy/',
        ]);
        for (const link of legalInfo.querySelectorAll('a')) {
            assert.equal(link.target, '_blank');
            assert.equal(link.rel, 'noopener noreferrer');
        }
        for (const [id, autocomplete] of [
            ['email', 'email'], ['firstName', 'given-name'], ['lastName', 'family-name'],
        ]) {
            const input = modal.authContainer.querySelector(`#${id}`);
            assert.equal(input.autocomplete, autocomplete);
            assert.ok(input.placeholder);
        }
        modal.authContainer.querySelector('[data-auth-mode="login"]').click();
        assert.ok(modal.authContainer.querySelector('#login-form'));
        assert.ok(modal.authContainer.querySelector('#google-start'));
        modal.authContainer.querySelector('[data-auth-mode="register"]').click();
        assert.ok(modal.authContainer.querySelector('#register-form'));
        assert.equal(modal.modal, dialog);
        assert.equal(document.activeElement, modal.authContainer);
    });

    it('keeps both mode controls outside the scrolling form and locks them during authentication', () => {
        const modal = new LoginModal();
        document.body.appendChild(modal);
        const container = modal.authContainer;
        const active = () => container.querySelector('.auth-modes [aria-pressed="true"]');
        const footer = () => container.querySelector('.auth-switch-footer button');

        assert.ok(modal.modal.classList.contains('account-entry'));
        assert.ok(container.querySelector(':scope > .auth-header .modal-close-btn'));
        assert.ok(container.querySelector(':scope > .auth-modes + .auth-body > #login-form'));
        assert.ok(container.querySelector(':scope > .auth-body + .auth-switch-footer #link-register'));
        assert.equal(active().dataset.authMode, 'login');
        active().focus();
        modal._updateContent(true);
        assert.equal(document.activeElement, active());
        footer().focus();
        modal._updateContent(true);
        assert.equal(document.activeElement, footer());
        modal._setLoading(true);
        assert.equal(container.querySelectorAll('[data-auth-mode]:disabled').length, 3);
        footer().click();
        assert.equal(modal.currentView, 'login');
        modal._setLoading(false);
        footer().click();
        assert.equal(active().dataset.authMode, 'register');
        assert.ok(container.querySelector(':scope > .auth-body > #register-form'));
        footer().click();
        assert.equal(active().dataset.authMode, 'login');
        container.querySelector('#link-forgot').click();
        assert.equal(container.querySelector('.auth-modes, .auth-switch-footer'), null);
        assert.equal(modal.modal.classList.contains('account-entry'), false);
    });

    it('keeps native login labels and links invalid fields to their errors', async () => {
        const modal = new LoginModal();
        document.body.appendChild(modal);
        const form = modal.authContainer.querySelector('#login-form');
        const email = form.querySelector('#email');
        const password = form.querySelector('#password');
        for (const [input, autocomplete] of [[email, 'username'], [password, 'current-password']]) {
            assert.equal(input.labels.length, 1);
            assert.ok(input.labels[0].textContent);
            assert.equal(input.placeholder.trim(), '');
            assert.equal(input.autocomplete, autocomplete);
            assert.ok(input.required);
        }
        await modal._handleLogin({ preventDefault() {} });
        assert.equal(document.activeElement, email);
        for (const input of [email, password]) {
            assert.equal(input.getAttribute('aria-invalid'), 'true');
            assert.equal(input.getAttribute('aria-describedby'), input.id + '-error');
        }
        email.value = 'jan@example.com';
        password.value = 'example';
        assert.ok(modal._validateForm('login-form'));
        assert.equal(form.querySelector('[aria-invalid], [aria-describedby]'), null);
        form.querySelector('.toggle-password').click();
        assert.equal(password.type, 'text');
        assert.equal(password.labels.length, 1);
    });

    it('shows tenant legal links below registration submit in every supported locale', async () => {
        const { LocalizationService } = await import('../../src/services/localization_service.js');
        const { AppConfig } = await import('../../src/app_config.js');
        const { readFile } = await import('node:fs/promises');
        RightsService._context = { organization: { IS_REGISTRATION_ENABLED: true } };
        const previous = LocalizationService.translations;
        try {
            for (const locale of ['cs', 'en', 'uk']) {
                LocalizationService.translations = JSON.parse(await readFile(new URL(`../../public/assets/translations/${locale}.json`, import.meta.url), 'utf8'));
                const modal = new LoginModal();
                modal.currentView = 'register';
                const rendered = document.createElement('div');
                rendered.innerHTML = modal._getContent();
                const form = rendered.querySelector('#register-form');
                const notice = form.querySelector('.auth-registration-info');
                assert.equal(form.querySelector('button[type="submit"]').nextElementSibling, notice);
                assert.deepEqual([...notice.querySelectorAll('a')].map(a => a.getAttribute('href')), [AppConfig.termsUrl, AppConfig.privacyUrl]);
                assert.ok(!notice.textContent.includes('FeatureUser.'));
                modal.remove();
            }
        } finally { LocalizationService.translations = previous; }
    });

    it('prefills Google proof email and preserves manual edits across retry rendering', () => {
        const modal = new LoginModal();
        modal._render();
        modal.showGoogleResult({status: 'needs_account_proof', email: 'provider@example.com'});
        let email = modal.authContainer.querySelector('#email');
        assert.equal(email.value, 'provider@example.com');
        email.value = 'existing@example.com';
        email.dispatchEvent(new Event('input'));
        modal.googleError = 'account_proof_failed';
        modal._updateContent();
        email = modal.authContainer.querySelector('#email');
        assert.equal(email.value, 'existing@example.com');
    });

    it('should HIDE registration link when IS_REGISTRATION_ENABLED is false', () => {
        // Mock Context
        RightsService._context = {
            organization: { IS_REGISTRATION_ENABLED: false }
        };

        const modal = new LoginModal();
        document.body.appendChild(modal);
        if (!modal.authContainer) modal._render();

        const html = modal.authContainer.innerHTML;
        assert.equal(modal.authContainer.querySelector('.auth-modes, .auth-switch-footer'), null);
        assert.doesNotMatch(html, /id="link-register"/, 'Registration link should be HIDDEN');
        assert.doesNotMatch(html, /<span>\|<\/span>/, 'Separator should be HIDDEN');
    });

    it('should SHOW registration link by DEFAULT (backwards compatibility)', () => {
        // Mock Context empty or missing flag
        RightsService._context = {
            organization: {} // Missing flag
        };

        const modal = new LoginModal();
        document.body.appendChild(modal);
        if (!modal.authContainer) modal._render();

        const html = modal.authContainer.innerHTML;
        assert.match(html, /id="link-register"/, 'Registration link should be visible by default');
    });    it('registration confirms only this address, survives rerender, revokes on edits and never auto-submits', async (t) => {
        const { AuthService } = await import('../../src/services/auth_service.js');
        const { ToastHelper } = await import('../../src/components/ui/toast.js');
        let requests = 0;
        t.mock.method(AuthService, 'register', async () => { requests++; });
        t.mock.method(ToastHelper, 'showSuccess', () => null);
        const modal = new LoginModal(); modal._render(); modal._setView('register');
        document.body.appendChild(modal.authContainer);
        const value = (id, text) => { const input = modal.authContainer.querySelector('#' + id); input.value = text; input.dispatchEvent(new Event('input', { bubbles: true })); };
        value('email', 'a@example.czz'); value('firstName', 'A'); value('lastName', 'B');
        await modal._handleRegister({ preventDefault() {} });
        assert.equal(requests, 0);
        let warning = modal.authContainer.querySelector('[data-email-suffix-warning]');
        assert.equal(warning.hidden, false);
        warning.querySelector('button').click();
        assert.equal(requests, 0);
        modal._updateContent(true);
        assert.equal(modal.authContainer.querySelector('[data-email-suffix-warning]').hidden, true);
        value('email', 'b@example.czz');
        await modal._handleRegister({ preventDefault() {} });
        assert.equal(requests, 0);
        modal.authContainer.querySelector('[data-email-suffix-warning] button').click();
        await modal._handleRegister({ preventDefault() {} });
        assert.equal(requests, 1);
        modal._setView('register');
        value('email', 'b@example.czz'); value('firstName', 'A'); value('lastName', 'B');
        await modal._handleRegister({ preventDefault() {} });
        assert.equal(requests, 1, 'new registration session needs confirmation again');
        value('email', 'a@example.рф');
        await modal._handleRegister({ preventDefault() {} });
        assert.equal(requests, 1);
        assert.equal(modal.authContainer.querySelector('[data-email-suffix-warning]').hidden, true,
            'unsupported address syntax cannot be overridden as a suffix warning');
        value('email', 'a@example.xn--p1ai');
        await modal._handleRegister({ preventDefault() {} });
        assert.equal(requests, 2, 'punycode domain is accepted');
    });

    it('login, reset and Google proof accept unknown suffixes without confirmation', async (t) => {
        const { AuthService } = await import('../../src/services/auth_service.js');
        const { GoogleAuthService } = await import('../../src/services/google_auth_service.js');
        const { ToastHelper } = await import('../../src/components/ui/toast.js');
        let login = 0, reset = 0, proof = 0;
        t.mock.method(AuthService, 'login', async () => { login++; });
        t.mock.method(AuthService, 'resetPasswordForEmail', async () => { reset++; });
        t.mock.method(GoogleAuthService, 'advance', async () => { proof++; return { status: 'needs_account_proof' }; });
        t.mock.method(ToastHelper, 'showSuccess', () => null);
        const modal = new LoginModal(); modal._render();
        modal.modal.close = () => {};
        const fill = () => { modal.authContainer.querySelector('#email').value = 'a@example.czz'; const password = modal.authContainer.querySelector('#password'); if (password) password.value = 'password123'; };
        fill(); await modal._handleLogin({ preventDefault() {} });
        modal._setView('forgot'); fill(); await modal._handleReset({ preventDefault() {}, currentTarget: modal.authContainer.querySelector('#forgot-form') });
        modal.showGoogleResult({ status: 'needs_account_proof' }); fill();
        await modal._advanceGoogle({ preventDefault() {} }, 'prove_existing');
        assert.equal(login, 1); assert.equal(reset, 1); assert.equal(proof, 1);
        assert.equal(modal.authContainer.querySelector('[data-email-suffix-warning]'), null);
    });

    it('lets a visitor correct the email after a neutral recovery confirmation', async t => {
        const { AuthService } = await import('../../src/services/auth_service.js');
        const request = t.mock.method(AuthService, 'resetPasswordForEmail', async () => ({ accepted: true }));
        const modal = new LoginModal();
        document.body.append(modal);
        modal._setView('forgot');
        const form = modal.authContainer.querySelector('#forgot-form');
        const email = form.querySelector('#email');
        const feedback = form.querySelector('[role=status]');
        email.value = 'first@example.test';
        form.dispatchEvent(new Event('submit', { cancelable: true }));
        await new Promise(resolve => setImmediate(resolve));
        assert.equal(feedback.textContent, 'AccountSecurity.requestSent');
        assert.equal(feedback.hidden, false);
        assert.equal(form.querySelector('button[type=submit]').disabled, false);
        email.value = 'corrected@example.test';
        email.dispatchEvent(new Event('input'));
        assert.equal(feedback.hidden, true);
        form.dispatchEvent(new Event('submit', { cancelable: true }));
        await new Promise(resolve => setImmediate(resolve));
        assert.deepEqual(request.mock.calls.map(call => call.arguments[0]), [
            'first@example.test', 'corrected@example.test',
        ]);
    });

    it('submits the password manager value from the native recovery form', async t => {
        const { AuthService } = await import('../../src/services/auth_service.js');
        const { RouterService } = await import('../../src/services/router_service.js');
        const { GoogleAuthService } = await import('../../src/services/google_auth_service.js');
        t.mock.method(GoogleAuthService, 'cancel', () => {});
        const token = '00000000-0000-4000-8000-000000000002';
        t.mock.method(AuthService, 'checkPasswordResetLink', async () => true);
        const change = t.mock.method(AuthService, 'changePassword', async () => ({ code: 200, email: 'account@example.test' }));
        t.mock.method(AuthService, 'login', async () => ({}));
        const { ToastHelper } = await import('../../src/components/ui/toast.js');
        t.mock.method(ToastHelper, 'showSuccess', () => null);
        const navigate = t.mock.method(RouterService, 'openExternalUrl', () => {});
        const modal = new LoginModal();
        document.body.append(modal);
        modal.resetToken = token;
        await new Promise(resolve => setImmediate(resolve));

        const form = modal.authContainer.querySelector('#reset-password-form');
        const password = form.querySelector('input[type="password"][autocomplete="new-password"]');
        assert.equal(password.form, form);
        password.value = 'Synthetic-password-123!';
        form.dispatchEvent(new Event('submit', { cancelable: true }));
        await new Promise(resolve => setImmediate(resolve));

        assert.deepEqual(change.mock.calls.map(call => call.arguments), [[token, 'Synthetic-password-123!']]);
        assert.deepEqual(navigate.mock.calls.map(call => call.arguments), [['/', { inCurrentWindow: true }]]);
    });

    for (const decision of ['passkey_enrollment_required', 'passkey_required', 'mfa_required']) {
        it(`keeps ${decision} enforced after consuming a password reset`, async t => {
            const { AppConfig } = await import('../../src/app_config.js');
            const { SupabaseService } = await import('../../src/services/supabase_service.js');
            const { PasskeyService } = await import('../../src/services/passkey_service.js');
            const { GoogleAuthService } = await import('../../src/services/google_auth_service.js');
            const { RouterService } = await import('../../src/services/router_service.js');
            const previous = AppConfig.organization;
            AppConfig.organization = 8;
            t.after(() => { AppConfig.organization = previous; });
            t.mock.method(GoogleAuthService, 'capability', async () => false);
            t.mock.method(PasskeyService, 'capability', async () => true);
            t.mock.method(PasskeyService, 'credentialSupport', () => true);
            t.mock.method(PasskeyService, 'supportsRegistration', () => true);
            const navigate = t.mock.method(RouterService, 'openExternalUrl', () => {});
            const token = '00000000-0000-4000-8000-000000000003';
            const password = 'Synthetic-password-123!';
            const session = { user: { id: 'member' }, access_token: 'restricted' };
            const rpc = t.mock.fn(async name => ({ data: {
                check_password_reset_token_v1: true,
                set_user_password_token: { code: 200, email: 'member@example.test' },
                get_account_assurance_v1: decision,
            }[name] }));
            const auth = {
                signInWithPassword: t.mock.fn(async () => ({ data: { session } })),
                getSession: async () => ({ data: { session } }),
                signOut: t.mock.fn(async () => ({})),
                mfa: { listFactors: async () => ({ data: { totp: [{ id: 'existing' }] } }) },
            };
            t.mock.method(SupabaseService, 'getClient', () => ({ auth, rpc }));
            const guest = t.mock.fn(async () => ({ data: window.location.origin }));
            t.mock.method(SupabaseService, 'getGuestClient', () => ({ rpc: guest }));
            const modal = new LoginModal();
            modal.resetToken = token;
            document.body.append(modal);
            await new Promise(resolve => setImmediate(resolve));
            const dialog = modal.authContainer;
            dialog.querySelector('#newPassword').value = password;
            dialog.querySelector('#reset-password-form').requestSubmit();
            await new Promise(resolve => setImmediate(resolve));
            assert.deepEqual(rpc.mock.calls.map(call => call.arguments), [
                ['check_password_reset_token_v1', { p_token: token, p_organization: 8 }],
                ['set_user_password_token', { token, password, p_organization: 8 }],
                ['get_account_assurance_v1', { p_organization: 8 }],
            ]);
            assert.deepEqual(auth.signInWithPassword.mock.calls[0].arguments,
                [{ email: '8+member@example.test', password }]);
            assert.equal(modal._resetToken, null);
            assert.equal(dialog.querySelector('#newPassword'), null);
            assert.equal(navigate.mock.callCount(), 0);
            assert.equal(modal._verification.session, session);
            if (decision === 'passkey_required') {
                assert.equal(dialog.querySelector('#passkey-start').textContent, 'AccountSecurity.verifyWithPasskey');
                assert.equal(dialog.querySelector('#passkey-password'), null);
                dialog.querySelector('#recover-key').click();
                await new Promise(resolve => setImmediate(resolve));
                assert.deepEqual(auth.signOut.mock.calls[0].arguments, [{ scope: 'local' }]);
                assert.equal(modal._verification, null);
                assert.equal(dialog.querySelector('#recover-key-form button').textContent, 'AccountSecurity.requestKeyEmail');
                assert.equal(guest.mock.callCount(), 1, 'opening recovery must not send an email');
            } else {
                assert.equal(dialog.querySelector('#recover-key'), null);
                if (decision === 'mfa_required') {
                    assert.ok(dialog.querySelector('#mfa-code'));
                    assert.equal(dialog.querySelector('#passkey-start'), null);
                } else {
                    assert.equal(dialog.querySelector('#passkey-start').textContent, 'AccountSecurity.passkeyEnrollmentAction');
                    assert.ok(dialog.querySelector('#passkey-password'));
                }
            }
        });
    }

    it('checks a recovery link before showing a password field and offers a fresh link', async t => {
        const { AuthService } = await import('../../src/services/auth_service.js');
        let resolveCheck;
        t.mock.method(AuthService, 'checkPasswordResetLink', () => new Promise(resolve => {
            resolveCheck = resolve;
        }));
        const modal = new LoginModal();
        document.body.append(modal);
        modal.resetToken = '00000000-0000-4000-8000-000000000002';
        assert.equal(modal.authContainer.querySelector('#newPassword'), null);
        resolveCheck(false);
        await new Promise(resolve => setImmediate(resolve));
        assert.equal(modal.authContainer.querySelector('#newPassword'), null);
        assert.equal(modal.authContainer.querySelector('[role=alert]').textContent, CommonStrings.resetLinkInvalid);
        modal.authContainer.querySelector('#reset-link-action').click();
        assert.ok(modal.authContainer.querySelector('#forgot-form'));
    });

});
