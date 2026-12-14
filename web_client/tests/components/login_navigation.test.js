import test from 'node:test';
import assert from 'node:assert/strict';
import { JSDOM } from 'jsdom';

// Exercise both sign-in completions without authentication or navigation side effects.
test('sign-in restores administration only from the generic home entry', async t => {
    const dom = new JSDOM('<!doctype html><body></body>', { url: 'https://example.test/' });
    const browserGlobals = ['window', 'document', 'HTMLElement', 'customElements', 'sessionStorage'];
    const originalGlobals = Object.fromEntries(browserGlobals.map(key => [key, globalThis[key]]));
    Object.assign(globalThis, Object.fromEntries(browserGlobals.map(key => [key, dom.window[key]])));
    const { LoginModal } = await import('../../src/components/users/login_modal.js');
    const { RightsService } = await import('../../src/services/rights_service.js');
    const { RouterService } = await import('../../src/services/router_service.js');
    const { AuthService } = await import('../../src/services/auth_service.js');
    const { ToastHelper } = await import('../../src/components/ui/toast.js');
    const originals = [RightsService.canSeeAdmin, RouterService.navigateToAdmin, AuthService.login, ToastHelper.showSuccess];
    t.after(() => {
        [RightsService.canSeeAdmin, RouterService.navigateToAdmin, AuthService.login, ToastHelper.showSuccess] = originals;
        Object.assign(globalThis, originalGlobals);
        dom.window.close();
    });
    let navigations;
    let admin = true;
    RightsService.canSeeAdmin = () => admin;
    RouterService.navigateToAdmin = async () => navigations.push('remembered');
    AuthService.login = async () => {};
    const showSuccess = t.mock.method(ToastHelper, 'showSuccess', () => {});
    for (const [path, isAdmin, expected] of [['/', true, 'remembered'], ['/', false, 'reload'], ['/form/tickets', true, 'reload']]) {
        await t.test(`email: ${path}, organizer=${isAdmin}`, async () => {
            navigations = [];
            admin = isAdmin;
            globalThis.window = { location: { pathname: path, reload: () => navigations.push('reload') } };
            const modal = new LoginModal();
            modal._validateForm = () => true;
            modal._setLoading = () => {};
            modal.authContainer = { querySelector: () => ({ value: 'test' }) };
            modal.modal = { close() {} };
            await modal._handleLogin({ preventDefault() {} });
            assert.deepEqual(navigations, [expected]);
            assert.equal(showSuccess.mock.callCount(), 0);
        });
    }
    for (const [path, isAdmin, expected] of [['/', true, 'remembered'], ['/', false, '/'], ['/unit/5/edit', true, '/unit/5/edit'], ['/form/tickets', true, '/form/tickets']]) {
        await t.test(`Google: ${path}, organizer=${isAdmin}`, () => {
            navigations = [];
            admin = isAdmin;
            globalThis.window = { location: { replace: target => navigations.push(target) } };
            new LoginModal().showGoogleResult({ status: 'authenticated', returnPath: path });
            assert.deepEqual(navigations, [expected]);
        });
    }

    await t.test('the last passkey is promoted only after success and the full picker stays available', async t => {
        globalThis.window = dom.window;
        const { PasskeyService } = await import('../../src/services/passkey_service.js');
        t.mock.method(PasskeyService, 'capability', async () => true);
        const hint = { rpId: 'example.test', id: 'AQID', compatible: null };
        t.mock.method(PasskeyService, 'lastPasskey', () => hint);
        const attempts = [];
        t.mock.method(AuthService, 'loginWithPasskey', async (_signal, _pending, options) => {
            attempts.push(options.useLastPasskey);
            if (attempts.length === 2) throw new Error('passkey_choose_again');
            throw new DOMException('Dismissed', 'NotAllowedError');
        });
        const error = t.mock.method(ToastHelper, 'showError', () => {});
        const modal = new LoginModal();
        document.body.append(modal);
        await new Promise(resolve => setImmediate(resolve));
        const button = id => modal.authContainer.querySelector('#passkey-' + id);
        assert.equal(button('start').textContent, 'FeatureUser.passkeySignIn');
        assert.equal(button('other').textContent, 'FeatureUser.passkeyLast');
        button('other').click();
        await new Promise(resolve => setImmediate(resolve));
        assert.deepEqual(attempts, [true], 'cancellation did not open a second prompt');
        hint.compatible = true;
        modal._updateContent();
        assert.equal(button('start').textContent, 'FeatureUser.passkeyLast');
        assert.equal(button('other').textContent, 'FeatureUser.passkeyOther');
        button('start').click();
        await new Promise(resolve => setImmediate(resolve));
        assert.deepEqual(attempts, [true, true]);
        assert.equal(error.mock.calls.at(-1).arguments[0], 'FeatureUser.passkeyChooseAgain');
        assert.equal(button('start').textContent, 'FeatureUser.passkeySignIn');
        assert.equal(button('other'), null);
        button('start').click();
        await new Promise(resolve => setImmediate(resolve));
        assert.deepEqual(attempts, [true, true, false]);
        modal.remove();
    });

    await t.test('required passkey verification keeps retry in the dialog and continues without a toast', async t => {
        globalThis.window = dom.window;
        navigations = [];
        admin = true;
        const { PasskeyService } = await import('../../src/services/passkey_service.js');
        t.mock.method(PasskeyService, 'credentialSupport', () => true);
        const verification = { passkeyRequired: true };
        let cancelled = true;
        t.mock.method(AuthService, 'loginWithPasskey', async (_signal, pending) => {
            assert.equal(pending, verification);
            if (cancelled) throw new DOMException('Dismissed', 'NotAllowedError');
        });
        const modal = new LoginModal();
        document.body.append(modal);
        modal._showVerification(verification);
        const button = modal.authContainer.querySelector('#passkey-start');
        assert.equal(button.textContent, 'AccountSecurity.verifyWithPasskey');
        assert.equal(modal.authContainer.getAttribute('aria-label'), 'AccountSecurity.passkeyVerificationTitle');
        assert.equal(button.getAttribute('aria-describedby'), 'passkey-hint');
        await modal._startPasskey();
        const feedback = modal.authContainer.querySelector('[aria-live="polite"]');
        assert.equal(feedback.textContent, 'FeatureUser.passkeyCancelled');
        assert.equal(document.activeElement, button);
        assert.deepEqual(navigations, []);
        cancelled = false;
        await modal._startPasskey();
        assert.deepEqual(navigations, ['remembered']);
        assert.equal(showSuccess.mock.callCount(), 0);
        modal.remove();
    });

    await t.test('Google passkey requirement opens verification immediately and keeps retry in place', async t => {
        globalThis.window = dom.window;
        navigations = [];
        const { PasskeyService } = await import('../../src/services/passkey_service.js');
        t.mock.method(PasskeyService, 'capability', async () => true);
        let attempts = 0;
        t.mock.method(AuthService, 'loginWithPasskey', async (_signal, pending) => {
            assert.equal(pending, undefined);
            attempts++;
            if (attempts === 1) throw new DOMException('Dismissed', 'NotAllowedError');
        });
        const modal = new LoginModal();
        document.body.append(modal);
        modal.showGoogleResult({ status: 'needs_passkey', returnPath: '/' });
        await new Promise(resolve => setImmediate(resolve));
        const button = modal.authContainer.querySelector('#passkey-start');
        assert.equal(modal.authContainer.getAttribute('aria-label'), 'FeatureUser.passkeySignIn');
        assert.equal(attempts, 1);
        assert.equal(modal.authContainer.querySelector('#login-form'), null);
        assert.equal(modal.authContainer.querySelector('.passkey-feedback').textContent, 'FeatureUser.passkeyCancelled');
        assert.equal(document.activeElement, button);
        await modal._startPasskey();
        assert.equal(attempts, 2);
        assert.deepEqual(navigations, ['remembered']);
        modal.remove();
    });

    await t.test('unsupported environments show passkey instructions without starting authentication', async t => {
        globalThis.window = dom.window;
        const { PasskeyService } = await import('../../src/services/passkey_service.js');
        t.mock.method(PasskeyService, 'capability', async () => false);
        const passkey = t.mock.method(AuthService, 'loginWithPasskey', async () => {});
        const modal = new LoginModal();
        document.body.append(modal);
        await modal.showPasskeySignIn('/event');
        assert.equal(modal.authContainer.getAttribute('aria-label'), 'FeatureUser.passkeySignIn');
        assert.equal(modal.authContainer.querySelector('#passkey-hint').textContent, 'AccountSecurity.passkeyRequiredBrowser');
        assert.equal(modal.authContainer.querySelector('#passkey-start, #google-start, #login-form'), null);
        assert.equal(passkey.mock.callCount(), 0);
        modal.remove();
    });

    await t.test('Google security-key continuation submits an assertion instead of a code', async t => {
        const { PasskeyService } = await import('../../src/services/passkey_service.js');
        const { GoogleAuthService } = await import('../../src/services/google_auth_service.js');
        const modal = new LoginModal();
        document.body.append(modal);
        modal.currentView = 'mfa';
        const options = { challenge: 'fixture' };
        const assertion = { id: 'fixture-credential' };
        const completed = { status: 'authenticated' };
        modal.googleResult = { status: 'needs_mfa', mfaMethod: 'webauthn', webAuthnOptions: options };
        const markup = modal._getContent();
        assert.match(markup, /id="webauthn-verify"/);
        assert.doesNotMatch(markup, /id="mfa-code"/);
        modal._runCredentialPrompt = callback => callback(new AbortController().signal);
        t.mock.method(PasskeyService, 'assertion', async passed => {
            assert.equal(passed, options);
            return assertion;
        });
        t.mock.method(GoogleAuthService, 'advance', async (operation, payload) => {
            assert.equal(operation, 'mfa_verify');
            assert.deepEqual(payload, { mfaAssertion: assertion });
            return completed;
        });
        const show = t.mock.method(modal, 'showGoogleResult', result => assert.equal(result, completed));
        await modal._advanceWebAuthn();
        assert.equal(show.mock.callCount(), 1);
        modal.remove();
    });

    await t.test('a held account can enroll a replacement without completing login', async t => {
        globalThis.window = dom.window;
        const { AppConfig } = await import('../../src/app_config.js');
        const { SupabaseService } = await import('../../src/services/supabase_service.js');
        const { PasskeyService } = await import('../../src/services/passkey_service.js');
        const initial = { access_token: 'held', user: { id: 'fixture-user' } };
        const upgraded = { ...initial, access_token: 'replacement', refresh_token: 'fixture-refresh' };
        const supportCode = 's'.repeat(43);
        const handoffCode = 'h'.repeat(43);
        const calls = [];
        let session = initial;
        const client = {
            rpc: async (name, payload) => {
                assert.equal(payload.p_organization, AppConfig.organization);
                return { data: name === 'get_account_assurance_v1' ? 'account_recovery' : { decision: 'allowed' } };
            },
            auth: {
                getSession: async () => ({ data: { session } }),
                setSession: async tokens => {
                    assert.equal(tokens.access_token, upgraded.access_token);
                    session = upgraded;
                    return { data: { session } };
                },
                signOut: async () => assert.fail('closing recovery revoked the session needed by support'),
            },
        };
        t.mock.method(SupabaseService, 'getClient', () => client);
        t.mock.method(PasskeyService, 'methods', async () => ({ totp: { offer: true, registration: true } }));
        t.mock.method(PasskeyService, 'request', async (route, payload, settings) => {
            assert.equal(settings.token, initial.access_token);
            calls.push({ route, payload });
            if (route.endsWith('/start')) return { callback: `${payload.redirectUri}?mfa_code=${handoffCode}` };
            if (route.endsWith('/claim')) return { method: 'totp', id: 'recovery-receipt' };
            if (route.endsWith('/enroll')) return {
                id: 'replacement-factor', totp: { secret: 'SETUPFIXTURE', uri: 'otpauth://totp/Fixture?secret=SETUPFIXTURE' },
            };
            return upgraded;
        });
        const verification = await AuthService.resumeVerification();
        assert.equal(verification.recovery, true);
        const modal = new LoginModal();
        document.body.append(modal);
        modal._showVerification(verification);
        const panel = modal.authContainer.querySelector('account-recovery-panel');
        await Promise.resolve();
        panel.querySelector('input').value = supportCode;
        await panel.submit(panel.querySelector('form'));
        assert.equal(calls[0].payload.recoveryCode, supportCode);
        assert.equal(calls[1].payload.recovery, true);
        assert.equal(calls[1].payload.code, handoffCode);
        assert.deepEqual(calls[2].payload, { receipt: 'recovery-receipt', recovery: true });
        assert.equal(panel.querySelector('code').textContent, 'SETUPFIXTURE');
        assert.notEqual(panel.querySelector('input').value, supportCode);
        panel.querySelector('input').value = '012345';
        await panel.submit(panel.querySelector('form'));
        assert.deepEqual(calls[3].payload, { receipt: 'recovery-receipt', factorId: 'replacement-factor', code: '012345', recovery: true });
        assert.equal(session, upgraded);
        assert.equal(panel.querySelector('form'), null);
        assert.ok(panel.querySelector('[role="status"]'));
        modal.modal.close();
        modal.remove();
    });
});

