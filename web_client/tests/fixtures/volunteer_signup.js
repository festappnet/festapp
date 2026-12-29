import { AppConfig } from '../../src/app_config.js';
import { LocalizationService } from '../../src/services/localization_service.js';
import { RouterService } from '../../src/services/router_service.js';
import { SupabaseService } from '../../src/services/supabase_service.js';

AppConfig.organization = 3;
LocalizationService.currentLocale = 'cs';
LocalizationService.translations = await (await fetch('/test-translations.json')).json();
const actor = { id: 'test-volunteer' };
const shift = {
    id: 'test-shift', title: 'Příprava pódia', type: 'Technika', place: 'Hlavní sál',
    start: '2027-10-24T08:00:00Z', end: '2027-10-24T10:00:00Z',
    description: 'Připravíte židle.', difficulty: 'hard', points: 2, available: 1, mine: false,
};
window.commandIds = [];
const client = {
    auth: {
        getSession: async () => ({ data: { session: { user: actor } } }),
        onAuthStateChange: () => ({ data: { subscription: { unsubscribe() {} } } }),
    },
    async rpc(name, args) {
        if (args.p_organization !== 3 || args.p_link !== 'podzimni_slavnosti') {
            throw new Error('Public route did not preserve the scoped occasion link');
        }
        if (name === 'get_public_volunteer_signup') return {
            data: { title: 'Podzimní slavnosti', timezone: 'Europe/Prague', open: true,
                eligible: true, target: 4, shifts: [shift] },
        };
        if (name !== 'change_volunteer_signup') throw new Error('Unexpected RPC: ' + name);
        window.commandIds.push(args.p_command_id);
        if (window.commandIds.length === 1) return { error: { message: 'lost response' } };
        shift.mine = args.p_join;
        shift.available = shift.mine ? 0 : 1;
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
