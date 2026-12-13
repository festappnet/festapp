/** Functional delegation contract shared by issuer and tenant consent UI.
 * Adding a scope never expands an already issued grant or token. */
export const PARTICIPANT_DATA_SCOPE = 'festapp:participant-data:read';
export const FEEDBACK_DATA_SCOPE = 'festapp:feedback-personal-data:read';
export const WEBHOOK_BUYER_DATA_SCOPE = 'festapp:webhook-buyer-data:send';
export const ORDER_CONTACTS_SCOPE = 'festapp:order-contacts:read';
export const MCP_PERMISSIONS = Object.freeze({
    'festapp:information:read': {label:'informationRead',operations:['information.list','information.inspect','songs.list','songs.inspect'],requires:[]},
    'festapp:information:write': {label:'informationWrite',operations:['information.save','songs.save'],requires:['festapp:information:read']},
    'festapp:webhooks:read': {label:'webhooksRead',operations:['webhooks.list','webhooks.deliveries'],requires:['festapp:orders:read']},
    [WEBHOOK_BUYER_DATA_SCOPE]: {label:'webhookBuyerDataSend',operations:[],requires:['festapp:webhooks:write'],
        personalData:true, requiredBy:['webhooks.create','webhooks.update','webhooks.redeliver']},
    'festapp:webhooks:write': {label:'webhooksWrite',operations:['webhooks.create','webhooks.update','webhooks.delete','webhooks.test','webhooks.redeliver','webhooks.rotate_secret'],requires:['festapp:webhooks:read']},
    'festapp:history:delete': {label:'historyDelete',operations:['history.delete'],requires:['festapp:order-history:read']},
    'festapp:orders:delete': {label:'ordersDelete',operations:['orders.deletion.inspect','orders.delete'],requires:['festapp:orders:read']},
    'festapp:lifecycle:read': {label:'lifecycleRead',operations:['lifecycle.inspect','lifecycle.pending','occasions.setup.inspect'],requires:[]},
    'festapp:lifecycle:write': {label:'lifecycleWrite',operations:['occasions.copy','occasions.delete','lifecycle.resume'],requires:['festapp:lifecycle:read']},
    'festapp:setup:finalize': {label:'setupFinalize',operations:['occasions.setup.finalize'],requires:['festapp:lifecycle:read']},
    'festapp:units:delete': {label:'unitsDelete',operations:['units.delete'],requires:[]},
    'festapp:quotes:read': {label:'quotesRead',operations:['units.quotes.list'],requires:[]},
    'festapp:quotes:write': {label:'quotesWrite',operations:['units.quotes.save','units.quotes.delete'],requires:['festapp:quotes:read']},
    'festapp:legal:read': {label:'legalRead',operations:['units.legal.inspect'],requires:[]},
    'festapp:legal:write': {label:'legalWrite',operations:['units.legal.save','units.legal.submit'],requires:['festapp:legal:read']},
    'festapp:banks:read': {label:'banksRead',operations:['banks.list','banks.candidates','banks.status','banks.operations','banks.observations'],requires:[]},
    'festapp:bank-users:read': {label:'bankUsersRead',operations:['banks.users'],requires:['festapp:banks:read']},
    'festapp:banks:write': {label:'banksWrite',operations:['banks.save','banks.link','banks.user','banks.sync','banks.suspend','banks.resume'],requires:['festapp:banks:read']},
    'festapp:cards:read': {label:'cardsRead',operations:['cards.status','cards.disconnectImpact'],requires:[]},
    'festapp:cards:write': {label:'cardsWrite',operations:['cards.pause','cards.disconnect'],requires:['festapp:cards:read']},
    'festapp:refund-decisions:read': {label:'refundDecisionsRead',operations:['cards.refund.inspect'],requires:['festapp:orders:read']},
    'festapp:refund-decisions:write': {label:'refundDecisionsWrite',operations:['cards.refund.decide'],requires:['festapp:refund-decisions:read']},
    'festapp:history:read': {label:'historyRead',operations:['history.commits','history.commit','history.activity'],requires:[]},
    'festapp:order-history:read': {label:'orderHistoryRead',operations:['history.orders','history.email'],requires:['festapp:orders:read']},
    [FEEDBACK_DATA_SCOPE]: {label:'feedbackPersonalRead',operations:[],requires:['festapp:feedback:read'],personalData:true},
    'festapp:feedback:read': {label:'feedbackRead',operations:['feedback.list'],requires:[]},
    'festapp:report-exports:read': {label:'reportExportsRead',operations:['reports.export'],requires:['festapp:orders:read']},
    'festapp:export-people:read': {label:'peopleExportsRead',operations:['exports.people'],requires:['festapp:people:read']},
    'festapp:export-orders:read': {label:'orderExportsRead',operations:['exports.orders'],requires:['festapp:orders:read']},
    'festapp:export-events:read': {label:'programExportsRead',operations:['exports.events'],requires:['festapp:program:read']},
    'festapp:export-places:read': {label:'mapExportsRead',operations:['exports.places'],requires:['festapp:map:read']},
    'festapp:export-speakers:read': {label:'speakerExportsRead',operations:['exports.speakers'],requires:['festapp:speakers:read']},
    'festapp:export-feedback:read': {label:'feedbackExportsRead',operations:['exports.feedback'],requires:['festapp:feedback:read']},
    'festapp:program:read': {label:'programRead',operations:["events.list","events.inspect","events.roles","exclusiveGroups.list","exclusiveGroups.inspect"],requires:[]},
    'festapp:program:write': {label:'programWrite',operations:["events.save","events.delete","exclusiveGroups.save","exclusiveGroups.delete","images.upload"],requires:['festapp:program:read']},
    'festapp:map:read': {label:'mapRead',operations:["places.list","places.inspect","places.icons","placeTypes.list","placeTypes.inspect","paths.list","paths.inspect"],requires:[]},
    'festapp:map:write': {label:'mapWrite',operations:["places.save","places.delete","places.move","placeTypes.save","placeTypes.delete","paths.save","paths.delete"],requires:['festapp:map:read']},
    'festapp:speakers:read': {label:'speakersRead',operations:["speakers.list","speakers.inspect","topics.list","topics.inspect","eventSpeakers.inspect","counseling.list"],requires:[]},
    'festapp:speakers:write': {label:'speakersWrite',operations:["speakers.save","speakers.delete","topics.save","topics.delete","eventSpeakers.save","counseling.createSlots","counseling.deleteEmptySlots","counseling.deleteSlot"],requires:['festapp:speakers:read']},
    'festapp:activities:read': {label:'activitiesRead',operations:["activities.inspect"],requires:[]},
    'festapp:activities:write': {label:'activitiesWrite',operations:["activities.saveDraft","activities.discardDraft","activities.publish"],requires:['festapp:activities:read']},
    'festapp:services:read': {label:'servicesRead',operations:["services.list"],requires:[]},
    'festapp:services:write': {label:'servicesWrite',operations:["services.create","services.update","services.delete"],requires:['festapp:services:read']},
    'festapp:attendance:write': {label:'attendanceWrite',operations:['attendance.set'],requires:['festapp:program:read']},
    'festapp:scanner:read': {label:'scannerRead',operations:['scanner.inspect'],requires:[]},
    'festapp:scanner:admit': {label:'scannerAdmit',operations:['scanner.admit'],requires:['festapp:scanner:read']},
    'festapp:blueprints:read': {label:'blueprintsRead',operations:['blueprints.list','blueprints.inspect','blueprints.validate','blueprints.fonts'],requires:[]},
    'festapp:blueprints:write': {label:'blueprintsWrite',operations:['blueprints.save','blueprints.prepare_text'],requires:['festapp:blueprints:read']},
    'festapp:ticket-artwork:preview': {label:'ticketArtworkPreview',operations:['ticket_layouts.preview'],requires:[]},
    'festapp:ticket-artwork:write': {label:'ticketArtworkWrite',operations:['ticket_layouts.save','ticket_layouts.pending','ticket_layouts.resume'],requires:['festapp:ticket-artwork:preview']},
    [PARTICIPANT_DATA_SCOPE]: {label:'participantDataRead',operations:[],requires:['festapp:people:read'],personalData:true},
    'festapp:people:read': {label:'peopleRead',operations:['profiles.list','profiles.inspect'],requires:[]},
    'festapp:people:write': {label:'peopleWrite',operations:['profiles.create','profiles.save','profiles.delete','profiles.import','profiles.importTickets'],requires:['festapp:people:read']},
    'festapp:people:roles': {label:'peopleRoles',operations:['profiles.roles'],requires:['festapp:people:read']},
    'festapp:groups:read': {label:'groupsRead',operations:['groups.list','groups.inspect'],requires:[]},
    'festapp:groups:write': {label:'groupsWrite',operations:['groups.save','groups.delete','groups.addMembers','groups.replaceAssignments'],requires:['festapp:groups:read']},
    'festapp:unit-people:read': {label:'unitPeopleRead',operations:['units.people.list'],requires:[]},
    'festapp:unit-people:write': {label:'unitPeopleWrite',operations:['units.people.create','units.people.profile'],requires:['festapp:unit-people:read']},
    'festapp:unit-people:roles': {label:'unitPeopleRoles',operations:['units.people.roles'],requires:['festapp:unit-people:read']},
    'festapp:unit-people:revoke': {label:'unitPeopleRevoke',operations:['units.people.revoke'],requires:['festapp:unit-people:read']},
    'festapp:occasion-settings:read': {label:'occasionSettingsRead',operations:['occasions.settings.inspect','occasions.game.inspect'],requires:[]},
    'festapp:occasion-settings:write': {label:'occasionSettingsWrite',operations:['occasions.settings.save','occasions.publicLink','occasions.setPublicLink','occasions.game.save'],requires:['festapp:occasion-settings:read']},
    'festapp:unit-settings:read': {label:'unitSettingsRead',operations:['units.settings.inspect','units.appLanding.inspect','units.websiteConsent.inspect','units.websiteConsent.export','units.measurementApproval.inspect','units.metaCapiApproval.inspect'],requires:[]},
    'festapp:unit-settings:write': {label:'unitSettingsWrite',operations:['units.settings.save','units.appLanding.save'],requires:['festapp:unit-settings:read']},
    'festapp:unit-website-consent:write': {label:'unitWebsiteConsentWrite',operations:['units.websiteConsent.probeComplianz','units.websiteConsent.save','units.websiteConsent.disable'],requires:['festapp:unit-settings:read']},
    // Separate from settings writes: requests email every organization administrator,
    // and the Meta CAPI request is organization-wide. Existing grants do not include it.
    'festapp:unit-approvals:request': {label:'unitApprovalsRequest',operations:['units.measurementApproval.request','units.metaCapiApproval.request'],requires:['festapp:unit-settings:read']},
    'festapp:forms:read': { label: 'formsRead', operations: ['forms.list','forms.inspect','forms.measurement.inspect'], requires: [] },
    'festapp:forms:write': { label: 'formsWrite', operations: ['forms.publicLink','forms.embedCode','forms.setPublicLink','forms.paymentOptions','forms.create','forms.save','forms.duplicate','forms.delete'], requires: ['festapp:forms:read'] },
    'festapp:email-templates:read': { label: 'emailTemplatesRead', operations: ['email_templates.list','email_templates.inspect','email_templates.banner.inspect','email_templates.preview'], requires: [] },
    'festapp:email-templates:write': { label: 'emailTemplatesWrite', operations: ['email_templates.change','email_templates.banner.change'], requires: ['festapp:email-templates:read'] },
    'festapp:orders:create': {label:'ordersCreate',operations:['forms.previewOrder','forms.createOrder'],requires:['festapp:orders:read','festapp:forms:read']},
    'festapp:waitlist:accept': {label:'waitlistAccept',operations:['waitlist.previewAccept','waitlist.accept'],requires:['festapp:waitlist:write','festapp:orders:create']},
    'festapp:waitlist:read': {label:'waitlistRead',operations:['waitlist.detail'],requires:['festapp:orders:read']},
    'festapp:waitlist:write': {label:'waitlistWrite',operations:['waitlist.proposal','waitlist.send','waitlist.cancel','waitlist.decline','waitlist.withdraw'],requires:['festapp:waitlist:read','festapp:orders:read']},
    'festapp:orders:read': { label: 'ordersRead', operations: ['orders.report', 'orders.list', 'orders.inspect', 'orders.contribution.inspect', 'orders.productUnits', 'orders.registrationProducts'], requires: [] },
    [ORDER_CONTACTS_SCOPE]: { label: 'orderContactsRead', operations: ['orders.contacts'], requires: ['festapp:orders:read'], personalData: true },
    'festapp:order-responses:read': { label: 'orderResponsesRead', operations: ['orders.responses'], requires: ['festapp:orders:read'], personalData: true },
    'festapp:orders:write': { label: 'ordersWrite', operations: ['orders.update', 'orders.cancel'], requires: ['festapp:orders:read'] },
    'festapp:payments:write': { label: 'paymentsWrite', operations: ['orders.mark_paid', 'payments.record'], requires: ['festapp:orders:read'] },
    'festapp:tickets:send': { label: 'ticketsSend', operations: ['orders.send_tickets'], requires: ['festapp:orders:read'] },
    'festapp:seats:read': { label: 'seatsRead', operations: ['seats.list'], requires: [] },
    'festapp:seats:release-holds': { label: 'seatsReleaseHolds', operations: ['seats.preview_release','seats.release_holds'], requires: ['festapp:seats:read'] },
    'festapp:seats:create-orders': { label: 'seatsCreateOrders', operations: ['seats.preview_order','seats.create_order'], requires: ['festapp:seats:read','festapp:orders:read'] },
    'festapp:seats:cancel-tickets': { label: 'seatsCancelTickets', operations: ['seats.preview_cancel','seats.cancel_tickets'], requires: ['festapp:seats:read','festapp:orders:read'] },
    'festapp:seats:swap': { label: 'seatsSwap', operations: ['seats.preview_swap','seats.swap'], requires: ['festapp:seats:read','festapp:orders:read'] },
    'festapp:seats:block': { label: 'seatsBlock', operations: ['seats.preview_block','seats.block'], requires: ['festapp:seats:read'] },
    'festapp:inventory:read': { label: 'inventoryRead', operations: ['inventory.pools.list','inventory.contexts.list','inventory.pools.inspect','inventory.resources.list','inventory.spots.list','inventory.slots.list'], requires: [] },
    'festapp:inventory:write': { label: 'inventoryWrite', operations: ['inventory.change','inventory.assignments.save'], requires: ['festapp:inventory:read'] },
    'festapp:standing-inventory:write': { label: 'standingInventoryWrite', operations: ['inventory.prepare_standing'], requires: ['festapp:products:read'] },
    'festapp:product-schedules:read': { label: 'productSchedulesRead', operations: ['product_schedules.list'], requires: ['festapp:products:read'] },
    'festapp:product-schedules:write': { label: 'productSchedulesWrite', operations: ['product_schedules.change'], requires: ['festapp:products:read', 'festapp:product-schedules:read'] },
    'festapp:product-options:read': { label: 'productOptionsRead', operations: ['products.options'], requires: ['festapp:products:read'] },
    'festapp:products:read': { label: 'productsRead', operations: ['products.list'], requires: [] },
    'festapp:products:write': { label: 'productsWrite', operations: ['products.save', 'products.delete'], requires: ['festapp:products:read'] },
});
export const MCP_SCOPES = Object.freeze(Object.keys(MCP_PERMISSIONS));
// These names are existing external OAuth contracts, shared by every host.
export const READ_SCOPE = 'festapp:ticket-layouts:read';
export const CREATE_SCOPE = 'festapp:occasions:create';
export const DOMAIN_SCOPES = Object.freeze([READ_SCOPE, CREATE_SCOPE, ...MCP_SCOPES]);
export const READ_OPERATIONS = Object.freeze(['context.inspect', 'access.inspect', 'ticket_layouts.inspect']);
export const DELEGATED_OPERATIONS = Object.freeze([...new Set([...READ_OPERATIONS, 'occasions.create',
    ...Object.values(MCP_PERMISSIONS).flatMap(permission => permission.operations)])]);