test('web password login waits for live MFA and preserves a leading zero in the code', async t => {
    const { AuthService } = await import('../../src/services/auth_service.js');
    const { SupabaseService } = await import('../../src/services/supabase_service.js');
    const first = { access_token: 'first-proof', user: { id: 'actor' } };
    const upgraded = { access_token: 'factor-proof', user: first.user };
    let active = first;
    const calls = [];
    const client = {
        rpc: async name => {
            assert.equal(name, 'get_account_assurance_v1');
            return { data: active === first ? 'mfa_required' : 'allowed' };
        },
        auth: {
            signInWithPassword: async () => ({ data: { session: first } }),
            getSession: async () => ({ data: { session: active } }),
            signOut: async () => calls.push('logout'),
            mfa: {
                listFactors: async () => ({ data: { totp: [{ id: 'factor' }] } }),
                challengeAndVerify: async params => {
                    calls.push(params);
                    active = upgraded;
                    return { data: upgraded };
                },
            },
        },
    };
    t.mock.method(SupabaseService, 'getClient', () => client);
    t.mock.method(AuthService, '_onLoginSuccess', async () => calls.push('ready'));

    const { verification } = await AuthService.login('fixture@example.invalid', 'unused');
    assert.deepEqual(calls, []);
    await AuthService.verifyLogin(verification, 'factor', '012345');
    assert.deepEqual(calls, [{ factorId: 'factor', code: '012345' }, 'ready']);
    await AuthService.cancelVerification(verification);
    await assert.rejects(AuthService.verifyLogin(verification, 'factor', '012345'), /invalid_session/);
    assert.deepEqual(calls, [{ factorId: 'factor', code: '012345' }, 'ready']);
});

