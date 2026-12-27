--
-- PostgreSQL database dump
--


SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;

--
-- Data for Name: customer_order_change_limits; Type: TABLE DATA; Schema: eshop; Owner: supabase_admin
--

INSERT INTO eshop.customer_order_change_limits VALUES (true, 60, 3);


--
-- Data for Name: payment_providers; Type: TABLE DATA; Schema: eshop; Owner: postgres
--

INSERT INTO eshop.payment_providers VALUES ('stripe', 'public.stripe_payment_provider_internal(text,jsonb)', 'stripePaymentSource', 'stripeConnectionId', false, true, 'remote', 'verified_provider_observation', true, true, true);
INSERT INTO eshop.payment_providers VALUES ('barion', 'public.barion_payment_provider_internal(text,jsonb)', 'barionPaymentSource', NULL, false, true, 'remote', 'verified_provider_observation', false, false, true);
INSERT INTO eshop.payment_providers VALUES ('cash', 'public.cash_payment_provider_internal(text,jsonb)', NULL, NULL, true, false, 'local', 'local_commit', true, true, true);
INSERT INTO eshop.payment_providers VALUES ('bank', 'public.bank_payment_provider_internal(text,jsonb)', NULL, NULL, true, false, 'instructions', 'bank_event', true, true, true);
INSERT INTO eshop.payment_providers VALUES ('gopay', 'public.gopay_payment_provider_internal(text,jsonb)', 'goPayPaymentSource', NULL, false, true, 'remote', 'verified_provider_observation', false, false, false);


--
-- Data for Name: ticket_wallet_worker; Type: TABLE DATA; Schema: eshop; Owner: supabase_admin
--

INSERT INTO eshop.ticket_wallet_worker VALUES (true, NULL);


--
-- Data for Name: abuse_policy_revision; Type: TABLE DATA; Schema: public; Owner: postgres
--

INSERT INTO public.abuse_policy_revision VALUES (true, 1);


--
-- Data for Name: abuse_policy_rules; Type: TABLE DATA; Schema: public; Owner: postgres
--

