import { AuthService } from '../../services/auth_service.js';
import { PasskeyService } from '../../services/passkey_service.js';
import { AppConfig } from '../../app_config.js';
import { LocalizationService } from '../../services/localization_service.js';
import { SupabaseService } from '../../services/supabase_service.js';
import { CommonStrings } from '../shared/common_strings.js';

const text = key => LocalizationService.tr(`AccountSecurity.${key}`);

export function takeRecoveryIntent() {
    const { location, history } = window;
    if (!/^\/login\/?$/.test(location.pathname)) return null;
    const match = /^#(confirm-key|replace-key)=([a-zA-Z0-9_-]{43})$/.exec(location.hash);
    if (!match && !['#recover-key', '#recover-access'].includes(location.hash)) return null;
    const action = location.hash.slice(1);
    history.replaceState(history.state, '', location.pathname);
    return match ? { action: match[1], token: match[2] } : { action };
}

async function rpc(name, params = {}) {
    const { data, error } = await SupabaseService.getGuestClient().rpc(name, {
        p_organization: AppConfig.organization, ...params,
    });
    if (error) throw error;
    return data;
}

export async function offersRecovery() {
    try { return await rpc('passkey_recovery_origin_v1') === window.location.origin; }
    catch { return false; }
}

export function recoveryForm(action) {
    const confirm = action === 'confirm-key';
    const replace = action === 'replace-key';
    return `<h2>${text(confirm || replace ? 'recoverKey' : 'recoverLostPasskey')}</h2>
        <form id="recover-key-form" method="post">
            ${confirm || replace ? '' : `<p>${text('lostPasskeyReview')}</p>
                <label for="recovery-email">${CommonStrings.email}</label>
                <input type="email" name="email" id="recovery-email" autocomplete="email" required maxlength="320">`}
            <button type="submit" class="btn-primary">${text(replace ? 'createReplacement' : confirm ? 'confirmKeyEmail' : 'requestKeyEmail')}</button>
            <p role="status"></p>
        </form>`;
}

// Keep the scoped bearer and handoff only while this particular form exists.
// Never persist the held session or install it in the application's Auth client.
const pendingProof = new WeakMap();

function showExistingFactors(form, factors, held) {
    const usable = factors.filter(factor => ['totp', 'webauthn'].includes(factor.factor_type));
    const status = form.querySelector('[role=status]');
    status.textContent = text('recoveryFactorSupport');
    const button = form.querySelector('button');
    if (!usable.length) {
        button.hidden = true;
        return;
    }
    const label = document.createElement('label');
    label.textContent = text('recoveryMethod');
    const select = document.createElement('select');
    select.name = 'factor';
    usable.forEach((factor, index) => {
        const option = document.createElement('option');
        option.value = factor.id;
        option.textContent = CommonStrings.mfaFactorName(factor.friendly_name, text(factor.factor_type) + ' ' + (index + 1));
        select.append(option);
    });
    label.append(select);
    const code = document.createElement('label');
    code.textContent = CommonStrings.googleCode;
    const input = document.createElement('input');
    Object.assign(input, { name: 'otp', inputMode: 'numeric', autocomplete: 'one-time-code', pattern: '[0-9]{6}', maxLength: 6 });
    code.append(input);
    form.prepend(label, code);
    const change = () => {
        const totp = usable[select.selectedIndex].factor_type === 'totp';
        code.hidden = input.disabled = !totp;
        input.required = totp;
        input.value = '';
        button.textContent = totp ? CommonStrings.googleVerifyCode : CommonStrings.mfaVerifySecurityKey;
    };
    select.addEventListener('change', change);
    change();
    pendingProof.set(form, { ...held, factors: usable });
    button.disabled = false;
    (input.disabled ? select : input).focus();
}

async function verifyExistingFactor(form, held) {
    const factor = held.factors.find(item => item.id === form.elements.factor.value);
    const path = 'factors/' + encodeURIComponent(factor.id);
    const settings = { token: held.token };
    const challenge = await PasskeyService.request(path + '/challenge', {}, settings);
    const proof = { challenge_id: challenge.id };
    if (factor.factor_type === 'totp') {
        proof.code = form.elements.otp.value;
        form.elements.otp.value = '';
    } else {
        if (challenge.webauthn?.type !== 'request') throw new Error();
        const assertion = await PasskeyService.assertion(challenge.webauthn.credential_options.publicKey);
        proof.webauthn = { type: 'request', credential_response: assertion };
    }
    const upgraded = await PasskeyService.request(path + '/verify', proof, settings);
    if (!upgraded.access_token) throw new Error();
    return upgraded.access_token;
}

export async function submitRecovery(event, intent) {
    event.preventDefault();
    const form = event.currentTarget;
    const button = form.querySelector('button');
    if (button.disabled) return;
    button.disabled = true;
    const status = form.querySelector('[role=status]');
    try {
        if (intent?.action === 'replace-key') {
            if (!PasskeyService.supportsRegistration()) throw new Error();
            const organization = AppConfig.organization;
            let held = pendingProof.get(form);
            if (!held) {
                const { token, recoveryCode } = await PasskeyService.request('festapp/passkey/registration/recover', {
                    organization, token: intent.token,
                });
                held = { token, recoveryCode, organization };
                const account = await PasskeyService.request('user', undefined, { token });
                const factors = (account.factors ?? []).filter(factor => factor.status === 'verified');
                if (!form.isConnected || organization !== AppConfig.organization) return;
                if (factors.length) {
                    showExistingFactors(form, factors, held);
                    return;
                }
            } else {
                if (organization !== held.organization) return;
                held.token = await verifyExistingFactor(form, held);
                pendingProof.delete(form);
                if (!form.isConnected || organization !== AppConfig.organization) return;
                form.querySelectorAll('label').forEach(label => label.remove());
                button.textContent = text('createReplacement');
            }
            const settings = { token: held.token };
            const receipt = await PasskeyService.registrationReceipt('passkey', settings, held.recoveryCode);
            const scope = { receipt, recovery: true };
            const { options, challenge_id } = await PasskeyService.request('festapp/passkey/registration/options', scope, settings);
            if (!form.isConnected || organization !== AppConfig.organization) return;
            const credential = await PasskeyService.creation(options);
            if (!form.isConnected || organization !== AppConfig.organization) return;
            await PasskeyService.request('festapp/passkey/registration/verify', {
                ...scope, challengeId: challenge_id, credential,
            }, settings);
            status.textContent = text('replacementReady');
            const login = document.createElement('a');
            login.href = '/login';
            login.textContent = CommonStrings.passkeySignIn;
            form.append(login);
        } else if (intent?.action === 'confirm-key') {
            if (await rpc('confirm_passkey_recovery_v1', { p_token: intent.token }) !== true) throw new Error();
            status.textContent = text('emailConfirmed');
        } else {
            await AuthService.resetPasswordForEmail(form.elements.email.value.trim(), { lostPasskey: true });
            status.textContent = text('requestSent');
        }
    } catch {
        if (pendingProof.has(form)) {
            status.textContent = text('recoveryFactorRetry') + ' ' + text('recoveryFactorSupport');
            button.disabled = false;
        } else if (intent?.token) {
            status.textContent = text('linkExpired');
            const retry = document.createElement('a');
            retry.href = '/login#recover-key';
            retry.textContent = text('recoverKey');
            retry.addEventListener('click', event => {
                event.preventDefault();
                window.location.replace('/login#recover-key');
                window.location.reload();
            });
            button.replaceWith(retry);
        } else {
            status.textContent = text('recoveryError');
            button.disabled = false;
        }
    }
}
