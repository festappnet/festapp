import { FormModel } from '../../../src/components/forms/form_models.js';
import { FormSession } from '../../../src/components/forms/form_session.js';
import { FormRenderer } from '../../../src/components/forms/form_renderer.js';
// Renderer and session are real. The dataLayer no longer has a form_start event;
// trusted first interaction still protects the draft, so it is recorded here.
const policy = {enabled:true, organization_allowed:true, runtime_supported:true, eligible:true, valid_for_seconds:60};
window.resetFixture = ({consent = true, restored = false} = {}) => {
    document.querySelectorAll('input.flatpickr-input').forEach(input => input._flatpickr?.destroy());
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