test('web passkey sign-in waits for an independent verified WebAuthn factor', async t => {
    const { AuthService } = await import('../../src/services/auth_service.js');
    const { PasskeyService } = await import('../../src/services/passkey_service.js');
    const { SupabaseService } = await import('../../src/services/supabase_service.js');
    const { AppConfig } = await import('../../src/app_config.js');
    const first = { access_token: 'passkey-proof', refresh_token: 'first-refresh', user: { id: 'actor' } };
    const upgraded = { access_token: 'webauthn-proof', refresh_token: 'second-refresh', user: first.user };
    let session = null;
    let changeDuringPrompt = true;
    const calls = [];
    const client = {
        rpc: async () => ({ data: session === first ? 'mfa_required' : 'allowed' }),
        auth: {
            getSession: async () => ({ data: { session } }),
            setSession: async tokens => {
                calls.push(tokens.access_token);
                session = tokens.access_token === first.access_token ? first : upgraded;
                return { data: { session, user: session.user } };
            },
            mfa: { listFactors: async () => ({ data: { webauthn: [{ id: 'security-key' }] } }) },
        },
    };
    t.mock.method(SupabaseService, 'getClient', () => client);
    t.mock.method(PasskeyService, 'credentialSupport', () => true);
    t.mock.method(PasskeyService, 'signIn', async () => ({
        session: first, userId: first.user.id, organization: AppConfig.organization,
    }));
    t.mock.method(PasskeyService, 'request', async (path, body, settings) => {
        assert.equal(settings.token, first.access_token);
        assert.ok(path.startsWith('factors/security-key/'));
        calls.push(path);
        if (path.endsWith('/challenge')) {
            return { id: 'challenge', webauthn: { type: 'request', credential_options: { publicKey: {} } } };
        }
        assert.deepEqual(body.webauthn, { type: 'request', credential_response: { id: 'credential' } });
        return upgraded;
    });
    t.mock.method(PasskeyService, 'assertion', async () => {
        if (changeDuringPrompt) session = { access_token: 'other-actor' };
        return { id: 'credential' };
    });
    t.mock.method(AuthService, '_onLoginSuccess', async () => calls.push('ready'));

    const { verification } = await AuthService.loginWithPasskey();
    assert.deepEqual(calls, ['passkey-proof']);
    await assert.rejects(AuthService.verifyWebAuthn(verification, 'security-key'), /invalid_session/);
    assert.deepEqual(calls, ['passkey-proof', 'factors/security-key/challenge']);
    await assert.rejects(AuthService.loginWithPasskey(), /invalid_session/);
    session = first;
    changeDuringPrompt = false;
    await AuthService.verifyWebAuthn(verification, 'security-key');
    assert.deepEqual(calls.slice(-4), [
        'factors/security-key/challenge', 'factors/security-key/verify', 'webauthn-proof', 'ready',
    ]);
});

