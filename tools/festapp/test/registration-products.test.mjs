import test from 'node:test';
import assert from 'node:assert/strict';
import {DelegatedOwner} from '../src/remote/delegation.mjs';
import {invokeOrderOperation, orderDescriptors} from '../src/operations/orders.mjs';
import {READ_SCOPE} from '../../../packages/festapp_contracts/mcp-permissions.mjs';

const operation='orders.registrationProducts';
test('only an explicitly registered widget can obtain the MCP product projection', () => {
    const client = {id:'festapp-live-widget', dataProfile:'operator', allowedScopes:[READ_SCOPE,'festapp:orders:read'],allowedOperations:[operation]};
    const scopes = (registration,transport) => DelegatedOwner.prototype.registeredOperationScopes.call({
        config:{clients:[registration]}, token:{clientId:registration.id}, transport,
    },operation);
    assert.deepEqual(scopes(client,'mcp'),client.allowedScopes);
    assert.equal(scopes(client,'api'),null);
    assert.equal(scopes({...client,dataProfile:'order-summary'},'mcp'),null);
    assert.equal(scopes({...client,id:'other'},'mcp'),null);
    assert.equal(scopes({...client,allowedScopes:[READ_SCOPE]},'mcp'),null);
    assert.equal(scopes({...client,allowedOperations:undefined},'mcp'),null);
});

test('registration products reject cross-event, malformed pages and unexpected identifying fields', async () => {
    const base={occasionId:7,hasTickets:false,products:[],selections:[{id:14}],nextCursor:null};
    const owner={profile:{organizationId:1}};
    const args={occasionId:7,productId:3,after:10,limit:2};
    for (const invalid of [
        {...base,occasionId:8}, {...base,hasTickets:undefined}, {...base,selections:[{id:10}]},
        {...base,products:[{id:1,title:'Extra'}]}, {...base,selections:[{id:14},{id:14}]},
        {...base,selections:[{id:13},{id:14},{id:15}]}, {...base,nextCursor:14},
        {...base,selections:[{id:14,name:'Private'}]},
        {...base,selections:[{id:14,displayName:'Hidden holder'}]},
        {...base,selections:[{id:14,selectedProduct:true}]},
    ]) {
        await assert.rejects(invokeOrderOperation(owner,{rpc:async()=>({data:invalid})},operation,args));
    }
});

test('watch accepts only the occasion and optional lowercase revision', () => {
    const { input } = orderDescriptors.find(d => d.id === operation);
    const valid = { occasionId: 7, watch: { revision: 'a'.repeat(64) } };
    assert.deepEqual(input.parse(valid), valid);
    for (const extra of [{productId: 1}, {registrations: false}, {after: 1}, {limit: 100}, {nameStyle: 'hidden'}])
        assert.equal(input.safeParse({...valid, ...extra}).success, false);
    for (const watch of [null, [], {after: 1}, {revision: ''}, {revision: 'A'.repeat(64)}, {revision: 'a'.repeat(64) + '\n'}])
        assert.equal(input.safeParse({...valid, watch}).success, false);
});

test('registration heartbeat reads the guarded revision throughout the bounded wait', async () => {
    const revision = 'a'.repeat(64);
    let reads = 0;
    const owner = {registrationWatchSignal: new AbortController().signal, authorizeOperation() {},
        delegatedContext: async () => ({organizationId: 2, unitId: null})};
    const client = {rpc(name, params) {
        assert.equal(name, 'get_operator_registration_revision_v1');
        assert.deepEqual(params, {p_occasion: 7, p_organization: 2, p_unit: null});
        reads++;
        return {abortSignal: async () => ({data: {occasionId: 7, revision}})};
    }};
    assert.deepEqual(await invokeOrderOperation(owner, client, operation, {occasionId: 7, watch: {revision}}), {occasionId: 7, revision});
    assert.ok(reads >= 2 && reads <= 6);
});
