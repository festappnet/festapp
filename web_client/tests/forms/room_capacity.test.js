import test from 'node:test';
import assert from 'node:assert/strict';
import { getRoomSelections } from '../../src/components/forms/room_capacity.js';

function sessionFor(tickets, options, registrationMode = 'public') {
    return {
        formModel: {
            registrationMode,
            relatedFields: [{ subFields: [{ options }] }],
        },
        state: { tickets },
    };
}

test('normal capacity and waitlist entry make no room-capacity requests', () => {
    const tickets = [{ fields: [{ product_type: 21 }] }];
    assert.deepEqual(getRoomSelections(sessionFor(tickets, [{ id: 21 }])), []);
    assert.deepEqual(getRoomSelections(
        sessionFor(tickets, [{ id: 21, requiresRoomSex: true }], 'waitlist')), []);
});

test('each guest contributes only their own accommodation choices and answer', () => {
    const options = [{ id: 21, requiresRoomSex: true }, { id: 22 }, { id: 23, requiresRoomSex: true }];
    const tickets = [
        { fields: [{ sex: 'male' }, { product_type: '21|22' }] },
        { fields: [{ product_type: [22, 23] }] },
        { fields: [{ sex: 'female' }, { product_type: 22 }] },
    ];
    assert.deepEqual(getRoomSelections(sessionFor(tickets, options)), [
        { sex: 'male', products: ['21'] },
        { sex: null, products: ['23'] },
        { sex: 'female', products: [] },
    ]);
});

test('regular product availability respects current stock and the independent product ceiling', async () => {
    const { FormOptionModel } = await import('../../src/components/forms/form_models.js');
    assert.equal(new FormOptionModel({ id: 21, ordered_count: 7 }).isAvailable, true);
    assert.equal(new FormOptionModel({ id: 21, is_dynamically_available: false }).isAvailable, false);
    assert.equal(new FormOptionModel({ id: 21, maximum: 3, ordered_count: 3 }).isAvailable, false);
    assert.equal(new FormOptionModel({ id: 21, maximum: 3, ordered_count: 2 }).isAvailable, true);
    assert.equal(new FormOptionModel({ id: 21 }).requiresRoomSex, false);
});
