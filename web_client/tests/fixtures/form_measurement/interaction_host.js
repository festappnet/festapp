import { FormModel } from '../../../src/components/forms/form_models.js';
import { FormSession } from '../../../src/components/forms/form_session.js';
import { FormRenderer } from '../../../src/components/forms/form_renderer.js';
// Renderer and session are real. The dataLayer no longer has a form_start event;
// trusted first interaction still protects the draft, so it is recorded here.
const policy = {enabled:true, organization_allowed:true, runtime_supported:true, eligible:true, valid_for_seconds:60};
window.resetFixture = ({consent = true, restored = false} = {}) => {
    const fields = [
        {id: 1, type: 'email'},
        {id: 5, type: 'birth_date'},
        {id: 2, type: 'ticket', data: {max_tickets: 4}},
        {id: 3, type: 'name', is_ticket_field: true},
        {id: 4, type: 'select_one', is_ticket_field: true, data: {default_value: 'One', options: [{id: 1, value: 'One'}, {id: 2, value: 'Two'}]}},
    ];
    const model = new FormModel({fields, analytics: policy});
    model.data.analytics = policy;
    const session = new FormSession(model);
    if (restored) {
        session.addTicket({fields: [{_subFieldId: 3, name: 'Restored'}]});
        session.addTicket({fields: [{_subFieldId: 3, name: 'Second'}]});
    }
    window.sent = [];
    window.allowed = consent;
    let started = false;
    FormRenderer.render(document.querySelector('main'), session, model, false, {
        onInput: (event, form) => session.handleInput(event, form),
        onInteraction: () => { if (!started && window.allowed) { started = true; window.sent.push({interaction: 'first'}); } },
    });
};
window.resetFixture();
window.fixtureReady = true;

window.openContributionLayout = async ({card, dark, described}) => {
    const [{LocalizationService}, {default: catalog}] = await Promise.all([
        import('../../../src/services/localization_service.js'),
        import('../../../../assets/translations/cs.json'),
        import('../../../src/theme_config.css'),
        import('../../../src/components/forms/form_component.css'),
    ]);
    LocalizationService.translations = catalog;
    LocalizationService.currentLocale = 'cs';
    document.documentElement.lang = 'cs';
    document.body.classList.toggle('dark-mode', dark);
    const model = new FormModel({
        title: 'Registrace na letní festival',
        data: {design: {is_card_design: card}},
        fields: [
            {id: 19, type: 'address'},
            {id: 20, type: 'text', title: 'Poznámka', description: 'Napište, pokud nám chcete něco sdělit.'},
            {id: 21, type: 'contribution', title: 'Příspěvek na zázemí festivalu',
                description: described ? 'Příspěvek pomůže zajistit pitnou vodu pro návštěvníky.' : undefined, data: {
                contribution: {
                    presentation: 'both', basis: 'fixed', allowCustom: true,
                    presets: [50, 100, 150], max: 200, step: 10,
                },
            }},
        ],
    });
    const session = new FormSession(model);
    FormRenderer.render(document.querySelector('main'), session, model, false, {
        onInput: (event, form) => session.handleInput(event, form),
    });
};

window.resetRoomFixture = async () => {
    const {RoomCapacityCheck, roomCapacityMessage} = await import('../../../src/components/forms/room_capacity.js');
    window.roomCapacityMessage = roomCapacityMessage;
    const {SupabaseService} = await import('../../../src/services/supabase_service.js');
    const fields = [
        {id: 20, type: 'ticket', data: {max_tickets: 1}},
        {id: 21, type: 'product_type', is_ticket_field: true, product_type_data: {products: [
            {id: 31, title: 'Room', requires_room_sex: true},
            {id: 32, title: 'Sold out', maximum: 3, ordered_count: 3},
            {id: 33, title: 'Available', maximum: 3, ordered_count: 2},
        ]}},
        {id: 22, type: 'sex', is_ticket_field: true},
    ];
    const model = new FormModel({key: 'fixture', fields});
    const session = new FormSession(model);
    window.roomCalls = [];
    SupabaseService.publicCheckoutRpc = async (name, args) => {
        window.roomCalls.push({name, args});
        return {data: args.p_people[0].sex === 'female' ? {available: true} :
            {available: false, errorCode: 'ROOM_CAPACITY_EXCEEDED'}, error: null};
    };
    FormRenderer.render(document.querySelector('main'), session, model, false, {
        onInput: (event, form) => session.handleInput(event, form),
    });
    window.roomCheck = new RoomCapacityCheck(document.querySelector('form'), session);
};

