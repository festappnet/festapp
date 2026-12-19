// Called only by the disposable GoTrue lane with its registered tenant and RP.
import { hash, randomSecret } from '../functions/_shared/googleAuthProtocol.ts';

type Fixture = {
    id: number;
    origin: string;
    gateway: string;
    target: string;
    email: string;
    oldJwt: string;
    manager: string;
    managerJwt: string;
    admin: string;
    adminJwt: string;
    fallback: string;
    fallbackJwt: string;
    codeFor: (secret: string) => Promise<string>;
    direct: (path: string, options: { jwt: string; body: Record<string, unknown> }) => Promise<Response>;
    passwordSignIn: () => Promise<string>;
    sql: (statement: string) => Promise<string>;
    decision: (jwt: string, security: boolean, organization: number) => Promise<string>;
    rpc: (name: string, body: Record<string, unknown>, jwt?: string) => Promise<Response>;
    ceremony: (action: 'create' | 'get', options: unknown) => Promise<unknown>;
};

function check(value: unknown, message: string): asserts value {
    if (!value) throw new Error('Passkey recovery: ' + message);
}

export async function qualifyPasskeyRecovery(f: Fixture) {
    const { id, origin, sql, rpc, target } = f;
    const channel = { organization: id, clientId: id + ':web:' + origin, redirectUri: origin + '/google-auth' };
    const broker = (path: string, body: Record<string, unknown>, token?: string) =>
        fetch(f.gateway + '/auth/v1/festapp/' + path, { method: 'POST', headers: {
            Origin: origin, 'Content-Type': 'application/json', ...(token && { Authorization: 'Bearer ' + token }),
        }, body: JSON.stringify(body) });
    async function read(response: Response, step: string) {
        check(response.ok, step + ' failed with ' + response.status);
        return response.json();
    }
    // Both tenant fixtures intentionally share a mailbox. Advance only its
    // short delivery budget to model independent recovery attempts over time.
    const advanceMailWindow = () => sql(`DELETE FROM public.abuse_budget_usage
        WHERE rule_key='email.ordinary.recipient.burst'
          AND bucket_at>now()-interval '2 minutes'
          AND scope_id=public.abuse_recipient_key_v1(public.get_user_delivery_email('${target}'));`);
    await advanceMailWindow();
    const request = () => rpc('request_passkey_recovery_v1', { p_organization: id, p_email: f.email });
    const confirm = async (token: string, org = id) => read(await rpc('confirm_passkey_recovery_v1', {
        p_organization: org, p_token: token,
    }), 'confirm');
    const mail = async (code: string) => {
        const result = await sql(`SELECT split_part(data->>'link','=',2) FROM public.email_messages
          WHERE organization=${id} AND code='PASSKEY_RECOVERY_${code}' AND tracking_policy='disabled'
          ORDER BY target_time DESC LIMIT 1;`);
        check(/^[A-Za-z0-9_-]{43}$/.test(result), 'missing untracked ' + code + ' email');
        return result;
    };
    check((await request()).ok, 'disabled request disclosed account state');
    check(await sql(`SELECT count(*) FROM public.passkey_recovery_challenges WHERE target='${target}';`) === '0',
        'disabled recovery sent a challenge');
    const unit = Number(await sql(`UPDATE public.organizations SET data=data||'{"UNIT_PASSKEYS_ENABLED":true}' WHERE id=${id};
        INSERT INTO public.units(title,organization) VALUES ('Disposable recovery',${id}) RETURNING id;`));
    await sql(`INSERT INTO public.unit_users(unit,"user",is_manager) VALUES
        (${unit},'${f.manager}',true),(${unit},'${f.admin}',true),(${unit},'${target}',false);
        INSERT INTO public.organization_users(organization,"user",is_admin) VALUES(${id},'${target}',true);
        INSERT INTO public.passkey_recovery_operators VALUES(${id},'${f.fallback}');`);
    const grant = (p_grant: boolean) => rpc('set_passkey_reviewer_v1', {
        p_unit: unit, p_user: f.manager, p_grant,
    }, f.adminJwt);
    const panel = async () => (await read(await rpc('unit_passkey_recoveries_v1', { p_unit: unit }, f.managerJwt),
        'unit panel')).find((entry: { user_id: string }) => entry.user_id === target);
    check(!(await panel()), 'unit manager inherited recovery access');
    check((await grant(true)).ok && (await request()).ok && (await request()).ok, 'grant or request failed');
    check(!(await panel()).request_id, 'unconfirmed request visible');
    const expired = await mail('CONFIRM');
    check(await sql(`SELECT count(*) FROM public.passkey_recovery_challenges WHERE target='${target}';`) === '1',
        'repeated request bypassed rate limit');
    await sql(`UPDATE public.passkey_recovery_challenges SET sent_at=now()-interval '16 minutes' WHERE target='${target}';`);
    check(!await confirm(expired) && (await request()).ok, 'expired email was accepted or blocked retry');
    const token = await mail('CONFIRM');
    check(!await confirm(token, id + 1), 'cross-tenant confirmation accepted');
    check(await confirm(token) && !await confirm(token), 'email confirmation not single use');
    check(await f.decision(f.oldJwt, false, id) === 'allowed', 'email confirmation locked account');
    const p_request = (await panel()).request_id;
    check(p_request, 'confirmed request invisible');
    const approve = (jwt: string, p_unit: number | null) => rpc('approve_passkey_recovery_v1', { p_request, p_unit }, jwt);
    check(!(await approve(f.oldJwt, unit)).ok && !(await approve(f.fallbackJwt, null)).ok,
        'self approval or premature fallback accepted');
    await sql(`UPDATE public.unit_users SET is_manager=false,is_editor=true
        WHERE unit=${unit} AND "user"='${f.manager}';`);
    check(!(await approve(f.managerJwt, unit)).ok, 'demoted administrator retained approval rights');
    await sql(`UPDATE public.unit_users SET is_manager=true,is_editor=false
        WHERE unit=${unit} AND "user"='${f.manager}';`);
    check((await grant(false)).ok && !(await approve(f.managerJwt, unit)).ok, 'revoked reviewer accepted');
    let existing: { id: string; totp: { secret: string } } | undefined;
    if (id === 8) {
        // Add an ordinary working factor while the user's session is still valid.
        const factor = await read(await f.direct('factors', {
            jwt: f.oldJwt, body: { factor_type: 'totp', friendly_name: 'Recovery fixture' },
        }), 'enroll existing factor');
        const challenge = await read(await f.direct(`factors/${factor.id}/challenge`, {
            jwt: f.oldJwt, body: {},
        }), 'challenge existing factor');
        await read(await f.direct(`factors/${factor.id}/verify`, {
            jwt: f.oldJwt, body: { challenge_id: challenge.id, code: await f.codeFor(factor.totp.secret) },
        }), 'enable existing factor');
        existing = factor;
        check((await grant(true)).ok, 'reviewer grant unavailable');
        await sql(`INSERT INTO public.passkey_recovery_grants VALUES(${id},'${f.admin}');`);
        const race = await Promise.all([approve(f.managerJwt, unit), approve(f.adminJwt, unit)]);
        check(race.filter(item => item.ok).length === 1,
            'approval race must have one winner (' + race.map(item => item.status).join(', ') + ')');
    } else {
        await sql(`UPDATE public.organization_users SET is_admin=false WHERE organization=${id} AND "user"='${f.admin}';`);
        check((await approve(f.fallbackJwt, null)).ok, 'operator could not recover last administrator');
    }
    check(await sql(`SELECT count(*) FROM auth.webauthn_credentials WHERE user_id='${target}';`) === '0' &&
        await f.decision(f.oldJwt, false, id) === 'invalid_session', 'approval retained old access');
    const link = { organization: id, token: await mail('REPLACE') };
    const recover = () => broker('passkey/registration/recover', link);
    await sql(`UPDATE public.account_mfa_recovery_holds SET replacement_expires_at=now()-interval '1 minute'
        WHERE user_id='${target}';
        UPDATE public.passkey_recovery_challenges SET sent_at=sent_at-interval '2 minutes' WHERE target='${target}';`);
    await advanceMailWindow();
    check(!(await recover()).ok, 'expired replacement link was accepted');
    check((await request()).ok && await confirm(await mail('CONFIRM')), 'new confirmation did not resume approved recovery');
    const renewed = await mail('REPLACE');
    check(link.token !== renewed && !(await recover()).ok, 'old replacement link still usable');
    link.token = renewed;
    const held = await read(await recover(), 'restricted session');
    check(!held.refresh_token && !(await recover()).ok && await f.decision(held.token, false, id) === 'account_recovery',
        'replacement link allowed replay or unrestricted login');
    const codeVerifier = randomSecret();
    const startBody = {
        ...channel, method: 'passkey', codeChallenge: await hash(codeVerifier), inPlace: true, recoveryCode: held.recoveryCode,
    };
    if (existing) {
        const path = 'factors/' + existing.id;
        const factorOperation = (suffix: string, jwt: string, body: object = {}) =>
            fetch(f.gateway + '/auth/v1/' + path + '/' + suffix, {
                method: 'POST', headers: { Origin: origin, 'Content-Type': 'application/json', Authorization: 'Bearer ' + jwt },
                body: JSON.stringify(body),
            });
        const passwordJwt = await f.passwordSignIn();
        check(!(await factorOperation('challenge', passwordJwt)).ok &&
            !(await broker('mfa/registration/start', startBody, passwordJwt)).ok,
            'unbound password session gained recovery access');
        check(!(await broker('mfa/registration/start', startBody, held.token)).ok,
            'the approved link bypassed an existing factor');
        const challenge = await read(await factorOperation('challenge', held.token), 'recovery factor challenge');
        const upgraded = await read(await factorOperation('verify', held.token, {
            challenge_id: challenge.id, code: await f.codeFor(existing.totp.secret),
        }), 'recovery factor verification');
        check(await f.decision(upgraded.access_token, false, id) === 'account_recovery' &&
            !(await broker('mfa/registration/start', startBody, held.token)).ok,
            'MFA unlocked the account or left a stale AAL1 token active');
        held.token = upgraded.access_token;
    }
    const start = await read(await broker('mfa/registration/start', startBody, held.token), 'registration start');
    const receipt = await read(await broker('mfa/registration/claim', {
        organization: id, method: 'passkey', codeVerifier, code: new URL(start.callback).searchParams.get('mfa_code'), recovery: true,
    }, held.token), 'registration claim');
    const scope = { receipt: receipt.id, recovery: true };
    const creation = await read(await broker('passkey/registration/options', scope, held.token), 'replacement options');
    check((await broker('passkey/registration/verify', { ...scope, challengeId: creation.challenge_id,
        credential: await f.ceremony('create', creation.options) }, held.token)).ok, 'replacement registration');
    check(await f.decision(held.token, false, id) === 'invalid_session', 'registration session survived completion');
    if (existing) {
        check(await sql(`SELECT count(*) FROM auth.mfa_factors WHERE user_id='${target}' AND status='verified'
            AND factor_type='totp';`) === '1', 'recovery deleted the working factor');
    }
    const verifier = randomSecret();
    const options = await read(await broker('passkey/sign-in/options', {
        ...channel, codeChallenge: await hash(verifier),
    }), 'new sign-in options');
    const verified = await read(await broker('passkey/sign-in/verify', {
        challengeId: options.challenge_id, credential: await f.ceremony('get', options.options),
    }), 'new sign-in challenge');
    const login = await read(await broker('passkey/sign-in/exchange', {
        clientId: channel.clientId, organization: id, codeVerifier: verifier, code: new URL(verified.callback).searchParams.get('passkey_code'),
    }), 'new passkey sign-in');
    check(login.userId === target && await f.decision(login.session.access_token, false, id) === 'allowed',
        'new sign-in failed');
    await sql(`UPDATE public.organizations SET data=data-'UNIT_PASSKEYS_ENABLED' WHERE id=${id};`);
}