export function scopesForOperation(operation) {
    if (READ_OPERATIONS.includes(operation)) return [READ_SCOPE];
    if (operation === 'occasions.create') return [READ_SCOPE, CREATE_SCOPE];
    const scope = MCP_SCOPES.find(s => MCP_PERMISSIONS[s].operations.includes(operation));
    if (!scope) return null; // Unknown hosted operations must fail closed.
    const required = new Set([READ_SCOPE]);
    const include = s => { MCP_PERMISSIONS[s].requires.forEach(include); required.add(s); };
    include(scope);
    if(['occasions.copy','occasions.setup.finalize'].includes(operation))required.add(CREATE_SCOPE);
    return [...required];
}
export function validPermissions(permissions) {
    return Array.isArray(permissions) && permissions.every(p => Object.hasOwn(MCP_PERMISSIONS, p) &&
        MCP_PERMISSIONS[p].requires.every(required => permissions.includes(required)));
}

// Consent presets narrow the client's request. Account authorization remains
// owned by the shared domain operations; presets never add a permission.
export const MCP_PERSONAL_DATA_SCOPES = Object.freeze(MCP_SCOPES.filter(scope => MCP_PERMISSIONS[scope].personalData));
// Keep the released HTTP v1 operation signatures stable. Runtime and MCP
// discovery additionally enforce explicitly approved disclosure permissions.
export function delegatedScopesForOperation(operation) {
    const scopes = scopesForOperation(operation);
    return scopes && [...scopes, ...MCP_PERSONAL_DATA_SCOPES.filter(scope =>
        MCP_PERMISSIONS[scope].requiredBy?.includes(operation))];
}
export const DEFAULT_DOMAIN_SCOPES = Object.freeze(DOMAIN_SCOPES.filter(scope => !MCP_PERSONAL_DATA_SCOPES.includes(scope)));
export const MCP_CONSENT_MODES = Object.freeze(['requested', 'read-only', 'basic']);
export function permissionsForConsent(requested, mode = 'requested', sensitive = []) {
    if (!MCP_CONSENT_MODES.includes(mode) || !validPermissions(requested) ||
        !Array.isArray(sensitive) || sensitive.some(scope => !MCP_PERSONAL_DATA_SCOPES.includes(scope) || !requested.includes(scope)))
        throw new Error('INVALID_CONSENT_MODE');
    return requested.filter(scope =>
        (mode === 'requested' || (mode === 'read-only' && scope.endsWith(':read'))) &&
        (!MCP_PERSONAL_DATA_SCOPES.includes(scope) || sensitive.includes(scope)));
}
