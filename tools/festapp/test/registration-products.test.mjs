import test from 'node:test';
import assert from 'node:assert/strict';
import {DelegatedOwner} from '../src/remote/delegation.mjs';
import {invokeOrderOperation} from '../src/operations/orders.mjs';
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
