import { isIP } from 'node:net';
import { DOMAIN_SCOPES, READ_SCOPE, MCP_SCOPES, MCP_PERSONAL_DATA_SCOPES, ORDER_CONTACTS_SCOPE, PARTICIPANT_DATA_SCOPE, WEBHOOK_BUYER_DATA_SCOPE, validPermissions } from '../../../../packages/festapp_contracts/mcp-permissions.mjs';

export const LIVE_WIDGET_CLIENT_ID = 'festapp-live-widget';
const liveWidgetScopes = new Set([READ_SCOPE, 'festapp:people:read', 'festapp:forms:read', 'festapp:orders:read', ORDER_CONTACTS_SCOPE, PARTICIPANT_DATA_SCOPE]);
const liveWidgetOperations = new Set(['access.inspect', 'profiles.list', 'forms.list', 'orders.registrationProducts']);

// The widget's connection identifies exactly one event, including on refresh.
export function clientAllowsSelection(clientId, access) {
    if (clientId !== LIVE_WIDGET_CLIENT_ID) return true;
    return (access?.type === 'occasions' || (access?.type === 'selection' && access.units?.length === 0)) &&
        Array.isArray(access.occasionIds) && access.occasionIds.length === 1 &&
        Number.isSafeInteger(access.occasionIds[0]) && access.occasionIds[0] > 0;
}

export const API_SUMMARY_OPERATIONS = Object.freeze(['context.inspect','access.inspect','orders.report','orders.list','orders.inspect']);

export { DOMAIN_SCOPES } from '../../../../packages/festapp_contracts/mcp-permissions.mjs';

export function validScopeCeiling(scopes) {
    return scopes.includes(READ_SCOPE) && new Set(scopes).size === scopes.length &&
        scopes.every(s => DOMAIN_SCOPES.includes(s)) && validPermissions(scopes.filter(s => MCP_SCOPES.includes(s)));
}

export function validRedirect(uri, applicationType, { local = false, allowLocalhost = false } = {}) {
    let u;
    try { u = new URL(uri); } catch { return false; }
    if (u.username || u.password || u.search || u.hash || /[\s\\]/u.test(uri)) return false;
    if (applicationType === 'native' && u.hostname === 'localhost') {
        // Only protected static registrations opt in and contribute to form-action CSP.
        return allowLocalhost && u.protocol === 'http:' && uri === u.href && !/[?#@]/u.test(uri);
    }
    const loopback = u.protocol === 'http:' && ['127.0.0.1', '[::1]'].includes(u.hostname);
    return applicationType === 'native' ? loopback : u.protocol === 'https:' || (local && loopback);
}

export function validMetadataOrigin(origin) {
    let u;
    try { u = new URL(origin); } catch { return false; }
    return u.protocol === 'https:' && u.origin === origin && !isIP(u.hostname.replace(/^\[|\]$/g, '')) &&
        u.hostname !== 'localhost' && !u.hostname.endsWith('.localhost') && !u.hostname.endsWith('.local');
}

/** The SDK validates metadata identity, fetch safety, caching and exact callbacks.
 * This policy alone owns Festapp's trust, data projection and scope ceiling.
 * Resolve it again on every grant use, including after configuration changes. */
export function clientPolicy(config, clientId) {
    const registered = config.clients.find(c => c.id === clientId);
    if (registered?.id === LIVE_WIDGET_CLIENT_ID) {
        return { ...registered,
            allowedScopes: (registered.allowedScopes ?? []).filter(scope => liveWidgetScopes.has(scope)),
            allowedOperations: (registered.allowedOperations ?? []).filter(operation => liveWidgetOperations.has(operation)),
        };
    }
    if (registered) return registered;
    const policy = config.clientMetadataDocuments;
    if (!policy || typeof clientId !== 'string' || clientId.length > 200 || /[\s\\]/u.test(clientId)) return undefined;
    let url;
    try { url = new URL(clientId); } catch { return undefined; }
    if (url.protocol !== 'https:' || url.username || url.password || url.hash || url.pathname === '/' ||
        !policy.allowedOrigins.includes(url.origin)) return undefined;
    return { id: clientId, name: clientId, applicationType: 'native',
        dataProfile: policy.dataProfile, allowedScopes: policy.allowedScopes };
}

export function clientAllowsScopes(config, clientId, scopes) {
    const client = clientPolicy(config, clientId);
    return Boolean(client && scopes?.every(s => ['openid', 'offline_access'].includes(s) ||
        (DOMAIN_SCOPES.includes(s) &&
            (s !== WEBHOOK_BUYER_DATA_SCOPE || client.transports?.includes('api')) &&
            (!MCP_PERSONAL_DATA_SCOPES.includes(s) || (client.dataProfile === 'operator' &&
                config.clients.some(registered => registered.id === clientId) && client.allowedScopes?.includes(s))) &&
            (!client.allowedScopes || client.allowedScopes.includes(s)))));
}

export function allowsMetadataFetch(config, clientId) {
    return !config.clients.some(c => c.id === clientId) && Boolean(clientPolicy(config, clientId));
}

export function allowsMetadataClient(config, client) {
    return allowsMetadataFetch(config, client.clientId) && client.applicationType === 'native' &&
        client.tokenEndpointAuthMethod === 'none' && client.responseTypes?.length === 1 && client.responseTypes[0] === 'code' &&
        client.grantTypes?.includes('authorization_code') && client.grantTypes.every(t => ['authorization_code', 'refresh_token'].includes(t)) &&
        client.redirectUris?.length > 0 && client.redirectUris.length <= 4 &&
        client.redirectUris.every(uri => validRedirect(uri, 'native')) &&
        (!client.scope || clientAllowsScopes(config, client.clientId, client.scope.split(' ')));
}
