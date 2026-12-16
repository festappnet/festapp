import { acquireProcessLock, rejectLegacyLock } from './process-lock.mjs';
import { join } from 'node:path';
import { createClient } from '@supabase/supabase-js';
import { verifiedSessionAssurance } from './assurance.mjs';
import {
    configHome,
    digest,
    boundedFetch,
    verifyActivation,
} from '../context/profile.mjs';
import { check, OperationError, upstream } from '../errors.mjs';

function authenticationError(error) {
    if (error && [400, 401].includes(Number(error.status))) {
        throw new OperationError('AUTHENTICATION_REQUIRED');
    }
    upstream(error);
}

// The same string can be a public email or an internal sign-in address.
function organizationSignInEmail(email, organizationId, canonicalEmail) {
    const address = email.trim().toLowerCase();
    const prefix = `${organizationId}+`;
    if (!canonicalEmail) return prefix + address;
    check(address.startsWith(prefix) && address.length > prefix.length, 'AUTHENTICATION_REQUIRED');
    return address;
}

export class KeychainStore {
    async entry(binding) {
        check(process.platform === 'darwin', 'SECURE_STORAGE_UNAVAILABLE');
        const { AsyncEntry } = await import('@napi-rs/keyring');
        return new AsyncEntry('net.festapp.operator.v1', binding);
    }
    async read(binding) {
        try {
            const value = await (
                await this.entry(binding)
            ).getPassword(AbortSignal.timeout(10000));
            return value ? JSON.parse(value) : null;
        } catch {
            throw new OperationError('SECURE_STORAGE_UNAVAILABLE');
        }
    }
    async write(binding, value) {
        try {
            await (
                await this.entry(binding)
            ).setPassword(JSON.stringify(value), AbortSignal.timeout(10000));
        } catch {
            throw new OperationError('SECURE_STORAGE_UNAVAILABLE');
        }
    }
    async remove(binding) {
        try {
            await (
                await this.entry(binding)
            ).deletePassword(AbortSignal.timeout(10000));
        } catch {
            throw new OperationError('SECURE_STORAGE_UNAVAILABLE');
        }
    }
}
export class SessionOwner {
    constructor(
        profile,
        {
            store = new KeychainStore(),
            root = configHome(),
            fetchImpl = fetch,
            lockStrategy,
        } = {},
    ) {
        this.profile = profile;
        this.store = store;
        this.root = root;
        this.fetch = boundedFetch(fetchImpl);
        this.lockStrategy = lockStrategy ?? (async action => {
            await rejectLegacyLock(join(this.root, 'locks', this.profile.binding));
            const release = await acquireProcessLock(this.root, `profile-${digest(this.profile.binding)}.sqlite`, { timeoutMs: 10000 });
            try { return await action(); } finally { release(); }
        });
    }
    async locked(action) { return this.lockStrategy(action); }
    client(accessToken) {
        return createClient(
            this.profile.backendOrigin,
            this.profile.publicApiKey,
            {
                auth: {
                    persistSession: false,
                    autoRefreshToken: false,
                    detectSessionInUrl: false,
                },
                global: { fetch: this.fetch, ...(accessToken ? { headers: { Authorization: `Bearer ${accessToken}` } } : {}) },
            },
        );
    }
    async identity(client, expectedUser, accessToken, { withAssurance = false } = {}) {
        const { data, error } = await client.auth.getUser(accessToken);
        authenticationError(error);
        check(data.user, 'AUTHENTICATION_REQUIRED');
        if (expectedUser)
            check(data.user.id === expectedUser, 'AUTHENTICATION_REQUIRED');
        const assurance = await client.rpc('get_account_assurance_v1');
        upstream(assurance.error);
        check(!['mfa_required', 'proof_required', 'passkey_required', 'passkey_enrollment_required'].includes(assurance.data), 'MFA_REQUIRED');
        check(assurance.data !== 'invalid_session', 'AUTHENTICATION_REQUIRED');
        check(assurance.data !== 'account_recovery', 'FORBIDDEN');
        check(assurance.data === 'allowed', 'UPSTREAM_CONTRACT_FAILURE');
        const user = await client
            .from('user_info')
            .select('id,organization')
            .eq('id', data.user.id)
            .single();
        upstream(user.error);
        check(
            user.data?.id === data.user.id &&
                user.data.organization === this.profile.organizationId,
            'TARGET_MISMATCH',
        );
        return withAssurance ? { userId: data.user.id,
            authentication: verifiedSessionAssurance(accessToken, data.user, this.profile.backendOrigin) } : data.user.id;
    }
    // First-party proof is transient; the browser's refresh token is never adopted.
    async withAccessToken(accessToken, action) {
        check(typeof accessToken === 'string' && accessToken.length < 8192, 'AUTHENTICATION_REQUIRED');
        await verifyActivation(this.profile, this.fetch);
        const client = this.client(accessToken);
        const identity = await this.identity(client, undefined, accessToken, { withAssurance: true });
        return action(client, identity);
    }
    async adoptSession(session, expectedUser) {
        return this.locked(async () => {
            await verifyActivation(this.profile, this.fetch);
            check(session?.access_token && session?.refresh_token && expectedUser, 'AUTHENTICATION_REQUIRED');
            const client = this.client();
            const { data, error } = await client.auth.setSession(session);
            authenticationError(error);
            const userId = await this.identity(client, expectedUser);
            await this.store.write(this.profile.binding, { userId, refreshToken: data.session.refresh_token });
            return { userId };
        });
    }
    async login(email, password, { canonicalEmail = false } = {}) {
        return this.locked(async () => {
            await verifyActivation(this.profile, this.fetch);
            const client = this.client();
            const { data, error } = await client.auth.signInWithPassword({
                email: organizationSignInEmail(email, this.profile.organizationId, canonicalEmail),
                password,
            });
            authenticationError(error);
            check(data.session?.refresh_token, 'AUTHENTICATION_REQUIRED');
            const userId = await this.identity(client);
            await this.store.write(this.profile.binding, {
                userId,
                refreshToken: data.session.refresh_token,
            });
            return { userId };
        });
    }
    async authorized(action) {
        return this.locked(async () => {
            await verifyActivation(this.profile, this.fetch);
            const saved = await this.store.read(this.profile.binding);
            check(
                saved?.userId && saved?.refreshToken,
                'AUTHENTICATION_REQUIRED',
            );
            const client = this.client();
            const { data, error } = await client.auth.refreshSession({
                refresh_token: saved.refreshToken,
            });
            authenticationError(error);
            check(
                data.session?.refresh_token && data.user?.id === saved.userId,
                'AUTHENTICATION_REQUIRED',
            );
            // Preserve rotation even when a subsequent authorization/read is denied.
            await this.store.write(this.profile.binding, {
                userId: saved.userId,
                refreshToken: data.session.refresh_token,
            });
            const identity = await this.identity(client, saved.userId, data.session.access_token, { withAssurance: true });
            return action(client, { ...identity, profile: this.profile });
        });
    }
    async logout() {
        return this.locked(() => this.store.remove(this.profile.binding));
    }
}