test('web passkey sign-in exchanges its PKCE verifier and refreshes the saved label', async t => {
    const originalWindow = globalThis.window;
    globalThis.window = { location: { pathname: '/' } };
    t.after(() => { globalThis.window = originalWindow; });
    const { PasskeyService } = await import('../../src/services/passkey_service.js');
    const { AuthService } = await import('../../src/services/auth_service.js');
    const { SupabaseService } = await import('../../src/services/supabase_service.js');
    const code = 'c'.repeat(43);
    const channel = { clientId: 'fixture', organization: 1, redirectUri: 'https://app.test/google-auth' };
    const { AppConfig } = await import('../../src/app_config.js');
    channel.organization = AppConfig.organization;
    const originalAppName = AppConfig.appName;
    AppConfig.appName = 'Absolventský Velehrad';
    t.after(() => { AppConfig.appName = originalAppName; });
    const user = { id: 'actor', email: `${channel.organization}+name+tag@example.com` };
    const tokens = { access_token: 'fixture-access', refresh_token: 'fixture-refresh' };
    let session = null;
    const calls = [];
    const client = {
        rpc: async () => ({ data: 'allowed' }),
        from: () => ({ select() { return this; }, eq() { return this; }, maybeSingle: async () => ({ data: { id: user.id } }) }),
        auth: {
            getSession: async () => ({ data: { session } }),
            setSession: async () => {
                session = { ...tokens, user };
                return { data: { session, user } };
            },
        },
    };
    t.mock.method(SupabaseService, 'getClient', () => client);
    t.mock.method(AuthService, '_onLoginSuccess', async () => calls.push({ stage: 'ready' }));
    const signalDetails = t.mock.fn(async () => {
        calls.push({ stage: 'label' });
        throw new Error('Unavailable password manager');
    });
    t.mock.method(console, 'warn', () => {});
    const originalCredential = globalThis.PublicKeyCredential;
    globalThis.PublicKeyCredential = { signalCurrentUserDetails: signalDetails };
    t.after(() => { globalThis.PublicKeyCredential = originalCredential; });
    let callbackOrigin = 'https://other.test';
    t.mock.method(PasskeyService, 'channel', () => channel);
    t.mock.method(PasskeyService, 'assertion', async () => ({ id: 'credential', response: { userHandle: 'YWN0b3I' } }));
    t.mock.method(PasskeyService, 'request', async (path, body) => {
        const stage = path.split('/').at(-1);
        calls.push({ stage, body });
        if (stage === 'options') return { challenge_id: 'challenge', options: { rpId: 'app.test' } };
        if (stage === 'verify') return { callback: `${callbackOrigin}/google-auth?passkey_code=${code}` };
        return { userId: user.id, organization: channel.organization, session: tokens };
    });
    await assert.rejects(PasskeyService.signIn(), /invalid_passkey_handoff/);
    assert.deepEqual(calls.map(call => call.stage), ['options', 'verify']);
    assert.equal(signalDetails.mock.callCount(), 0);
    calls.length = 0;
    callbackOrigin = 'https://app.test';
    await AuthService.loginWithPasskey();
    assert.deepEqual(calls.map(call => call.stage), ['options', 'verify', 'exchange', 'ready', 'label']);
    assert.deepEqual(signalDetails.mock.calls.map(call => call.arguments), [[{
        rpId: 'app.test', userId: 'YWN0b3I',
        name: 'Absolventský Velehrad · name+tag@example.com',
        displayName: 'Absolventský Velehrad · name+tag@example.com',
    }]]);
    const { body } = calls[2];
    assert.equal(body.code, code);
    assert.equal(body.clientId, channel.clientId);
    const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(body.codeVerifier));
    assert.equal(Buffer.from(digest).toString('base64url'), calls[0].body.codeChallenge);
});