window.openMultipage = async ({offer = false} = {}) => {
    const {FormPage} = await import('../../../src/components/forms/form_page.js');
    const {LocalizationService} = await import('../../../src/services/localization_service.js');
    const catalog = await import('../../../../assets/translations/en.json');
    LocalizationService.translations = catalog.default;
    const host = document.querySelector('main');
    const page = new FormPage(host);
    page.startMeasurement = () => null;
    const pages = ['Contact', 'Visit', 'Message'].map((title, order) => ({
        id: `30000000-0000-4000-8000-00000000000${order}`, title, order,
    }));
    const model = new FormModel({
        demo_simulation: true, is_open: true, registrationMode: offer ? 'offer' : 'regular', pages,
        fields: ['email', 'text', 'text'].map((type, order) => ({
            id: order + 1, title: ['Email', 'Visit date', 'Message'][order],
            page_id: pages[order].id, is_required: true, type, order,
        })),
    });
    if (offer) model.offerBundle = {
        expiresAt: '2099-01-01T00:00:00Z', pendingCount: 1, orderData: {},
        tickets: [{id: 11, lifecycle: 'offered', displayName: 'Alex'}, {id: 12, lifecycle: 'waiting', displayName: 'Robin'}],
        slots: [{ticketId: 11, outcome: 'pending'}],
    };
    page.renderForm(model, false);
    window.multipage = page;
    window.pageCopies = {
        next: catalog.default.FormPages.next, back: catalog.default.FormPages.back,
        review: catalog.default.FormPages.review,
        backToAnswers: catalog.default.FormPages.backToAnswers,
    };
};

window.openProgramOffer = async ({optionalFood = false} = {}) => {
    const [{FormPage}, {WaitlistCommands}, {LocalizationService}, {default: catalog}] = await Promise.all([
        import('../../../src/components/forms/form_page.js'),
        import('../../../src/components/forms/waitlist_commands.js'),
        import('../../../src/services/localization_service.js'),
        import('../../../../assets/translations/cs.json'),
    ]);
    LocalizationService.translations = catalog;
    LocalizationService.currentLocale = 'cs';
    const page = new FormPage(document.querySelector('main'));
    page.startMeasurement = () => null;
    page.attachOverview = async () => {};
    page.init = async () => {};
    page.waitlistScope = {offerId: '00000000-0000-4000-8000-000000000001', token: 'a'.repeat(64)};
    window.programOfferRequests = [];
    page.waitlistCommands = new WaitlistCommands({functions: {invoke: async (name, {body}) => {
        window.programOfferRequests.push({name, body: structuredClone(body)});
        return {data: {code: 200, order: {id: 20, order_symbol: '260015'}}};
    }}});
    const makeField = (id, title, type, selection, products) => ({
        id, title, type: 'product_type', is_required: true, is_ticket_field: true,
        data: {selection_type: selection}, product_type_data: {type, products: products.map(([id, title, price]) =>
            ({id, title, price, currency_code: 'CZK'}))},
    });
    const model = new FormModel({
        key: 'program-offer-fixture', title: 'Víkendové setkání', is_open: true, registrationMode: 'offer',
        payments: {available: ['bank'], bank: {available: true}},
        fields: [
            {id: 1, title: 'Telefon', type: 'phone', is_required: true},
            {id: 2, type: 'ticket', data: {max_tickets: 1}},
            makeField(3, 'Ubytování + program (možnosti lze kombinovat)', 'spot', 'select_many', [
                [21, 'Pouze program (na celou dobu)', 1150], [22, 'Pouze program - pátek', 500],
                [23, 'Pouze program - sobota', 500], [24, 'Pouze program - neděle', 250],
                [25, 'Pouze program - pátek až neděle', 900],
            ]),
            makeField(4, 'Tričko', 'other', 'select_one', [[31, 'Nechci', 0], [32, 'Velikost M', 200]]),
            {...makeField(5, 'Občerstvení', 'other', 'select_many', [[41, 'Snídaně', 60], [42, 'Večeře', 120]]), is_required: !optionalFood},
        ],
    });
    model.offerBundle = {
        expiresAt: '2099-01-01T00:00:00Z', pendingCount: 1, orderData: {},
        tickets: [{id: 15, lifecycle: 'offered', displayName: 'Jana Nováková'}],
        slots: [{ticketId: 15, outcome: 'pending'}],
    };
    window.programOfferPage = page;
    page.renderForm(model, false);
};