INSERT INTO public.abuse_policy_rules VALUES ('occasion.create.actor.burst', 'occasion.creation', 'operations', 'actor', 'rolling', 600, 60, 5, 20, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('occasion.create.actor.day', 'occasion.creation', 'operations', 'actor', 'rolling', 86400, 3600, 20, 100, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('occasion.create.unit.burst', 'occasion.creation', 'operations', 'unit', 'rolling', 600, 60, 10, 40, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('occasion.create.unit.day', 'occasion.creation', 'operations', 'unit', 'rolling', 86400, 3600, 40, 200, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('occasion.create.organization.burst', 'occasion.creation', 'operations', 'organization', 'rolling', 600, 60, 40, 200, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('occasion.create.organization.day', 'occasion.creation', 'operations', 'organization', 'rolling', 86400, 3600, 200, 1000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('draft.create.actor.burst', 'occasion.draft', 'operations', 'actor', 'rolling', 600, 60, 10, 30, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('draft.create.actor.day', 'occasion.draft', 'operations', 'actor', 'rolling', 86400, 3600, 40, 100, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('draft.create.organization.day', 'occasion.draft', 'operations', 'organization', 'rolling', 86400, 3600, 200, 1000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('draft.work.actor.burst', 'occasion.draft', 'operations', 'actor', 'rolling', 600, 60, 20, 60, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('unit.create.actor.day', 'unit.creation', 'operations', 'actor', 'rolling', 86400, 3600, 3, 10, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('unit.create.organization.day', 'unit.creation', 'operations', 'organization', 'rolling', 86400, 3600, 30, 200, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('unit.create.global.day', 'unit.creation', 'operations', 'global', 'rolling', 86400, 3600, 100, 1000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.ordinary.organization.day', 'email.ordinary', 'operations', 'organization', 'rolling', 86400, 3600, 2000, 20000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.ordinary.recipient.burst', 'email.ordinary', 'operations', 'recipient', 'rolling', 60, 60, 6, 10, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.ordinary.recipient.day', 'email.ordinary', 'operations', 'recipient', 'rolling', 86400, 3600, 20, 40, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.auth.organization.day', 'email.auth', 'operations', 'organization', 'rolling', 86400, 3600, 1000, 10000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.auth.recipient.burst', 'email.auth', 'operations', 'recipient', 'rolling', 60, 60, 1, 2, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.auth.recipient.day', 'email.auth', 'operations', 'recipient', 'rolling', 86400, 3600, 10, 20, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.auth.global.day', 'email.auth', 'operations', 'global', 'rolling', 86400, 3600, 10000, 50000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.prepare.organization.burst', 'email.prepare', 'operations', 'organization', 'rolling', 60, 60, 60, 300, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.prepare.recipient.burst', 'email.prepare', 'operations', 'recipient', 'rolling', 60, 60, 3, 6, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('order.create.unit.day', 'order.creation', 'operations', 'unit', 'rolling', 86400, 3600, 2000, 20000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('order.create.organization.day', 'order.creation', 'operations', 'organization', 'rolling', 86400, 3600, 10000, 100000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('qr.exchange.global.burst', 'qr.global', 'operations', 'global', 'rolling', 60, 60, 600, 1200, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('qr.exchange.proof.burst', 'qr.proof', 'operations', 'recipient', 'rolling', 60, 60, 30, 30, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.ordinary.unit.day', 'email.ordinary', 'operations', 'unit', 'rolling', 86400, 3600, 500, 10000, 'existing_orders', 3);
INSERT INTO public.abuse_policy_rules VALUES ('hold.acquire.unit.burst', 'spot.hold', 'operations', 'unit', 'rolling', 60, 60, 1000, 10000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('hold.acquire.organization.burst', 'spot.hold', 'operations', 'organization', 'rolling', 60, 60, 5000, 30000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('reset.source', 'auth.reset.source', 'operations', 'recipient', 'rolling', 900, 300, 20, 40, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('reset.account', 'auth.reset.account', 'operations', 'recipient', 'rolling', 900, 300, 3, 3, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('google.source', 'auth.google.source', 'operations', 'recipient', 'rolling', 60, 60, 20, 40, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('google.client', 'auth.google.client', 'operations', 'recipient', 'rolling', 60, 60, 30, 100, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('google.global', 'auth.google.global', 'operations', 'recipient', 'rolling', 60, 60, 100, 300, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('google.attempt', 'auth.google.attempt', 'operations', 'recipient', 'rolling', 60, 60, 10, 10, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('google.proof', 'auth.google.proof', 'operations', 'recipient', 'rolling', 60, 60, 5, 5, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('image.upload.actor.burst', 'image.upload', 'operations', 'actor', 'rolling', 600, 60, 30, 100, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('image.upload.unit.burst', 'image.upload', 'operations', 'unit', 'rolling', 600, 60, 60, 200, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('qr.payload.bytes', 'qr.payload', 'bytes', 'global', 'bytes', NULL, NULL, 1024, 4096, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('sync.work.source.burst', 'sync.work', 'operations', 'actor', 'rolling', 600, 60, 10, 30, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('reset.global', 'auth.reset.source', 'operations', 'global', 'rolling', 60, 60, 300, 600, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('organization.create.global.day', 'organization.creation', 'operations', 'global', 'rolling', 86400, 3600, 5, 20, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('draft.payload.bytes', 'occasion.draft', 'bytes', 'unit', 'bytes', NULL, NULL, 262144, 262144, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.backlog.unit.bytes', 'email.backlog', 'bytes', 'unit', 'bytes', NULL, NULL, 33554432, 268435456, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.backlog.organization.bytes', 'email.backlog', 'bytes', 'organization', 'bytes', NULL, NULL, 134217728, 1073741824, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.payload.bytes', 'email.payload', 'bytes', 'global', 'bytes', NULL, NULL, 16777216, 33554432, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('image.upload.actor.bytes', 'image.upload', 'bytes', 'actor', 'rolling', 86400, 3600, 268435456, 1073741824, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('image.upload.unit.bytes', 'image.upload', 'bytes', 'unit', 'rolling', 86400, 3600, 1073741824, 4294967296, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('image.upload.organization.bytes', 'image.upload', 'bytes', 'organization', 'rolling', 86400, 3600, 10737418240, 42949672960, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('sync.snapshot.bytes', 'sync.snapshot', 'bytes', 'global', 'bytes', NULL, NULL, 4194304, 16777216, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('hold.duration.seconds', 'hold.duration', 'seconds', 'unit', 'duration', NULL, NULL, 900, 900, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('occasion.stored.unit', 'occasion.creation', 'items', 'unit', 'occupancy', NULL, NULL, 50, 2000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('occasion.stored.organization', 'occasion.creation', 'items', 'organization', 'occupancy', NULL, NULL, 1000, 10000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('draft.stored.unit', 'occasion.draft', 'items', 'unit', 'occupancy', NULL, NULL, 20, 100, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('draft.stored.organization', 'occasion.draft', 'items', 'organization', 'occupancy', NULL, NULL, 200, 1000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.backlog.unit', 'email.backlog', 'items', 'unit', 'occupancy', NULL, NULL, 1000, 10000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.backlog.organization', 'email.backlog', 'items', 'organization', 'occupancy', NULL, NULL, 5000, 50000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.auth.backlog.organization', 'email.auth.backlog', 'items', 'organization', 'occupancy', NULL, NULL, 1000, 10000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('order.outstanding.unit', 'order.creation', 'items', 'unit', 'occupancy', NULL, NULL, 5000, 20000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('order.outstanding.organization', 'order.creation', 'items', 'organization', 'occupancy', NULL, NULL, 20000, 100000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('hold.active.buyer', 'spot.hold', 'items', 'recipient', 'occupancy', NULL, NULL, 20, 20, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('sync.snapshot.items', 'sync.snapshot', 'items', 'global', 'occupancy', NULL, NULL, 1000, 5000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.actor.day', 'email.actor', 'operations', 'actor', 'rolling', 86400, 3600, 2000, 10000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('image.fetch.actor.burst', 'image.fetch', 'operations', 'actor', 'rolling', 600, 60, 30, 100, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('image.fetch.actor.day', 'image.fetch', 'operations', 'actor', 'rolling', 86400, 3600, 200, 1000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('image.fetch.unit.day', 'image.fetch', 'operations', 'unit', 'rolling', 86400, 3600, 1000, 5000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('image.fetch.organization.day', 'image.fetch', 'operations', 'organization', 'rolling', 86400, 3600, 5000, 20000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('image.fetch.payload.bytes', 'image.fetch', 'bytes', 'actor', 'bytes', NULL, NULL, 10485760, 10485760, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.bulk.max_wait.seconds', 'email.dispatch', 'seconds', 'global', 'duration', NULL, NULL, 3600, 21600, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('ticket.document.actor.burst', 'ticket.document', 'operations', 'actor', 'rolling', 60, 60, 30, 100, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('ticket.document.actor.day', 'ticket.document', 'operations', 'actor', 'rolling', 86400, 3600, 500, 2000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('ticket.document.unit.day', 'ticket.document', 'operations', 'unit', 'rolling', 86400, 3600, 2000, 10000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('ticket.document.organization.day', 'ticket.document', 'operations', 'organization', 'rolling', 86400, 3600, 10000, 50000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('ticket.preview.actor.burst', 'ticket.preview', 'operations', 'actor', 'rolling', 60, 60, 20, 60, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('ticket.preview.unit.day', 'ticket.preview', 'operations', 'unit', 'rolling', 86400, 3600, 1000, 5000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('ticket.preview.organization.day', 'ticket.preview', 'operations', 'organization', 'rolling', 86400, 3600, 5000, 20000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('bank.operation.actor.day', 'bank.operation', 'operations', 'actor', 'rolling', 86400, 3600, 50, 200, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('bank.operation.account.burst', 'bank.operation', 'operations', 'recipient', 'rolling', 60, 60, 5, 20, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('bank.operation.global.day', 'bank.operation', 'operations', 'global', 'rolling', 86400, 3600, 1000, 5000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('ticket.preview.payload.bytes', 'ticket.preview', 'bytes', 'actor', 'bytes', NULL, NULL, 40000, 40000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('occasion.copy.items', 'occasion.copy', 'items', 'unit', 'items', NULL, NULL, 30000, 100000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('occasion.copy.bytes', 'occasion.copy', 'bytes', 'unit', 'bytes', NULL, NULL, 33554432, 134217728, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('scan.operation.unit.burst', 'scan.operation', 'operations', 'unit', 'rolling', 60, 60, 2000, 10000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('scan.operation.organization.burst', 'scan.operation', 'operations', 'organization', 'rolling', 60, 60, 10000, 30000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('scan.invalid.global.burst', 'scan.invalid.global', 'operations', 'global', 'rolling', 60, 60, 600, 3000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('scan.invalid.source.burst', 'scan.invalid.source', 'operations', 'recipient', 'rolling', 60, 60, 30, 60, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('scan.password.account', 'scan.password', 'operations', 'recipient', 'rolling', 900, 300, 3, 3, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('scan.password.unit.burst', 'scan.password', 'operations', 'unit', 'rolling', 60, 60, 30, 60, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('reception.create.actor', 'reception.create', 'operations', 'actor', 'rolling', 60, 60, 20, 40, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('reception.issue.actor', 'reception.issue', 'operations', 'actor', 'rolling', 60, 60, 30, 60, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('reception.revoke.actor', 'reception.revoke', 'operations', 'actor', 'rolling', 60, 60, 30, 60, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('reception.cancel.actor', 'reception.cancel', 'operations', 'actor', 'rolling', 60, 60, 30, 60, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('scan.export.items', 'scan.export', 'items', 'unit', 'items', NULL, NULL, 30000, 100000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('scan.export.bytes', 'scan.export', 'bytes', 'unit', 'bytes', NULL, NULL, 33554432, 67108864, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('order.mutation.actor.burst', 'order.mutation', 'operations', 'actor', 'rolling', 60, 60, 60, 300, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('order.mutation.unit.burst', 'order.mutation', 'operations', 'unit', 'rolling', 60, 60, 600, 3000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('order.mutation.organization.burst', 'order.mutation', 'operations', 'organization', 'rolling', 60, 60, 2000, 10000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('order.mutation.items', 'order.mutation', 'items', 'unit', 'items', NULL, NULL, 2000, 10000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('push.calls.unit.day', 'push.delivery', 'operations', 'unit', 'rolling', 86400, 3600, 50, 200, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('push.calls.organization.day', 'push.delivery', 'operations', 'organization', 'rolling', 86400, 3600, 200, 1000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('push.calls.global.day', 'push.delivery', 'operations', 'global', 'rolling', 86400, 3600, 500, 2000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('push.targets.unit.day', 'push.delivery', 'operations', 'unit', 'rolling', 86400, 3600, 50000, 200000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('push.targets.organization.day', 'push.delivery', 'operations', 'organization', 'rolling', 86400, 3600, 100000, 500000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('push.payload.bytes', 'push.delivery', 'bytes', 'unit', 'bytes', NULL, NULL, 16384, 65536, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('push.delivery.targets', 'push.delivery', 'items', 'unit', 'items', NULL, NULL, 10000, 20000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('push.delivery.age.seconds', 'push.delivery', 'seconds', 'unit', 'duration', NULL, NULL, 86400, 172800, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('push.calls.actor.day', 'push.delivery', 'operations', 'actor', 'rolling', 86400, 3600, 50, 200, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('push.targets.global.day', 'push.delivery', 'operations', 'global', 'rolling', 86400, 3600, 200000, 1000000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('cleaning.report.actor', 'cleaning.report', 'operations', 'actor', 'rolling', 900, 300, 5, 10, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('cleaning.note.bytes', 'cleaning.report', 'bytes', 'actor', 'bytes', NULL, NULL, 4096, 16384, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('cleaning.report.bytes', 'cleaning.report', 'bytes', 'actor', 'bytes', NULL, NULL, 65536, 262144, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('push.dispatch.unit.burst', 'push.dispatch', 'operations', 'unit', 'rolling', 60, 60, 30, 100, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('push.dispatch.global.burst', 'push.dispatch', 'operations', 'global', 'rolling', 60, 60, 300, 1000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.send.ordinary.recipient.burst', 'email.send.ordinary', 'operations', 'recipient', 'rolling', 60, 60, 6, 10, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.send.ordinary.recipient.day', 'email.send.ordinary', 'operations', 'recipient', 'rolling', 86400, 3600, 20, 40, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.send.auth.recipient.burst', 'email.send.auth', 'operations', 'recipient', 'rolling', 60, 60, 1, 2, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.send.auth.recipient.day', 'email.send.auth', 'operations', 'recipient', 'rolling', 86400, 3600, 10, 20, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.send.commitment.recipient.burst', 'email.send.commitment', 'operations', 'recipient', 'rolling', 60, 60, 30, 60, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.send.commitment.recipient.day', 'email.send.commitment', 'operations', 'recipient', 'rolling', 86400, 3600, 120, 500, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('image.records.actor.burst', 'image.records', 'operations', 'actor', 'rolling', 600, 60, 60, 200, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('image.records.unit.burst', 'image.records', 'operations', 'unit', 'rolling', 600, 60, 120, 500, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('image.records.organization.burst', 'image.records', 'operations', 'organization', 'rolling', 600, 60, 600, 2000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('image.records.actor.day', 'image.records', 'operations', 'actor', 'rolling', 86400, 3600, 500, 2000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('image.records.unit.day', 'image.records', 'operations', 'unit', 'rolling', 86400, 3600, 2000, 10000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('image.records.organization.day', 'image.records', 'operations', 'organization', 'rolling', 86400, 3600, 10000, 50000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('image.records.link.bytes', 'image.records', 'bytes', 'actor', 'bytes', NULL, NULL, 2048, 8192, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('image.records.stored.unit', 'image.records', 'items', 'unit', 'occupancy', NULL, NULL, 10000, 100000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('image.records.stored.organization', 'image.records', 'items', 'organization', 'occupancy', NULL, NULL, 100000, 1000000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('password.verify.actor.burst', 'auth.password', 'operations', 'actor', 'rolling', 60, 60, 10, 20, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('password.verify.actor.window', 'auth.password', 'operations', 'actor', 'rolling', 900, 60, 30, 60, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('document.input.bytes', 'document.output', 'bytes', 'global', 'bytes', NULL, NULL, 1048576, 4194304, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('document.asset.bytes', 'document.output', 'bytes', 'global', 'bytes', NULL, NULL, 5242880, 10485760, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('document.output.bytes', 'document.output', 'bytes', 'global', 'bytes', NULL, NULL, 16777216, 33554432, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('document.output.pages', 'document.output', 'items', 'global', 'items', NULL, NULL, 20, 100, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('image.storage.unit.bytes', 'image.storage', 'bytes', 'unit', 'cumulative', NULL, NULL, 2147483648, 21474836480, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('image.storage.organization.bytes', 'image.storage', 'bytes', 'organization', 'cumulative', NULL, NULL, 21474836480, 107374182400, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('image.storage.global.bytes', 'image.storage', 'bytes', 'global', 'cumulative', NULL, NULL, 107374182400, 500000000000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('monitor.auth.age.seconds', 'monitor.thresholds', 'seconds', 'global', 'duration', NULL, NULL, 60, 300, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('monitor.commitment.age.seconds', 'monitor.thresholds', 'seconds', 'global', 'duration', NULL, NULL, 300, 1800, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('monitor.ordinary.age.seconds', 'monitor.thresholds', 'seconds', 'global', 'duration', NULL, NULL, 3600, 21600, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('monitor.cleanup.age.seconds', 'monitor.thresholds', 'seconds', 'global', 'duration', NULL, NULL, 300, 1800, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('monitor.growth.age.seconds', 'monitor.thresholds', 'seconds', 'global', 'duration', NULL, NULL, 900, 3600, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('monitor.provider.quota.age.seconds', 'monitor.thresholds', 'seconds', 'global', 'duration', NULL, NULL, 3600, 21600, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('password.change.actor.burst', 'auth.password.change', 'operations', 'actor', 'rolling', 60, 60, 30, 100, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('password.change.account.window', 'auth.password.change', 'operations', 'recipient', 'rolling', 900, 60, 3, 10, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('password.change.payload.bytes', 'auth.password.change', 'bytes', 'actor', 'bytes', NULL, NULL, 1024, 4096, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('stripe.connect.actor.day', 'stripe.connect', 'operations', 'actor', 'rolling', 86400, 3600, 30, 100, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('stripe.connect.unit.burst', 'stripe.connect', 'operations', 'unit', 'rolling', 60, 60, 5, 20, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('stripe.connect.organization.day', 'stripe.connect', 'operations', 'organization', 'rolling', 86400, 3600, 100, 1000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('stripe.checkout.token.minute', 'stripe.checkout', 'operations', 'actor', 'rolling', 60, 60, 5, 10, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('stripe.checkout.unit.minute', 'stripe.checkout', 'operations', 'unit', 'rolling', 60, 60, 100, 200, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('stripe.checkout.organization.day', 'stripe.checkout', 'operations', 'organization', 'rolling', 86400, 3600, 5000, 10000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('batch-document.actor.burst', 'batch-document', 'operations', 'actor', 'rolling', 600, 60, 300, 1000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('batch-document.unit.burst', 'batch-document', 'operations', 'unit', 'rolling', 600, 60, 1000, 5000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('batch-create.items', 'batch-create', 'operations', 'unit', 'items', NULL, NULL, 200, 200, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('barion.checkout.token.minute', 'barion.checkout', 'operations', 'actor', 'rolling', 60, 60, 5, 10, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('barion.checkout.unit.minute', 'barion.checkout', 'operations', 'unit', 'rolling', 60, 60, 100, 200, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('barion.checkout.organization.day', 'barion.checkout', 'operations', 'organization', 'rolling', 86400, 3600, 5000, 10000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.notification.recipient.burst', 'email.notification', 'operations', 'recipient', 'rolling', 60, 60, 2, 6, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.notification.recipient.day', 'email.notification', 'operations', 'recipient', 'rolling', 86400, 3600, 288, 576, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.notification.global.day', 'email.notification', 'operations', 'global', 'rolling', 86400, 3600, 1000, 10000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.send.notification.recipient.burst', 'email.send.notification', 'operations', 'recipient', 'rolling', 60, 60, 2, 6, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.send.notification.recipient.day', 'email.send.notification', 'operations', 'recipient', 'rolling', 86400, 3600, 288, 576, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.send.notification.global.day', 'email.send.notification', 'operations', 'global', 'rolling', 86400, 3600, 1000, 10000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.notification.prepare.recipient.burst', 'email.notification.prepare', 'operations', 'recipient', 'rolling', 60, 60, 6, 12, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.notification.prepare.global.burst', 'email.notification.prepare', 'operations', 'global', 'rolling', 60, 60, 60, 300, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.notification.backlog.recipient', 'email.notification.backlog', 'operations', 'recipient', 'occupancy', NULL, NULL, 1, 1, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.notification.backlog.global', 'email.notification.backlog', 'operations', 'global', 'occupancy', NULL, NULL, 1000, 5000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.notification.backlog.recipient.bytes', 'email.notification.backlog', 'operations', 'recipient', 'bytes', NULL, NULL, 1048576, 16777216, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.notification.backlog.global.bytes', 'email.notification.backlog', 'operations', 'global', 'bytes', NULL, NULL, 134217728, 1073741824, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('discount.quote.form.minute', 'discount.quote', 'operations', 'recipient', 'rolling', 60, 60, 120, 120, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('discount.quote.organization.minute', 'discount.quote', 'operations', 'organization', 'rolling', 60, 60, 1000, 1000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('organizer.contact.global', 'organizer.contact', 'operations', 'global', 'rolling', 900, 60, 20, 20, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('organizer.contact.sender', 'organizer.contact', 'operations', 'recipient', 'rolling', 900, 60, 3, 3, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.ticket_resend.recipient.unit.burst', 'email.ticket_resend', 'operations', 'unit', 'rolling', 60, 60, 2, 2, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.send.ticket_resend.recipient.unit.burst', 'email.send.ticket_resend', 'operations', 'unit', 'rolling', 60, 60, 2, 2, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.ticket_resend.recipient.unit.day', 'email.ticket_resend', 'operations', 'unit', 'rolling', 86400, 3600, 5, 5, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.send.ticket_resend.recipient.unit.day', 'email.send.ticket_resend', 'operations', 'unit', 'rolling', 86400, 3600, 5, 5, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.ticket_resend.recipient.global.burst', 'email.ticket_resend', 'operations', 'recipient', 'rolling', 60, 60, 4, 4, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.send.ticket_resend.recipient.global.burst', 'email.send.ticket_resend', 'operations', 'recipient', 'rolling', 60, 60, 4, 4, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.ticket_resend.recipient.global.day', 'email.ticket_resend', 'operations', 'recipient', 'rolling', 86400, 3600, 12, 12, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.send.ticket_resend.recipient.global.day', 'email.send.ticket_resend', 'operations', 'recipient', 'rolling', 86400, 3600, 12, 12, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.transactional.organization.day', 'email.transactional', 'operations', 'organization', 'rolling', 86400, 3600, 15000, 30000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.transactional.unit.day', 'email.transactional', 'operations', 'unit', 'rolling', 86400, 3600, 5000, 10000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.transactional.recipient.burst', 'email.transactional', 'operations', 'recipient', 'rolling', 60, 60, 12, 20, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.transactional.recipient.day', 'email.transactional', 'operations', 'recipient', 'rolling', 86400, 3600, 60, 120, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.send.transactional.recipient.burst', 'email.send.transactional', 'operations', 'recipient', 'rolling', 60, 60, 12, 20, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.send.transactional.recipient.day', 'email.send.transactional', 'operations', 'recipient', 'rolling', 86400, 3600, 60, 120, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('gopay.checkout.token.minute', 'gopay.checkout', 'operations', 'actor', 'rolling', 60, 60, 5, 10, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('gopay.checkout.unit.minute', 'gopay.checkout', 'operations', 'unit', 'rolling', 60, 60, 100, 200, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('gopay.checkout.organization.day', 'gopay.checkout', 'operations', 'organization', 'rolling', 86400, 3600, 5000, 10000, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('buyer_email.preview.actor', 'buyer_email.preview', 'operations', 'actor', 'rolling', 60, 60, 8, 8, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('buyer_email.preview.organization', 'buyer_email.preview', 'operations', 'organization', 'rolling', 60, 60, 40, 40, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('buyer_email.test.actor', 'buyer_email.test', 'operations', 'actor', 'rolling', 900, 60, 3, 3, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('buyer_email.test.organization', 'buyer_email.test', 'operations', 'organization', 'rolling', 900, 60, 10, 10, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('buyer_email.test.global', 'buyer_email.test', 'operations', 'global', 'rolling', 900, 60, 20, 20, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('buyer_email.notice.actor', 'buyer_email.notice', 'operations', 'actor', 'rolling', 86400, 3600, 4, 4, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('buyer_email.notice.unit', 'buyer_email.notice', 'operations', 'unit', 'rolling', 86400, 3600, 4, 4, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('buyer_email.notice.organization', 'buyer_email.notice', 'operations', 'organization', 'rolling', 86400, 3600, 10, 10, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('buyer_email.notice.global', 'buyer_email.notice', 'operations', 'global', 'rolling', 86400, 3600, 20, 20, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.customer_change.recipient.burst', 'email.customer_change', 'operations', 'recipient', 'rolling', 60, 60, 2, 2, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.customer_change.recipient.day', 'email.customer_change', 'operations', 'recipient', 'rolling', 86400, 3600, 6, 6, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.send.customer_change.recipient.burst', 'email.send.customer_change', 'operations', 'recipient', 'rolling', 60, 60, 2, 2, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.send.customer_change.recipient.day', 'email.send.customer_change', 'operations', 'recipient', 'rolling', 86400, 3600, 6, 6, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('customer_change.status.order', 'customer_change.status', 'operations', 'recipient', 'rolling', 60, 60, 30, 30, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.webmail.recipient.burst', 'email.webmail', 'operations', 'recipient', 'rolling', 60, 60, 30, 60, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.webmail.recipient.day', 'email.webmail', 'operations', 'recipient', 'rolling', 86400, 3600, 200, 400, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.send.webmail.recipient.burst', 'email.send.webmail', 'operations', 'recipient', 'rolling', 60, 60, 30, 60, 'none', 0);
INSERT INTO public.abuse_policy_rules VALUES ('email.send.webmail.recipient.day', 'email.send.webmail', 'operations', 'recipient', 'rolling', 86400, 3600, 200, 400, 'none', 0);


--
-- Data for Name: canonical_asset_cutover; Type: TABLE DATA; Schema: public; Owner: postgres
--

INSERT INTO public.canonical_asset_cutover VALUES (true, false, NULL);


--
-- Data for Name: client_sync_component_sources; Type: TABLE DATA; Schema: public; Owner: postgres
--

INSERT INTO public.client_sync_component_sources VALUES (1, 'occasion_config', 'public.images', 'images.occasion', '{id,link,occasion}', '{add_image_record,remove_image_records}', '{}', 'migrate', 'occasion_image_factory', false);
INSERT INTO public.client_sync_component_sources VALUES (1, 'private_inventory', 'eshop.waitlist_offers', 'form -> forms.occasion', '{order_id,revision,form_id,expires_at}', '{execute_waitlist_command_client_sync_v1}', '{}', 'migrate', 'waitlist_offer_factory', false);
INSERT INTO public.client_sync_component_sources VALUES (1, 'private_profile', 'public.user_group_info', 'user_group_info.occasion/members', '{title,description,type,place,data}', '{save_user_group_client_sync_v1,delete_user_group_client_sync_v1,replace_group_assignments_client_sync_v1,import_profiles_client_sync_v1,game_guess_client_sync_v1,delete_occasion_user_client_sync_v1,delete_owned_companion_internal_v1,record_account_deletion_sync_v1,delete_occasion_internal_v1,create_reception_user_v1,import_users_from_tickets_client_sync_v1,cancel_reception_registration_v1}', '{import_user_group_assignments,import_occasion_users_from_csv,delete_occasion_user,delete_occasion_user_ws,game_guess,"process_occasion_auto_import/service ticket import"}', 'migrate', 'user_group_factory', false);
INSERT INTO public.client_sync_component_sources VALUES (1, 'private_profile', 'public.user_groups', 'group -> occasion/members', '{user,group,is_admin}', '{save_user_group_client_sync_v1,delete_user_group_client_sync_v1,replace_group_assignments_client_sync_v1,import_profiles_client_sync_v1,delete_occasion_user_client_sync_v1,delete_owned_companion_internal_v1,record_account_deletion_sync_v1,delete_occasion_internal_v1,create_reception_user_v1,game_guess_client_sync_v1,import_users_from_tickets_client_sync_v1,cancel_reception_registration_v1}', '{import_user_group_assignments,import_occasion_users_from_csv,delete_occasion_user,delete_occasion_user_ws,game_guess,"process_occasion_auto_import/service ticket import"}', 'migrate', 'user_group_membership_factory', false);
INSERT INTO public.client_sync_component_sources VALUES (1, 'private_activity', 'public.activities', 'activities.occasion', '{title,description,data,type,is_hidden,order}', '{publish_activities_client_sync_v1,delete_occasion_user_client_sync_v1,delete_owned_companion_internal_v1,record_account_deletion_sync_v1,delete_occasion_internal_v1,import_users_from_tickets_client_sync_v1,cancel_reception_registration_v1}', '{update_activities,shift_occasion_schedule_backward,"process_occasion_auto_import/service ticket import"}', 'migrate', 'activity_factory', false);
INSERT INTO public.client_sync_component_sources VALUES (1, 'private_activity', 'public.activity_assignments', 'activity -> activities.occasion', '{activity_id,user,start_time,end_time,title,description,data}', '{publish_activities_client_sync_v1,delete_occasion_user_client_sync_v1,delete_owned_companion_internal_v1,record_account_deletion_sync_v1,delete_occasion_internal_v1,import_users_from_tickets_client_sync_v1,cancel_reception_registration_v1}', '{update_activities,shift_occasion_schedule_backward,"process_occasion_auto_import/service ticket import"}', 'migrate', 'activity_assignment_factory', false);
INSERT INTO public.client_sync_component_sources VALUES (1, 'private_activity', 'public.activity_assignment_places', 'assignment -> activity -> occasion', '{assignment_id,place_id}', '{publish_activities_client_sync_v1,delete_occasion_user_client_sync_v1,delete_owned_companion_internal_v1,record_account_deletion_sync_v1,delete_occasion_internal_v1,import_users_from_tickets_client_sync_v1,cancel_reception_registration_v1}', '{update_activities,shift_occasion_schedule_backward,"process_occasion_auto_import/service ticket import"}', 'migrate', 'activity_assignment_factory', false);
INSERT INTO public.client_sync_component_sources VALUES (1, 'private_activity', 'public.activity_assignment_events', 'assignment -> activity -> occasion', '{assignment_id,event_id}', '{publish_activities_client_sync_v1,delete_occasion_user_client_sync_v1,delete_owned_companion_internal_v1,record_account_deletion_sync_v1,delete_occasion_internal_v1,import_users_from_tickets_client_sync_v1,cancel_reception_registration_v1}', '{update_activities,shift_occasion_schedule_backward,"process_occasion_auto_import/service ticket import"}', 'migrate', 'activity_assignment_factory', false);
INSERT INTO public.client_sync_component_sources VALUES (1, 'private_profile', 'public.places', 'places -> owning/referencing groups -> members/companion owners', '{title,description,coordinates,icon,is_hidden,type}', '{save_user_group_client_sync_v1,delete_user_group_client_sync_v1,save_place_client_sync_v1,move_place_client_sync_v1,delete_place_client_sync_v1}', '{save_place_location,"shared map direct DML"}', 'migrate', 'canonical_group_factory', false);
INSERT INTO public.client_sync_component_sources VALUES (1, 'private_inventory', 'eshop.ticket_batches', 'ticket_batches.occasion', '{stock_order_id,snapshot,manifest_hash}', '{create_ticket_batch_client_sync_v1,complete_ticket_batch_resources_internal}', '{}', 'migrate', 'database/tests/eshop/ticket_batches/lifecycle_test.sql', false);
INSERT INTO public.client_sync_component_sources VALUES (1, 'private_inventory', 'eshop.orders', 'orders.occasion', '{source_waitlist_order_id,data,state,email_payment_version}', '{complete_fakturoid_ticket_order_v1,abort_fakturoid_ticket_order_v1,execute_waitlist_command_client_sync_v1,ingest_stripe_payment_internal,decide_stripe_partial_refund_client_sync_v1,sell_ticket_batch_items_client_sync_v1,create_ticket_batch_client_sync_v1,create_ticket_order_client_sync_v1,repair_order_email_client_sync_v1}', '{}', 'migrate', 'waitlist_order_factory', false);
INSERT INTO public.client_sync_component_sources VALUES (1, 'private_inventory', 'eshop.waitlist_offer_slots', 'form -> forms.occasion', '{offer_id,ticket_id,outcome,resulting_order_id}', '{execute_waitlist_command_client_sync_v1,expire_waitlist_offers,abort_fakturoid_ticket_order_v1}', '{}', 'migrate', 'waitlist_slot_factory', false);
INSERT INTO public.client_sync_component_sources VALUES (1, 'private_inventory', 'eshop.stripe_payment_movements', 'attempt_id -> stripe_checkout_attempts.order_id -> orders.occasion', '{provider_id,kind,amount_minor,currency,occurred_at}', '{ingest_stripe_payment_internal}', '{}', 'migrate', 'database/tests/eshop/stripe/create_order_test.sql', false);
INSERT INTO public.client_sync_component_sources VALUES (1, 'private_inventory', 'eshop.stripe_disputes', 'attempt_id -> stripe_checkout_attempts.order_id -> orders.occasion', '{provider_id,amount_minor,status,observed_at}', '{ingest_stripe_payment_internal}', '{}', 'migrate', 'database/tests/eshop/stripe/create_order_test.sql', false);
INSERT INTO public.client_sync_component_sources VALUES (1, 'private_inventory', 'eshop.ticket_batch_items', 'batch_id -> ticket_batches.occasion', '{ticket_id,ordinal,sale_order_id}', '{create_ticket_batch_client_sync_v1,sell_ticket_batch_items_client_sync_v1,void_ticket_batch_items_client_sync_v1}', '{}', 'migrate', 'database/tests/eshop/ticket_batches/lifecycle_test.sql', false);
INSERT INTO public.client_sync_component_sources VALUES (1, 'private_inventory', 'eshop.ticket_batch_document_parts', 'batch_id -> ticket_batches.occasion', '{state,content_digest,byte_count}', '{complete_ticket_batch_resources_internal,claim_ticket_batch_document,complete_ticket_batch_document_internal,fail_ticket_batch_document_internal}', '{}', 'migrate', 'database/tests/eshop/ticket_batches/lifecycle_test.sql', false);
INSERT INTO public.client_sync_component_sources VALUES (1, 'private_inventory', 'eshop.order_product_ticket', 'order -> orders.occasion', '{order,ticket,product}', '{create_ticket_batch_client_sync_v1,sell_ticket_batch_items_client_sync_v1,void_ticket_batch_items_client_sync_v1}', '{}', 'migrate', 'database/tests/eshop/ticket_batches/lifecycle_test.sql', false);
INSERT INTO public.client_sync_component_sources VALUES (1, 'private_inventory', 'eshop.tickets', 'tickets.occasion', '{waitlist_queue_at,data,state}', '{sell_ticket_batch_items_client_sync_v1,create_ticket_batch_client_sync_v1,create_ticket_order_client_sync_v1,storno_order_client_sync_v1,expire_waitlist_offers,abort_fakturoid_ticket_order_v1,void_ticket_batch_items_client_sync_v1,execute_waitlist_command_client_sync_v1,ingest_stripe_payment_internal,storno_tickets_client_sync_v1,decide_stripe_partial_refund_client_sync_v1}', '{}', 'migrate', 'waitlist_ticket_factory', false);
INSERT INTO public.client_sync_component_sources VALUES (1, 'private_inventory', 'eshop.spots', 'spots.occasion', '{order_product_ticket,state}', '{set_ticket_seat_assignments}', '{}', 'migrate', 'database/tests/blueprint/seating_assignment_test.sql', false);
INSERT INTO public.client_sync_component_sources VALUES (1, 'private_inventory', 'public.forms', 'forms.occasion', '{blueprint,waitlist_enabled,data,participant_capacity,capacity_revision,waitlist_offer_duration_seconds,show_remaining_capacity}', '{update_blueprint_client_sync_v1,complete_stripe_connection_flow_internal,storno_order_client_sync_v1,set_ticket_seat_assignments,expire_waitlist_offers,execute_waitlist_command_client_sync_v1,update_form_client_sync_v1,save_occasion_client_sync_v1,storno_tickets_client_sync_v1}', '{}', 'migrate', 'database/tests/blueprint/automatic_form_binding_test.sql', false);


--
-- Data for Name: email_capacity; Type: TABLE DATA; Schema: public; Owner: postgres
--

INSERT INTO public.email_capacity VALUES (true, NULL, NULL, true, NULL, NULL, NULL, NULL, NULL, NULL, true, NULL, NULL, 0, NULL, NULL, '2026-11-11 00:30:19.227983+00', NULL, 1, 2, 2, NULL, NULL);


--
-- Data for Name: email_templates; Type: TABLE DATA; Schema: public; Owner: postgres
--

INSERT INTO public.email_templates VALUES (1, '<p>Obdrželi jsme žádost o smazání účtu v {{appName}}.</p><p><a href="{{confirmationUrl}}">Zkontrolovat a potvrdit smazání účtu</a></p><p>Odkaz platí do {{expiresAt}}. Pouhé otevření odkazu účet nesmaže. Nikomu jej nepřeposílejte.</p>', NULL, 'Potvrďte smazání účtu v {{appName}}', NULL, 'ACCOUNT_DELETION_CONFIRM', NULL, 'Smazání účtu - potvrzení');
INSERT INTO public.email_templates VALUES (2, '<p>Váš účet v {{appName}} byl smazán. Soukromá účastnická data a propojená push identita byly odstraněny; právně vyžadované záznamy mohou zůstat pouze bez přímé identity.</p>', NULL, 'Účet v {{appName}} byl smazán', NULL, 'ACCOUNT_DELETION_COMPLETE', NULL, 'Smazání účtu - dokončeno');
INSERT INTO public.email_templates VALUES (3, '{{appLinks}}', NULL, 'Aplikace {{appName}}', NULL, 'APP_LINKS', NULL, 'Odkazy na aplikaci');
INSERT INTO public.email_templates VALUES (4, '{{orderCommunication}}
{{changeOverview}}
{{balanceReasoning}}
{{fullOrder}}
<p>&nbsp;</p>
<p>Přejeme pěkný den</p>
<p>Organizační tým {{occasionTitle}}</p>', NULL, '{{occasionTitle}} - Změna objednávky - {{orderSymbol}}', NULL, 'TICKET_ORDER_UPDATE', NULL, 'TICKET_ORDER_UPDATE');
INSERT INTO public.email_templates VALUES (5, '{{orderCommunication}}
{{balanceReasoning}}
{{fullOrder}}
<p>Přejeme pěkný den</p>
<p>Organizační tým {{occasionTitle}}</p>', NULL, '{{occasionTitle}} - Připomínka objednávky - {{orderSymbol}}', NULL, 'TICKET_ORDER_REMINDER', NULL, 'TICKET_ORDER_REMINDER');
INSERT INTO public.email_templates VALUES (8, '<h3>{{occasionTitle}}</h3>
{{orderCommunication}}
{{balanceReasoning}}
{{fullOrder}}
<p>Těšíme se na setkání!</p>
<p>Organizační tým {{occasionTitle}}</p>
', NULL, '{{occasionTitle}} - Potvrzení objednávky - {{orderSymbol}}', NULL, 'TICKET_ORDER_CONFIRMATION', NULL, 'TICKET_ORDER_CONFIRMATION');
INSERT INTO public.email_templates VALUES (9, '<h2>{{waitlist_confirmation_heading}}</h2><p>Potvrzujeme přihlášku <strong>{{orderSymbol}}</strong> pro {{participant_phrase}} na {{occasionTitle}}.</p><p>{{waitlist_confirmation_explanation}}</p><p>{{manage_waitlist_button}}</p>', NULL, 'Potvrzení zařazení mezi náhradníky - {{occasionTitle}}', NULL, 'waitlist_confirmation', NULL, NULL);
INSERT INTO public.email_templates VALUES (10, '<h2>{{waitlist_offer_heading}}</h2><p>Pro přihlášku <strong>{{orderSymbol}}</strong> na {{occasionTitle}} nabízíme {{offered_places}}. Nabídka platí do <span style="white-space:nowrap">{{offer_expires_at}}</span>.</p><p>{{waitlist_offer_instructions}}</p><p>{{offer_button}}</p>', NULL, 'Nabídka pro {{offered_places}} - {{occasionTitle}}', NULL, 'waitlist_offer', NULL, NULL);
INSERT INTO public.email_templates VALUES (11, '<h2>{{occasionTitle}}</h2><p>Přehled přihlášky {{orderSymbol}}, objednávek, evidovaných úhrad a vstupenek:</p><p>{{order_overview_button}}</p>', NULL, 'Přehled objednávky - {{occasionTitle}}', NULL, 'ORDER_OVERVIEW', NULL, NULL);
INSERT INTO public.email_templates VALUES (14, '<h2>{{sale_opening_heading}}</h2><p>{{occasionTitle}}</p><p>{{sale_opening_action}}</p><p>{{sale_opening_disclaimer}}</p><p>{{sale_opening_unsubscribe}}</p>', NULL, '{{sale_opening_subject}} - {{occasionTitle}}', NULL, 'sale_opening_opened', NULL, NULL);
INSERT INTO public.email_templates VALUES (6, '{{orderCommunication}}
{{balanceReasoning}}
<p>Těšíme se na setkání!</p>
<p>Organizační tým {{occasionTitle}}</p>
<p>Symbol objednávky: <strong>{{orderSymbol}}</strong></p>', NULL, '{{occasionTitle}} - {{orderStatusSubject}} - {{orderSymbol}}', NULL, 'TICKET_ORDER_PAYMENT_DONE', NULL, 'TICKET_ORDER_PAYMENT_DONE');
INSERT INTO public.email_templates VALUES (12, '<h2>Pozvánka ke spolupráci: {{occasionTitle}}</h2><p>{{appName}} nabízí oprávnění {{roleLabel}}.</p><p><a href="{{invitationUrl}}">Zobrazit a přijmout pozvánku</a></p><p>Pozvánka platí 14 dní. Přihlaste se pozvaným účtem nebo si vytvořte nový účet s vlastním heslem.</p>', NULL, 'Pozvánka ke spolupráci - {{occasionTitle}}', NULL, 'TEAM_INVITATION', NULL, NULL);
INSERT INTO public.email_templates VALUES (13, '<h2>Přístup: {{occasionTitle}}</h2><p>V aplikaci {{appName}} máte přístup s oprávněním {{roleLabel}}.</p><p><a href="{{occasionAdminUrl}}">Otevřít správu</a></p><p>Přihlaste se svým účtem. Pokud heslo neznáte, použijte obnovu hesla. Tato zpráva heslo nemění.</p>', NULL, 'Přístup - {{occasionTitle}}', NULL, 'TEAM_ACCESS_NOTICE', NULL, NULL);
INSERT INTO public.email_templates VALUES (7, '{{orderCommunication}}
{{cancellationSettlement}}
<p>&nbsp;</p>
<p>Přejeme pěkný den</p>
<p>Organizační tým {{occasionTitle}}</p>
<p>Symbol objednávky: <strong>{{orderSymbol}}</strong></p>', NULL, '{{occasionTitle}} - Storno rezervace - {{orderSymbol}}', NULL, 'TICKET_ORDER_STORNO', NULL, 'TICKET_ORDER_STORNO');


--
-- Data for Name: notification_center_maintenance; Type: TABLE DATA; Schema: public; Owner: postgres
--

INSERT INTO public.notification_center_maintenance VALUES ('email-collection', NULL, NULL, '-infinity', 0, 0, 0, 0, 0, NULL, NULL, NULL, NULL);
INSERT INTO public.notification_center_maintenance VALUES ('wake-discovery', NULL, NULL, '-infinity', 0, 0, 0, 0, 0, NULL, NULL, NULL, NULL);


--
-- Data for Name: notification_runtime; Type: TABLE DATA; Schema: public; Owner: postgres
--

INSERT INTO public.notification_runtime VALUES (true, NULL);


--
-- Data for Name: sign_in_email_rule_domains; Type: TABLE DATA; Schema: public; Owner: supabase_admin
--

INSERT INTO public.sign_in_email_rule_domains VALUES ('gmail.com', false);


--
-- Data for Name: wix_billing_activation; Type: TABLE DATA; Schema: public; Owner: postgres
--

INSERT INTO public.wix_billing_activation VALUES ('9c099206-ce3d-43de-bd9d-deb96bb4f51e', false, NULL, NULL, NULL, NULL);


--
-- Name: email_templates_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--



--
-- PostgreSQL database dump complete
--

-- Reuse the canonical, checksum-pinned public font registries.
\ir ../../database/seeds/ticket_font_assets.sql
\ir ../../database/seeds/ticket_font_families.sql

-- Generate installation-local keys instead of exporting replay credentials.
INSERT INTO public.abuse_identity_key VALUES(true,extensions.gen_random_bytes(32));
INSERT INTO public.access_preparation_key VALUES(true,extensions.gen_random_bytes(32));
INSERT INTO eshop.bank_sync_review_signing_key(singleton) VALUES(true);
INSERT INTO eshop.checkout_origin_signing_key(singleton,secret,app_id,organization_id)
VALUES(true,extensions.gen_random_bytes(32),'9c099206-ce3d-43de-bd9d-deb96bb4f51e',3);
INSERT INTO public.newsletter_token_secret(secret) VALUES(extensions.gen_random_bytes(32));

-- Replay installation-local cron definitions in their historical order.
DO $$ DECLARE job bigint; BEGIN
 IF EXISTS(SELECT 1 FROM pg_extension WHERE extname='pg_cron') THEN
  SELECT jobid INTO job FROM cron.job WHERE jobname='festapp_meta_purchase_delivery';
  IF job IS NULL THEN
   IF NOT EXISTS(SELECT 1 FROM cron.job) AND NOT (SELECT is_called FROM cron.jobid_seq) THEN
    PERFORM pg_catalog.setval('cron.jobid_seq',1,true);
   END IF;
   job:=cron.schedule('festapp_meta_purchase_delivery','* * * * *','SELECT public.wake_meta_purchase_worker()');
   PERFORM cron.alter_job(job,active:=false);
  END IF;
  PERFORM cron.schedule('festapp_organizer_sender_dns','*/5 * * * *','SELECT public.wake_organizer_sender_dns_checks()');
  PERFORM cron.schedule('festapp_organizer_sender_dns','*/5 * * * *','SELECT public.wake_organizer_sender_dns_checks()');
 END IF;
END $$;
SELECT pg_catalog.setval('eshop.apple_ticket_wallet_update_tag',1,'f');
SELECT pg_catalog.setval('eshop.bank_account_requests_id_seq',1,'f');
SELECT pg_catalog.setval('eshop.bank_account_users_id_seq',1,'f');
SELECT pg_catalog.setval('eshop.bank_accounts_id_seq',1,'f');
SELECT pg_catalog.setval('eshop.bank_sync_connections_id_seq',1,'f');
SELECT pg_catalog.setval('eshop.bank_sync_observation_ids',1,'f');
SELECT pg_catalog.setval('eshop.blueprints_id_seq',1,'f');
SELECT pg_catalog.setval('eshop.cancellation_policies_id_seq',1,'f');
SELECT pg_catalog.setval('eshop.discount_code_audit_id_seq',1,'f');
SELECT pg_catalog.setval('eshop.discount_codes_id_seq',1,'f');
SELECT pg_catalog.setval('eshop.external_services_id_seq',1,'f');
SELECT pg_catalog.setval('eshop.order_product_ticket_id_seq',1,'f');
SELECT pg_catalog.setval('eshop.orders_history_id_seq',1,'f');
SELECT pg_catalog.setval('eshop.orders_id_seq',1,'f');
SELECT pg_catalog.setval('eshop.payment_info_id_seq',1,'f');
SELECT pg_catalog.setval('eshop.payment_operation_events_id_seq',1,'f');
SELECT pg_catalog.setval('eshop.planned_changes_id_seq',1,'f');
SELECT pg_catalog.setval('eshop.product_inventory_contexts_id_seq',1,'f');
SELECT pg_catalog.setval('eshop.product_price_waves_id_seq',1,'f');
SELECT pg_catalog.setval('eshop.product_types_id_seq',1,'f');
SELECT pg_catalog.setval('eshop.products_id_seq',1,'f');
SELECT pg_catalog.setval('eshop.secrets_id_seq',1,'f');
SELECT pg_catalog.setval('eshop.spots_id_seq',1,'f');
SELECT pg_catalog.setval('eshop.ticket_resale_reference_seq',1,'f');
SELECT pg_catalog.setval('eshop.ticket_wallet_audit_id_seq',1,'f');
SELECT pg_catalog.setval('eshop.tickets_id_seq',1,'f');
SELECT pg_catalog.setval('eshop.transaction_pairing_events_id_seq',1,'f');
SELECT pg_catalog.setval('eshop.transactions_id_seq',1,'f');
SELECT pg_catalog.setval('eshop.transactions_log_id_seq',1,'f');
SELECT pg_catalog.setval('eshop.unit_bank_accounts_id_seq',1,'f');
SELECT pg_catalog.setval('public.account_passkey_assignment_audit_id_seq',1,'f');
SELECT pg_catalog.setval('public.activity_history_id_seq',1,'f');
SELECT pg_catalog.setval('public.cleaning_reports_id_seq',1,'f');
SELECT pg_catalog.setval('public.client_sync_release_revision_seq',1,'f');
SELECT pg_catalog.setval('public.email_messages_id_seq',1,'f');
SELECT pg_catalog.setval('public.email_templates_id_seq',14,'t');
SELECT pg_catalog.setval('public.email_wrappers_id_seq',1,'f');
SELECT pg_catalog.setval('public.event_feedback_id_seq',1,'f');
SELECT pg_catalog.setval('public.event_groups_event_parent_seq',1,'f');
SELECT pg_catalog.setval('public.events_id_seq',1,'f');
SELECT pg_catalog.setval('public.exclusive_groups_id_seq',1,'f');
SELECT pg_catalog.setval('public.external_sync_maps_id_seq',1,'f');
SELECT pg_catalog.setval('public.form_fields_id_seq',1,'f');
SELECT pg_catalog.setval('public.forms_id_seq',1,'f');
SELECT pg_catalog.setval('public.icons_id_seq',1,'f');
SELECT pg_catalog.setval('public.images_id_seq',1,'f');
SELECT pg_catalog.setval('public.information_hidden_id_seq',1,'f');
SELECT pg_catalog.setval('public.information_id_seq',1,'f');
SELECT pg_catalog.setval('public.inventory_contexts_id_seq',1,'f');
SELECT pg_catalog.setval('public.inventory_pools_id_seq',1,'f');
SELECT pg_catalog.setval('public.log_app_config_id_seq',1,'f');
SELECT pg_catalog.setval('public.log_emails_id_seq',1,'f');
SELECT pg_catalog.setval('public.manager_passkey_policy_audit_id_seq',1,'f');
SELECT pg_catalog.setval('public.news_id_seq',1,'f');
SELECT pg_catalog.setval('public.occasions_hidden_id_seq',1,'f');
SELECT pg_catalog.setval('public.occasions_id_seq',1,'f');
SELECT pg_catalog.setval('public.organizations_id_seq',1,'f');
SELECT pg_catalog.setval('public.passkey_recovery_audit_id_seq',1,'f');
SELECT pg_catalog.setval('public.path_groups_id_seq',1,'f');
SELECT pg_catalog.setval('public.place_types_id_seq',1,'f');
SELECT pg_catalog.setval('public.places_id_seq',1,'f');
SELECT pg_catalog.setval('public.request_secrets_id_seq',1,'f');
SELECT pg_catalog.setval('public.resource_slots_id_seq',1,'f');
SELECT pg_catalog.setval('public.resources_id_seq',1,'f');
SELECT pg_catalog.setval('public.role_info_id_seq',1,'f');
SELECT pg_catalog.setval('public.speaker_topics_id_seq',1,'f');
SELECT pg_catalog.setval('public.speakers_id_seq',1,'f');
SELECT pg_catalog.setval('public.unit_legal_profile_audit_id_seq',1,'f');
SELECT pg_catalog.setval('public.units_id_seq',1,'f');
SELECT pg_catalog.setval('public.user_group_info_id_seq',1,'f');
