import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import {execFileSync} from 'node:child_process';
const read=p=>fs.readFileSync(p,'utf8');
const sources='database/functions/integration_webhooks/';

test('storage foreign keys precede the bounded NOWAIT webhook migration',()=>{
 const owners=JSON.parse(read('automation/migration-forward-owners.json')).migrations;
 const storage=owners.find(e=>e.migration==='20261228090000_event_webhook_storage.sql');
 const routing=owners.find(e=>e.migration==='20261228090100_event_webhooks.sql');
 assert.deepEqual(storage.sources,['integration_webhooks/event_webhook_storage.sql']);
 const sql=read('supabase/migrations/'+routing.migration);
 assert.match(sql,/lock_timeout='2s'/);
 assert.match(sql,/statement_timeout='15s'/);
 assert.match(sql,/LOCK TABLE [^;]+NOWAIT;/);
 assert.doesNotMatch(sql,/CREATE TABLE|CREATE TRIGGER/);
 assert(sql.indexOf('NOWAIT;')<sql.indexOf('ALTER TABLE'));
 const canonical=read(sources+'webhooks.sql');
 const subscriptions=canonical.indexOf('ALTER TABLE public.integration_webhook_subscriptions\n');
 const deliveries=canonical.indexOf('ALTER TABLE public.integration_webhook_deliveries ADD COLUMN');
 assert(routing.header.includes(canonical.slice(subscriptions,canonical.indexOf(';',subscriptions)+1)));
 assert(routing.header.replace("    AND event_types=ARRAY['net.festapp.order.payment_received.v1']::text[]\n",'')
  .includes(canonical.slice(deliveries,canonical.indexOf('CREATE TABLE IF NOT EXISTS',deliveries)).trim()));
 execFileSync('python3',['automation/assemble-event-webhooks-migration.py','--check']);
});

test('outbox migration preserves existing route keys without a backfill',()=>{
 const sql=read('supabase/migrations/20261228220000_order_created_webhook_outbox.sql');
 const ddl=sql.split('-- SOURCE:')[0];
 assert.match(ddl,/NOWAIT;[\s\S]*?ADD COLUMN route_key uuid;/);
 assert.match(ddl,/ALTER COLUMN route_key SET DEFAULT gen_random_uuid\(\);/);
 assert.match(ddl,/RENAME COLUMN payment_recipients TO pending_recipients;/);
 assert.doesNotMatch(ddl,/\b(?:UPDATE|INSERT|DELETE)\b/);
 execFileSync('python3',['automation/assemble-order-created-webhook-outbox-migration.py','--check']);
 execFileSync('python3',['automation/assemble-event-webhook-catalog-migration.py','--check']);
 execFileSync('python3',['automation/assemble-occasion-order-created-webhooks-migration.py','--check']);
});

test('the financial writer adds no delivery locks or secret dependencies',()=>{
 const sql=read(sources+'payment_received.sql').split('CREATE OR REPLACE FUNCTION public.publish_new_provider')[0];
 assert.doesNotMatch(sql,/FOR (?:UPDATE|SHARE|KEY SHARE|NO KEY UPDATE)|pg_advisory|vault\./i);
 assert.match(sql,/bool_or\(s.owner='grant'\)/);
 assert.match(sql,/CASE WHEN has_grant AND octet_length/);
 assert.match(sql,/s.owner='occasion' OR \(s.owner='grant' AND s.expires_at/);
});

test('the key-authenticated worker has only the three delivery operations and fences owners',()=>{
 const worker=read(sources+'event_webhook_worker.sql');
 assert.match(worker,/p_action NOT IN \('claim','authorize','complete'\)/);
 assert.equal([...worker.matchAll(/x.owner='occasion'/g)].length,2);
 assert.match(worker,/last_seen_at<n-interval '60 seconds'[\s\S]*?order_created_seen_at<n-interval '60 seconds'[\s\S]*?FOR UPDATE SKIP LOCKED/);
 assert.match(worker,/ORDER BY x.last_served_at NULLS FIRST,x.id LIMIT 1 FOR NO KEY UPDATE OF x SKIP LOCKED/);
 const core=read(sources+'webhooks.sql');
 assert.match(core,/id=sid AND owner=p_owner FOR NO KEY UPDATE;[\s\S]*?n:=clock_timestamp\(\)/);
 assert.match(core,/RETURN public.webhook_delivery_internal\('grant',sid,p_action,p_input\)/);
 assert.match(core,/jsonb_set\(receipt\.body::jsonb,'\{data,customer\}'/);
});

test('private storage and command receipts never contain plaintext credentials',()=>{
 const storage=read(sources+'event_webhook_storage.sql');
 assert.match(storage,/UNIQUE\(occasion,command\)/);
 assert.match(storage,/actor uuid REFERENCES auth.users\(id\) ON DELETE SET NULL/);
 assert.match(storage,/key_hash text NOT NULL UNIQUE/);
 const admin=read(sources+'event_webhook_admin.sql');
 assert.match(admin,/receipt.at<=n-interval '15 minutes'/);
 assert.match(admin,/webhook secret rotation in progress/);
 assert.equal([...admin.matchAll(/secret:='whsec_'\|\|encode\(extensions.gen_random_bytes\(32\),'base64'\)/g)].length,2);
 assert.match(admin,/EXCEPTION WHEN OTHERS THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='webhook delivery unavailable'/);
 const receipt=admin.slice(admin.indexOf(' INSERT INTO public.integration_webhook_audit('),admin.indexOf(" IF p_action='deleted' THEN RETURN",admin.indexOf(' INSERT INTO public.integration_webhook_audit(')));
 assert.doesNotMatch(receipt,/signingSecret|p_input->>'url'|'key'|value/);
});
