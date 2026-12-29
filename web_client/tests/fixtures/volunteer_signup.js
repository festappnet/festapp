import { AppConfig } from '../../src/app_config.js';
import { LocalizationService } from '../../src/services/localization_service.js';
import { RouterService } from '../../src/services/router_service.js';
import { SupabaseService } from '../../src/services/supabase_service.js';
import '../../src/theme_config.css';

AppConfig.organization = 3;
LocalizationService.currentLocale = 'cs';
LocalizationService.translations = await (await fetch('/test-translations.json')).json();
const state = new URLSearchParams(location.search).get('state');
const actor = state === 'guest' ? null : { id: 'test-volunteer' };
const shift = {
    id: 'test-shift', title: 'Příprava pódia', type: 'Technika', place: 'Hlavní sál',
    start: '2027-10-24T08:00:00Z', end: '2027-10-24T10:00:00Z',
    description: 'Připravíte židle.', difficulty: 'hard', points: 2, available: 1, mine: false,
};
const offers = state === 'multiple' ? [
    shift,
    { ...shift, id: 'welcome', title: 'Vítání účastníků na registračním místě', type: 'Registrace',
        place: 'Informační centrum u hlavního vstupu', available: 2,
        description: 'Přivítáte návštěvníky a poradíte jim, kudy na program.',
        start: '2027-10-24T11:00:00Z', end: '2027-10-24T12:15:00Z', difficulty: 'light', points: 1 },
    { ...shift, id: 'cleanup', title: 'Závěrečný úklid', type: 'Zázemí', available: 0,
        description: 'Po skončení programu společně uklidíte sál.',
        start: '2027-10-25T13:00:00Z', end: '2027-10-25T14:00:00Z' },
] : state === 'closed' ? [] : [shift];
let completeLoad;
if (state === 'loading') {
    completeLoad = new Promise(resolve => { window.completeVolunteerLoad = resolve; });
}
window.commandIds = [];
let failNextRead = false;
const client = {
    auth: {
        getSession: async () => ({ data: { session: actor ? { user: actor } : null } }),
        onAuthStateChange: () => ({ data: { subscription: { unsubscribe() {} } } }),
    },
    async rpc(name, args) {
        if (args.p_organization !== 3 || args.p_link !== 'podzimni_slavnosti') {
            throw new Error('Public route did not preserve the scoped occasion link');
        }
        if (name === 'get_public_volunteer_signup') {
            if (completeLoad) await completeLoad;
            if (state === 'error' || failNextRead) {
                failNextRead = false;
                return { error: { message: 'unavailable' } };
            }
            const data = state === 'private' ? { personalLinkRequired: true } : {
                title: 'Podzimní slavnosti',
                timezone: 'Europe/Prague',
                open: state !== 'closed',
                eligible: actor !== null && state !== 'ineligible',
                target: state === 'multiple' ? null : 4,
                shifts: offers,
            };
            return { data };
        }
        if (name !== 'change_volunteer_signup') throw new Error('Unexpected RPC: ' + name);
        window.commandIds.push(args.p_command_id);
        if (window.commandIds.length === 1) return { error: { message: 'lost response' } };
        shift.mine = args.p_join;
        shift.available = shift.mine ? 0 : 1;
        if (state === 'confirmed-read-error') failNextRead = true;
        return { data: { status: 'applied', data: {} } };
    },
};
SupabaseService.getClient = () => client;
SupabaseService.getGuestClient = () => ({
    async rpc(name, args) {
        if (args.p_token !== 'ab'.repeat(32)) return { data: null };
        if (name === 'get_volunteer_signup_by_link') {
            const result = await client.rpc('get_public_volunteer_signup', args);
            return { data: { ...result.data, linkId: 'invited-volunteer' } };
        }
        if (name !== 'change_volunteer_signup_by_link') throw new Error('Unexpected guest RPC');
        return client.rpc('change_volunteer_signup', args);
    },
});
await RouterService.handleInitialLoad();
RouterService.initPopStateListener();