window.openWeekendRegistration = async () => {
    const {FormPage} = await import('../../../src/components/forms/form_page.js');
    const {LocalizationService} = await import('../../../src/services/localization_service.js');
    const {SupabaseService} = await import('../../../src/services/supabase_service.js');
    const [{default: catalog}, {default: definition}] = await Promise.all([
        import('../../../../assets/translations/cs.json'),
        import('../../../../test/fixtures/multipage_weekend_form.json'),
    ]);
    LocalizationService.translations = catalog;
    LocalizationService.currentLocale = 'cs';
    const {FormNetwork} = await import('../../../src/components/forms/form_network.js');
    window.weekendSubmissions = [];
    FormNetwork.submitOrder = async payload => {
        window.weekendSubmissions.push(structuredClone(payload));
        return {success: true, data: {demoSimulation: true}};
    };
    window.roomCalls = [];
    window.lodgingStillAvailable = true;
    SupabaseService.publicCheckoutRpc = async (name, args) => {
        if (name !== 'check_form_room_capacity') throw new Error(`Unexpected RPC: ${name}`);
        window.roomCalls.push(args);
        const available = window.lodgingStillAvailable && args.p_people.every(person => person.sex === 'female');
        return {data: available ? {available} : {available, errorCode: 'ROOM_CAPACITY_EXCEEDED'}, error: null};
    };
    const page = new FormPage(document.querySelector('main'));
    page.startMeasurement = () => null;
    const birthDates = [
        {id: 103, type: 'birth_date', title: 'Datum narození objednatele',
            page_id: definition.pages[0].id, is_required: true, order: 2},
        {id: 204, type: 'birth_date', title: 'Datum narození účastníka',
            is_ticket_field: true, order: 4},
    ];
    page.renderForm(new FormModel({...definition, fields: [...definition.fields, ...birthDates]}), false);
    window.multipage = page;
};

window.openGiftForm = async (bundle = null) => {
    const {FormPage} = await import('../../../src/components/forms/form_page.js');
    const {LocalizationService} = await import('../../../src/services/localization_service.js');
    LocalizationService.translations = bundle ? (await import('../../../../assets/translations/cs.json')).default
        : (await import('../../../../assets/translations/en.json')).default;
    if (bundle) {
        const {SupabaseService} = await import('../../../src/services/supabase_service.js');
        SupabaseService._backend = {supabaseUrl: location.origin};
        SupabaseService.getClient = () => ({
            auth: {getSession: async () => ({data: {session: null}, error: null})},
            functions: {invoke: async (name, {body}) => {
                if (name !== 'send-ticket-order') throw new Error(`Unexpected function: ${name}`);
                return (await fetch('/__gift_checkout', {
                    method: 'POST', headers: {'Content-Type': 'application/json'},
                    body: JSON.stringify(body),
                })).json();
            }},
        });
        LocalizationService.currentLocale = 'cs';
    }
    const note = {id: 'note', type: 'text', label: 'Dedication', required: false};
    const size = {id: 'size', type: 'select', label: 'Size', required: true,
        options: [{id: 's', label: 'S'}, {id: 'm', label: 'M'}, {id: 'l', label: 'L'}]};
    const model = new FormModel(bundle ?? {
        demo_simulation: true, is_open: true, registrationMode: 'regular',
        fields: [
            {id: 20, type: 'ticket', data: {max_tickets: 3}},
            {id: 21, type: 'product_type', title: 'Gifts', is_ticket_field: true,
                data: {selection_type: 'select_many'}, product_type_data: {products: [
                    {id: 31, title: 'Candle', maximum: 1, price: 70, currency_code: 'CZK', buyer_fields: [note]},
                    {id: 32, title: 'Festival T-shirt', maximum: 3, max_per_participant: 3, price: 250, currency_code: 'CZK', buyer_fields: [size, note]},
                    {id: 33, title: 'Canvas bag', price: 120, currency_code: 'CZK'},
                    {id: 34, title: 'Badge', price: 30, currency_code: 'CZK'},
                    {id: 35, title: 'Mug', price: 150, currency_code: 'CZK'},
                ]}},
        ],
    });
    const page = new FormPage(document.querySelector('main'));
    page.startMeasurement = () => null;
    page.renderForm(model, false);
    window.giftPage = page;
    window.giftPayload = () => page.currentSession.payload;
};