test('passkey shortcuts stay local to a verified organization and reject missing handles before verification', async t => {
    const { AppConfig } = await import('../../src/app_config.js');
    const { AuthService } = await import('../../src/services/auth_service.js');
    const { PasskeyService } = await import('../../src/services/passkey_service.js');
    const { SupabaseService } = await import('../../src/services/supabase_service.js');
    const { browserStorage } = await import('../../src/services/browser_storage.js');
    const original = [globalThis.window, AppConfig.organization, SupabaseService._backend];
    t.after(() => { [globalThis.window, AppConfig.organization, SupabaseService._backend] = original; });
    globalThis.window = { location: { origin: 'https://app.test', pathname: '/' } };
    AppConfig.organization = 8;
    SupabaseService._backend = { supabaseUrl: 'https://auth.test' };
    const stored = new Map();
    t.mock.method(browserStorage, 'getItem', key => stored.get(key) ?? null);
    t.mock.method(browserStorage, 'setItem', (key, value) => stored.set(key, value));
    const user = { id: 'actor', email: '8+person@example.invalid' };
    let session = null;
    const client = {
        rpc: async () => ({ data: 'allowed' }),
        from: () => ({ select() { return this; }, eq() { return this; }, maybeSingle: async () => ({ data: user }) }),
        auth: {
            getSession: async () => ({ data: { session } }),
            setSession: async tokens => {
                session = { ...tokens, user };
                return { data: { session, user } };
            },
        },
    };
    t.mock.method(SupabaseService, 'getClient', () => client);
    t.mock.method(AuthService, '_onLoginSuccess', async () => {});
    const prompts = [], submitted = [];
    let userHandle = 'YWN0b3I', rawId = 'AQID', rpId = 'app.test', reject = true, allowCredentials = [];
    t.mock.method(PasskeyService, 'assertion', async options => {
        prompts.push(options);
        return { id: rawId, rawId, response: { userHandle } };
    });
    let challenge = 0;
    t.mock.method(PasskeyService, 'request', async (path, body) => {
        const stage = path.split('/').at(-1);
        if (stage === 'options') {
            assert.deepEqual(Object.keys(body).sort(), ['clientId', 'codeChallenge', 'organization', 'redirectUri']);
            challenge++;
            return { challenge_id: challenge, options: { rpId, challenge, allowCredentials } };
        }
        if (stage === 'verify') {
            submitted.push(body.challengeId);
            if (reject) throw new Error('passkey_verification_failed');
            return { callback: `https://app.test/google-auth?passkey_code=${'x'.repeat(43)}` };
        }
        return { userId: user.id, organization: AppConfig.organization, session: { access_token: 'fixture', refresh_token: 'fixture' } };
    });
    const login = async (useLastPasskey = false) => {
        session = null;
        await AuthService.loginWithPasskey(undefined, undefined, { useLastPasskey });
    };
    await assert.rejects(login(), /passkey_verification_failed/);
    assert.equal(stored.size, 0);
    reject = false;
    await login();
    const key = PasskeyService.preferenceKey();
    assert.deepEqual(JSON.parse(stored.get(key)), { rpId, id: rawId, compatible: null });
    AppConfig.organization = 3;
    assert.equal(PasskeyService.lastPasskey(), null);
    AppConfig.organization = 8;
    SupabaseService._backend = { supabaseUrl: 'https://other.test' };
    assert.equal(PasskeyService.lastPasskey(), null);
    SupabaseService._backend = { supabaseUrl: 'https://auth.test' };
    await login(true);
    assert.deepEqual(prompts.at(-1).allowCredentials, [{ type: 'public-key', id: rawId }]);
    assert.equal(PasskeyService.lastPasskey().compatible, true);
    userHandle = null;
    await assert.rejects(login(true), /passkey_choose_again/);
    assert.equal(prompts.length, 4);
    assert.deepEqual(submitted, [1, 2, 3]);
    assert.equal(PasskeyService.lastPasskey().compatible, false);
    userHandle = 'YWN0b3I';
    await login();
    assert.deepEqual(prompts.at(-1).allowCredentials, []);
    assert.deepEqual(submitted, [1, 2, 3, 5]);
    assert.equal(PasskeyService.lastPasskey().compatible, false);
    rawId = 'BAUG';
    await login();
    assert.deepEqual(PasskeyService.lastPasskey(), { rpId, id: rawId, compatible: null });
    allowCredentials = [{ type: 'public-key', id: 'BwgJ' }];
    await PasskeyService.signIn(undefined, { useLastPasskey: true });
    assert.deepEqual(prompts.at(-1).allowCredentials, allowCredentials);
    rpId = 'other.test';
    allowCredentials = [];
    const before = prompts.length;
    await assert.rejects(PasskeyService.signIn(undefined, { useLastPasskey: true }), /passkey_choose_again/);
    assert.equal(prompts.length, before, 'a stale shortcut cannot silently open a different picker');
    stored.set(key, '{malformed');
    assert.equal(PasskeyService.lastPasskey(), null);
});

