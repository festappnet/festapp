import { connectionChoice } from './connection-choice.mjs';
import { z } from 'zod';
import { verifySelection } from '../operations/access.mjs';
import { check } from '../errors.mjs';
import { MCP_PERSONAL_DATA_SCOPES, permissionsForConsent } from '../../../../packages/festapp_contracts/mcp-permissions.mjs';
import { MCP_SCOPES, verifyPermissions } from './config.mjs';

const consent = z.strictObject({ consentVersion: z.literal(2), connection: connectionChoice.optional(), selection: z.unknown(), permissions: z.array(z.string()).max(MCP_SCOPES.length),
    sensitivePermissions: z.array(z.enum(MCP_PERSONAL_DATA_SCOPES)).max(MCP_PERSONAL_DATA_SCOPES.length).optional() });

export function personalDataSelectionAllowed(access, permissions) {
    return !permissions.some(scope => MCP_PERSONAL_DATA_SCOPES.includes(scope)) ||
        access?.type === 'occasions' ||
        (access?.type === 'selection' && Array.isArray(access.units) && access.units.length === 0);
}

/** The existing Edge exchange transports this opaque consent. Only the issuer
 * interprets membership and functional permissions or persists a delegation. */
export function verifyConsent(raw, available, canCreate, requestedPermissions) {
    if (raw?.consentVersion !== undefined) {
        const parsed = consent.safeParse(raw);
        check(parsed.success, 'FORBIDDEN');
        const selected = verifySelection(parsed.data.selection, available, canCreate);
        const approved = verifyPermissions(parsed.data.permissions, requestedPermissions);
        const sensitive = parsed.data.sensitivePermissions ?? [];
        check(sensitive.every(scope => approved.includes(scope)), 'FORBIDDEN');
        const permissions = permissionsForConsent(approved, 'requested', sensitive);
        check(personalDataSelectionAllowed(selected, permissions), 'FORBIDDEN');
        return { connection: parsed.data.connection, selected, permissions };
    }
    return { selected: verifySelection(raw, available, canCreate), permissions: [] };
}