test('account settings preserves the setup code and binds TOTP verification to the original session', async t => {
    const dom = new JSDOM('<!doctype html><body></body>', { url: 'https://app.test/' });
    const originalDocument = globalThis.document;
    globalThis.document = dom.window.document;
    t.after(() => { globalThis.document = originalDocument; dom.window.close(); });
    const { AccountSecurityPanel } = await import('../../src/components/users/account_security_panel.js');
    const { PasskeyService } = await import('../../src/services/passkey_service.js');
    const user = { id: 'actor', factors: [] };
    const first = { access_token: 'initial', user };
    const next = { access_token: 'verified', user };
    let session = first;
    let decision = 'proof_required';
    let tokenInstalls = 0;
    const calls = [];
    const client = {
        rpc: async () => ({ data: decision }),
        auth: {
            getSession: async () => ({ data: { session } }),
            getUser: async () => ({ data: { user } }),
            setSession: async () => {
                tokenInstalls++;
                return { data: { user, session: session = next } };
            },
        },
    };
    t.mock.method(PasskeyService, 'methods', async () => ({ totp: { offer: true, registration: true } }));
    t.mock.method(PasskeyService, 'registrationReceipt', async () => 'receipt');
    t.mock.method(PasskeyService, 'request', async (route, body, settings) => {
        calls.push({ route, body, token: settings.token });
        return route.endsWith('enroll') ? { id: 'factor', totp: {
            secret: 'FIXTUREONLY123', uri: 'otpauth://totp/Fixture?secret=FIXTUREONLY123',
        } } : next;
    });
    const panel = new AccountSecurityPanel(client, user.id);
    await panel.load();
    await panel.enroll('totp');
    assert.equal(panel.proof, first);
    assert.deepEqual(calls, []);
    decision = 'allowed';
    panel.proof = null;
    await panel.enroll('totp');
    panel.render();
    assert.equal(panel.root.querySelector('code').textContent, 'FIXTUREONLY123');
    assert.match(panel.root.querySelector('img').src, /^data:image\/png/);
    session = { access_token: 'other', user: { id: 'other' } };
    await assert.rejects(panel.verifyTotp('012345'), /invalid_session/);
    session = first;
    await panel.verifyTotp('012345');
    assert.equal(calls[1].body.code, '012345');
    assert.equal(calls[1].token, first.access_token);
    assert.equal(panel.root.querySelector('code'), null);
    let selectedUser = 'another-account';
    t.mock.method(PasskeyService, 'signIn', async () => ({
        userId: selectedUser, organization: panel.organization, requiresMfa: false, session: next,
    }));
    panel.proof = next;
    await assert.rejects(panel.verifyProof('passkey'), /invalid_session/);
    assert.equal(tokenInstalls, 1);
    selectedUser = user.id;
    await panel.verifyProof('passkey');
    assert.equal(tokenInstalls, 2);
    assert.equal(panel.proof, null);
    panel.dispose();
});

test('required passkey sign-in never installs a credential for another account', async t => {
    const { AppConfig } = await import('../../src/app_config.js');
    const { AuthService } = await import('../../src/services/auth_service.js');
    const { PasskeyService } = await import('../../src/services/passkey_service.js');
    const { SupabaseService } = await import('../../src/services/supabase_service.js');
    const first = { access_token: 'password', user: { id: 'owner' } };
    const upgraded = { access_token: 'passkey', user: first.user };
    let active = first;
    let installed = 0;
    const client = {
        rpc: async () => ({ data: active === first ? 'passkey_required' : 'allowed' }),
        auth: {
            getSession: async () => ({ data: { session: active } }),
            setSession: async () => { installed++; active = upgraded; return { data: { session: active, user: active.user } }; },
        },
        from: () => ({ select() { return this; }, eq() { return this; }, maybeSingle: async () => ({ data: first.user }) }),
    };
    t.mock.method(SupabaseService, 'getClient', () => client);
    t.mock.method(AuthService, '_onLoginSuccess', async () => {});
    let resultUser = 'another-account';
    t.mock.method(PasskeyService, 'signIn', async (_signal, options) => {
        assert.equal(options.useLastPasskey, false, 'required proof cannot narrow to the last account');
        return { userId: resultUser, organization: AppConfig.organization, session: { refresh_token: 'fresh' } };
    });
    const verification = await AuthService.resumeVerification();
    assert.equal(verification.passkeyRequired, true);
    await assert.rejects(AuthService.loginWithPasskey(undefined, verification, { useLastPasskey: true }), /passkey_account_mismatch/);
    assert.equal(installed, 0);
    resultUser = first.user.id;
    await AuthService.loginWithPasskey(undefined, verification);
    assert.equal(installed, 1);
    assert.equal(active, upgraded);
});
