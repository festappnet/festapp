# Canonical email delivery - operator runbook

The canonical queue architecture and its original deployment were recorded on
2026-10-04. Those receipts document the approved tenants, versions, acceptance
and feedback at that time; they do not establish today's pause state, installed
bundle, quotas or unresolved-message count. See the
[Edge cutover](../../docs/plans/canonical-email-delivery-EDGE-CUTOVER-2026-10-04.md)
and [production record](../../docs/plans/canonical-email-delivery-PRODUCTION-2026-10-04.md).
The current delivery boundary is also summarized in [SES setup](../../docs/setup/aws_ses.md).

## Routine maintenance on the existing queue

Resolve the selected tenant and canonical database through
[protected backend access](../../.agents/skills/festapp-backend-access/SKILL.md).
Inspect current queue health, provider capacity and unknown/in-flight sends
without exposing message bodies or credentials. Run the read-only
`automation/email-delivery/check-readiness.sql` against that identity-verified
target with `ON_ERROR_STOP=1`; it checks producer access and missing account
templates without sending a canary.

A change to SQL, the Function bundle/router or provider configuration needs the
exact reviewed release sequence and affected scope. Preserve snapshot encryption
keys and durable intents. Record whether the queue was already paused; do not
unpause an operator pause just because a deployment completed. Never replay the
original migration below on an already migrated database. Use new forward
migrations and the [canonical bundle path](../../docs/backend/edge_functions.md#deployment).


## Authority and compatibility

PostgreSQL `email_messages`, `email_attempts`, `email_delivery_events` and `email_capacity` are the only delivery authority. Producers enqueue transactionally; `pg_net` wakes after commit; the dispatcher prepares one encrypted immutable snapshot; the same Edge Function reserves one fenced send; signed SNS events reconcile delivery. `accepted` means SES accepted the message, not delivery or a human reading it. Open/click are provider observations, not proof of reading. Disabled tracking and absent observations remain distinct.

Public sender routes and existing payload/response contracts remain adapters. Older clients without request IDs join an unresolved current intent. Explicit manual ticket resend gets its own request ID after a known terminal outcome; pending or unknown current ticket sends are joined. Existing templates, wrappers, attachment lists, OTPs and verification links remain valid. Old invitation counts also read legacy SMTP logs; these logs do not become canonical delivery proof. Old attempted sends and implicit paid-ticket backlog become `unknown`, not automatically resent. Historical IDs and dedupe tombstones remain.

The confirmation must be accepted (or explicitly cancelled/expired) before dependent order messages can send. A dead/unknown confirmation blocks successors until operator resolution. Do not cancel an uncertain parent solely to force its children through. Product edits invalidate the old version; the existing sent-order behavior remains, and an explicit resend renders the new version.

Follow the [production host access runbook](../../docs/operations/supabase-self-hosted/production-host-access.md) for named administration and SSH access migration.

## Release checks and original deployment evidence

1. Resolve the requested tenant's `project.conf` and live activation document. Match activation generation, organization, SSH host, active runtime database and `current_database()` using the named backend administration connection. Do not use former cloud credentials as an alternative. On 2026-10-04 all 11 active tenant activation documents matched canonical generation 1 and their configured organizations. The protected host and runtime database matched festapp-supabase-rehearsal-01 / festapp_rehearsal_20260909220601.
2. Inventory deployed sender routes, cron jobs, Auth SMTP/hook settings, function bundle, Fakturoid release/abort gates and current in-flight work. Save a database backup and a copy of runtime configuration and function bundle under the existing protected operational process. Never print credentials or decrypted bodies.
3. Resolve the actual SES account and region, verified sender and reply-to, production access, sending enabled, rate/daily quota, configuration sets and the allocation if Mendelio shares the account. Read quotas, never probe them by sending a batch. Every Festapp instance/project must use the same database authority and queue worker; separate singleton tables cannot enforce an account-wide budget. Shared external senders require explicit allocated rate/daily budget.
4. Review `feedback-infrastructure.json` against the target account, validate the template with AWS and deploy within the approved production rollout. It defines three SES configuration sets, signed SNS v2 HTTPS feedback, source-account/source-configuration-set topic policy, bounded delivery retries, encrypted 14-day SQS dead-letter retention and its alarm. Configure an existing monitored alarm topic. Record topic/configuration-set identities and confirm the HTTPS subscription. The festapp-canonical-email-feedback CloudFormation stack reached CREATE_COMPLETE on 2026-10-04. Its HTTPS subscription is now confirmed on the production handler; the owner subscription to festapp-email-operations is confirmed for bujnmi@gmail.com.
5. Build the reviewed production function bundle from clean canonical main. `process-email-queue` prepares and sends through `_shared/emailSender.ts` in the existing pinned Supabase Edge Runtime. The router removes `EMAIL_SES_*` from every other worker environment. `docker-compose.email.yml` injects these credentials into the runtime master; no separate sender service, gateway URL/token, or image is used. For upgrades, pause the queue, drain in-flight work, preserve the payload key, install the bundle/router and recreate only the functions container. Remove the former sender container, image and staged image archive; do not restore it as a fallback.

SES sender permissions: `ses:SendEmail` for the approved sender/configuration sets; read `ses:GetAccount`, `ses:GetEmailIdentity`, `ses:GetConfigurationSetEventDestinations`; and signed `sts:GetCallerIdentity` to assert credential ownership. Restrict sender/configuration-set/region where the AWS policy supports it. The authenticated `process-email-queue` worker alone receives `EMAIL_SES_ACCESS_KEY_ID`, `EMAIL_SES_SECRET_ACCESS_KEY` and optional session token. Neither ordinary functions nor clients receive AWS credentials.

Set all required variables in the overlay from the verified tenant/runtime authority, not this repository's test fixtures. Use a base64 32-byte `EMAIL_PAYLOAD_KEY`, and a signed GoTrue `AUTH_EMAIL_HOOK_SECRET` in `v1,whsec_<base64-secret>` format. `AUTH_EMAIL_PUBLIC_URL` is the public HTTPS Auth API origin; `APP_LINKS_ORGANIZATION_ID` must match activation. Preserve the payload key until all retained pending/unknown snapshots have been reconciled; rotating it without a migration makes those snapshots unreadable.

Use the exact verified SNS topic ARN. The security configuration set must have no OPEN/CLICK destination; transactional tracking can observe OPEN but cannot rewrite clicks. Engagement OPEN/CLICK is optional, only for public URLs accepted by the conservative origin/path allowlist. Queries, fragments and sensitive links disable click rewriting. The sender preflight fails closed if sender identity, credential account, quota or event/tracking configuration differs.

Approved Festapp allocation: 2 emails/second and 10,000 emails/day, as requested by the user on 2026-10-04. This is a Festapp allocation within the shared account, not an account quota increase; the queue still applies its safety reserves. Owner alerts: bujnmi@gmail.com through the confirmed operations SNS subscription.

## Historical first-cutover sequence

The following sequence records the original transition from the legacy queue.
It is not the default procedure for a routine release. Verify applied migrations
and the exact current architecture before a separately scoped recovery.

1. Enter maintenance and stop old workers/cron/direct SMTP senders before changing schema. Record any possible in-flight SMTP acceptance and retain it as unknown.
2. Apply only the reviewed `20261003200000_canonical_email_delivery.sql` migration to the asserted database. It is transactional and starts with `email_capacity.paused=true`. Its sources can be regenerated with `python3 automation/email-delivery/build-migration.py`. Do not reapply historical migrations or apply unrelated pending migrations.
3. Atomically install the reviewed canonical function bundle/router and email environment overlay. The worker uses a service-only expiring machine proof, not a public JWT bypass. Install the signed GoTrue hook with SMTP disabled. Keep the queue paused throughout. Install the canonical recovery cron and bank synchronization configuration; confirm no old queue/ticket cron remains.
4. Set `email_capacity.account_id`, `region`, `shared_account`, `allocated_rate`, `allocated_daily` and `worker_url` from verified facts. For a shared account both allocations are mandatory. Quota freshness lasts 15 minutes; quota refresh validates actual AWS identity, sender and event destinations. The rate has a 20% reserve and the daily limit has a 10% reserve; in-flight/unknown reservations remain counted. Concurrency defaults to two preparations and two sends. Capacity deferral does not consume retries.
5. Within the approved production rollout, run designated single-message live canaries, including approved SES simulator cases, and observe durable acceptance, signed delivery/bounce feedback and idempotent domain post-actions. Exercise a stopped worker/lost wake, feedback outage and replay, and an accepted-send database failure. This is a functional gate, not a capacity test. Record actual commit-to-claim/preparation/acceptance latency; no real SES latency has been measured locally.
6. Apply the scoped follow-up `20261006090000_email_permissions_and_templates.sql`; never replay the original cutover on an already migrated database. Apply `20261006100000_email_extensions_schema_owner.sql` as the verified `extensions` schema owner (`supabase_admin` on the canonical runtime). The ordinary `postgres` operator does not own this schema and its GRANT only produces a warning; the follow-up fails if the grant did not take effect. Run `automation/email-delivery/check-readiness.sql` through the identity-verified SQL connection with `ON_ERROR_STOP=1`. It must pass before unpausing or releasing producers. It reads metadata only and does not send emails. Unpause only after live gates pass. Watch `get_email_delivery_health()` and the scoped admin history/overview. Verify expiry, stale quota/circuit, feedback lag, unknown messages and post-action failures. Never restore SMTP as a fallback.

## Incidents and feedback replay

The service-only health RPC reports queue age/states, preparation timing, provider feedback lag/unmatched events, quota freshness, worker heartbeat, circuits and post-action backlog. Tenant UI exposes scoped redacted attempts/events and prioritizes trouble over later successful messages. Admin history filters state/kind/date/order/user/occasion and can switch to organization scope; scope permissions are enforced by SQL.

Producer readiness also reports `producer_access_ok`, `missing_account_templates`,
and alerts `producer_permissions_missing` / `account_templates_missing`. These
cover failures before a queue row exists. The schema grant belongs to the shared
runtime role; anon/authenticated gain no new privileges. Account defaults reuse
the verified CSM template content with dynamic branding and the recipient
organization's wrapper. Existing template overrides retain precedence.

SQL producer contract tests switch to the actual `service_role`. The isolated
rehearsal starts with its production schema-access denial, applies the follow-up,
and runs the read-only readiness gate. Admin-only fixture tests cannot replace
these checks. Acceptance remains distinct from provider-confirmed delivery.

A successful provider send followed by a database failure stays fenced. Sending-lease expiry becomes `unknown`. Do not automatically retry it. Use provider message ID, trusted signed events or an explicit provider investigation to reconcile with `reconcile_unknown_email(message_uuid, decision, evidence, provider_id)`. Decisions are `accepted`, `cancelled` or `known_not_accepted`; `known_not_accepted` requires evidence that the provider did not accept it. Save evidence without secrets. A confirmation with a known fatal failure requires an audited operator decision about cancellation before successors can proceed.

The SNS handler returns success only after the event batch commits. Database failure returns 503; duplicate/out-of-order events are idempotent and trouble cannot be erased by a later success. Keep unmatched events for later correlation. Monitor the SNS dead-letter alarm and oldest message during outages. Replay the original signed SNS envelope from the authorized incoming DLQ workflow to the same exact-topic verifier, then confirm journal persistence before deleting the DLQ item. If SNS stored only an inner SES body, obtain a fresh authentic SNS delivery through the authorized AWS path; do not bypass signature verification or mint a fake signature. Replay feedback, never resend the original email. Logical event identity is stable across SNS redelivery IDs.

Expired/terminal sensitive ciphertext is erased by recovery; operational bodies expire after 30 days and provider events after 90 days. Dedupe tombstones and correlation remain. Keep recovery running even while paused. When enabled and idle, recovery also wakes the same worker for a missing or older-than-five-minute quota snapshot; worker reservations coalesce refreshes and no email intent is created. A cancelled/used ticket is never revived by acceptance post-actions. Payment removal, changed reminder settings/deadlines and source versions invalidate old pending intents at both claim and send.

## Historical local cutover fixture

Only the dedicated disposable database on port 55434 is allowed. Do not point these commands at production. `rehearse-local.sh` recreates only project `festapp-email-tests-pg15`, imports main snapshot `c2c5634f72287a86a1b2f55e58ea63727f53ac0f`, installs legacy fixtures and the new migration, asserts compatibility, and disables local cron. It leaves the queue paused for inspection.

The snapshot selects migration *filenames* through `git ls-tree`, but baseline
and migration bytes are read from the current checkout with `psql -f`; this is
not an immutable replay of that Git SHA. The harness installs only its selected
historical cutover/follow-up set, not the full current migration tail. Keep its
working revision and observed results with the evidence. For ordinary current
SQL regressions use [the standard local database](../../docs/setup/local_development.md).

```sh
EMAIL_LOCAL_REHEARSAL=1 bash automation/email-delivery/rehearse-local.sh
DATABASE_URL='postgresql://postgres:postgres@127.0.0.1:55434/postgres?sslmode=disable' node web_client/scripts/run_db_tests.js /emails/ reminder surcharge storno_reminder client_sync reset_user_password_permissions deadline_change race_overpay full_deposit overpayment invitation_delivery_status update_ticket_products
EMAIL_TEST_DATABASE_URL='postgresql://postgres:postgres@127.0.0.1:55434/postgres' node --test automation/tests/email_delivery_database.test.mjs
EMAIL_NATIVE_REHEARSAL=1 deno test --allow-env --allow-net --allow-read --allow-run automation/email-delivery/native-gotrue-test.ts
```

The current SQL runner exits nonzero for files still failing after sequential retry. Inspect its selected-file count and summary too: a filter matching no tests exits zero. The pg_net test sends one local machine wake and races the same intent across two connections. The pinned GoTrue test uses no SMTP/SES and checks signed enqueue, outage, and both secure email-change links. None of these is a load or synthetic batch test.

Provider contracts: [SES SendEmail](https://docs.aws.amazon.com/ses/latest/APIReference-V2/API_SendEmail.html), [SES GetAccount](https://docs.aws.amazon.com/ses/latest/APIReference-V2/API_GetAccount.html), [STS identity](https://docs.aws.amazon.com/STS/latest/APIReference/API_GetCallerIdentity.html), [signed Auth hook](https://supabase.com/docs/guides/auth/auth-hooks/send-email-hook), [self-hosted hooks](https://supabase.com/docs/guides/self-hosting/self-hosted-auth-hooks), [SNS topic signature configuration](https://docs.aws.amazon.com/AWSCloudFormation/latest/TemplateReference/aws-resource-sns-topic.html).

### Disposable ticket-mode rehearsal

After preparing the local disposable database with
`automation/bootstrap_local_db.sh`, run from `web_client`:

```sh
DATABASE_URL=postgresql://postgres:postgres@127.0.0.1:55432/postgres \
  pnpm exec node ../automation/email-delivery/rehearse-ticket-delivery.mjs
```

The runner rejects nonlocal databases and requires the bootstrap disposable
identity. Renderer RPCs execute with `SET LOCAL ROLE service_role`, including
order details, ticket details, products and template resolution. The CI
`seat-delivery` unit runs this rehearsal and the six-kind order email SQL test;
that test also calls the actual renderer RPCs under the runtime role, rather
than stopping after enqueue. A missing seating table read grant fails the test.

A rollback-only
transaction exercises paid transitions, the canonical queue, encrypted prepared
snapshots, send fencing, SES stubs, post-actions and repeated admission for all
three modes. The Deno adapter has no network permission. No provider credentials,
real payment or mailbox are used. It writes a self-contained email preview to
`/tmp/festapp-ticket-email-previews/index.html` (override with
`TICKET_EMAIL_PREVIEW_DIR`). These generated codes cease to exist after rollback.
This does not replace approved real-mail-client checks before production inline
activation.

## Buyer notices

Run the following checks on a disposable runtime. The rehearsal invokes the
service-role renderer RPC under a valid lease and passes the serialized message
to an in-memory SES sink. Deno has no network permission. The concurrency
rehearsal creates committed fixture rows, so give it a dedicated DB lease.

```sh
python3 automation/local_db/runtime.py exec -- node automation/email-delivery/rehearse-buyer-email.mjs
python3 automation/local_db/runtime.py exec -- node automation/email-delivery/buyer-email-concurrency.mjs
```

The feature starts disabled. A separately authorized activation adds one row
to `public.buyer_email_activation` for the verified tenant ID. Identify the
batch by the receipt UUID. Inspect state counts with
`public.buyer_email_counts_internal(batch_uuid)` and queue metadata filtered
by `buyer_email_batch_id`. Avoid selecting recipients, content or prepared
payloads in operator output. Apply the existing reconciliation runbook to
unknown provider attempts. For rollback, remove only the selected tenant's
activation row. Reapproval uses a new legal profile revision and does not
resume the old batch. Worker rollback needs a verified drain of buyer notices
that could still be claimed.

Measure the pilot's eligible audience (500 recipient and 5,000 candidate order
caps), send availability and actual queue latency, including Auth and tickets.
The admission gate reserves a fifth of the otherwise usable rolling daily
allocation and the send gate gives due Auth and transactional/commitment
intents precedence. Start the pilot only after the release gates for the
worker, forward database migration and client pass. Confirm the deployment
sequence and tenant separately before applying production changes.

## Newsletter delivery

On the canonical self-hosted backend, use `install-organizer-sender-recovery.sh`
from the reviewed release tree with the verified `FESTAPP_RUNTIME_DATABASE` and
`FESTAPP_ORGANIZER_SENDER_INSTALL_ACK=install-canonical-organizer-sender-recovery`.
Pause and drain email first. The script applies the three pinned sender and
newsletter migrations together and registers the DNS check every five minutes
in the `postgres` control database. The application database retains its cron
stubs. Install and restart the matching Functions bundle before resuming mail.

When SES marks a new Easy DKIM identity as failed, the verifier checks all three
current CNAME targets before restarting the provider check with its existing key
length. The provisioner needs `ses:PutEmailIdentityDkimSigningAttributes`
restricted to tagged organizer identities. Identities already authorized for
sending and non-Easy-DKIM identities are excluded from this restart.

The default sending identity is `newsletter@news.vstupenky.online` in SES
`eu-central-1`. The queue worker uses `EMAIL_SES_NEWSLETTER_SET=festapp-marketing`
and `EMAIL_SES_NEWSLETTER_FROM=newsletter@news.vstupenky.online`.
Set `NEWSLETTER_UNSUBSCRIBE_URL=https://api.festapp.net/functions/v1/newsletter-unsubscribe`
in the canonical Functions environment. The public ingress strips the token
before proxy access logs and the handler accepts a body-based one-click POST.

1. With an authorized AWS CLI profile, run `python3 automation/email-delivery/newsletter-ses.py --feedback-topic <canonical-topic-arn> --apply`. The script checks the account and region and creates missing dedicated SES resources. Publish its DNS records as DNS-only in the zone. Confirm the parent DMARC policy applies to the sending subdomain. Use `--require-verified` for the final readback.
2. Attach the checked-in `ses-organizer-provisioner-iam-policy.json` to a dedicated SES provisioning principal in the same AWS account. Project its credentials via `EMAIL_SES_PROVISIONER_ACCESS_KEY_ID` and `EMAIL_SES_PROVISIONER_SECRET_ACCESS_KEY`, with the optional `EMAIL_SES_PROVISIONER_SESSION_TOKEN`. Verify that only `organizer-email-sender` receives them. The provisioner creates the SES sending authorization policy `FestappOrganizerGateway` on each tagged organizer domain after TXT and DKIM verification. It grants the queue principal permission to send from addresses on that domain. Keep `ses:CreateEmailIdentityPolicy` restricted to tagged organizer domain identities and preserve the platform identity exclusions. The provisioner confirms the policy before activating the sender. After rollout, verify previously active senders have completed this check.
   With verified source and canonical host access, use `configure-newsletter-email.py --credentials <root-owned-json>` to preflight the complete overlay. The private file uses `accessKeyId`, `secretAccessKey`, and an optional `sessionToken`. Apply with `--apply` after pausing and draining the queue. Generate the ingress candidate from the installed Caddyfile with `render-caddy.py --newsletter-on <installed-copy>`. Validate the exact candidate and its digest, then use `apply-security-config.sh` with `FESTAPP_SECURITY_CONFIG_ACK=reload-approved-newsletter-unsubscribe-redaction` to reload and compare the active configuration. Restore normal queue operation only after the worker and ingress verifications pass.
3. With a verified organizer, add the full From address in **Email senders**. Publish the shown TXT challenge, then select **Verify DNS**. The worker checks TXT before creating the exact SES domain identity. Publish the three displayed CNAMEs and select **Verify DNS** again. The worker activates the sender after checking the exact identity, account and DKIM status. Repeat with the same address to resume a pending request. Existing SES identities without the managed tag are reserved for operator review. Keep the TXT proof published because the sender checks it at delivery time.
4. Verify the signed SNS feedback route, the trust boundary for public unsubscribe and a controlled raw-message readback. The latter must show aligned DKIM and a signature covering both unsubscribe headers. Verify the controlled test mailbox and the one-click withdrawal behavior before allowing a real mailing.
5. Under the normal tenant release gate, insert the authorized organization into `public.newsletter_delivery_activation` with its exact default address and reviewed recipient and rolling daily caps. Check the existing global reserve, actual transactional queue latency and newsletter complaints. Removing this row pauses newsletter eligibility. A campaign stop leaves delivery events and withdrawal links available.

### Newsletter activity measurement

Newsletter activations default to open tracking. The per-organization
`newsletter_delivery_activation.activity_tracking_enabled` switch can suspend
it. The worker uses the delivery-only configuration set for tests, historical
tracking withdrawals, and installations without an open configuration set.

Provision `festapp-marketing-open` using
`newsletter-ses.py --activity-tracking open --feedback-topic <canonical-topic-arn>`.
Review its existing settings before applying. After promotion through the
canonical Functions configuration procedure, use
`configure-newsletter-email.py --activity-tracking open` with the protected
provisioning credentials and verify the exact set and SNS destination. Check
the SES dashboard engagement settings and verify the delivery-only set does
not inherit open or click tracking. For an existing activation, turn on
`activity_tracking_enabled` only for the verified organization after its
worker configuration has passed verification.

The optional `engagement` mode additionally provisions
`festapp-marketing-engagement`. Enable it only once a test message confirms
that only an allowlisted public action is rewritten. The approved origin
and path must satisfy the existing `EMAIL_SAFE_CLICK_ORIGINS` policy.
Confirm the one-click header and the footer links for newsletter unsubscribe
and organizer privacy in the test message's source.
Published activity events use the existing redacted SNS pipeline. Disable
the organization switch to stop measurement for subsequent send permits.


The worker rechecks exact SES identity and DKIM at send time. For a custom
From address, it also resolves the organizer's live TXT proof. Newsletter
configuration errors stay within the newsletter path. A newsletter complaint
stops new newsletter sends for that tenant for 24 hours while supervisory
review can stop the campaign or remove delivery activation.


### Custom From for order emails

Enable order use from the same verified organizer address. Provision the
`festapp-organizer-transactional` configuration set with the canonical feedback
topic using `newsletter-ses.py --organizer-orders`. Project
`EMAIL_SES_ORGANIZER_ORDER_SET=festapp-organizer-transactional` into the worker
environment and grant the worker `GetConfigurationSetEventDestinations` on
that set. Approve the exact custom address and the set ARN in the worker's
`ses:SendEmail` policy. Check generation and DNS proof before setting the order
default for a verified organizer. Preview the configured From and verify a
controlled order email's raw From, Reply-To and aligned DKIM before enabling
for real orders.

The initial allowlist covers order confirmations, reminders, payment notices,
updates, cancellations and tickets. The configuration set captures delivery
events without opening or click tracking. Account/security messages remain on
the existing platform identities. The worker audits the chosen From. An
unavailable custom identity can fall back to the platform before the first
outbound attempt. The worker preserves the platform sender if the fallback
needs a retry and uses existing unknown-outcome reconciliation after SES.

### Newsletter admission

The activation row sets operator ceilings per admission batch and per rolling 24 hours.
The capacity migration preserves all existing values. To use the full tested
range for an authorized tenant, set `max_recipients=1000` and `max_daily=86400`
on that row only. The latter is the theoretical 24-hour bound at one start per
second. Neither value grants delivery capacity. A tighter reviewed ceiling wins.
Confirmation freezes the complete deduplicated audience as order IDs and
address digests against the approved run. A campaign may exceed today's
capacity. Even at zero available slots the organizer can approve the complete
plan once. New signups never join a confirmed plan.

List and preview report the smaller allowance from the activation, actor,
organization and unit rolling budgets, ordinary backlog, rate and provider
headroom. The unit budget uses fresh verified order evidence. Quota older than
15 minutes, missing shared allocation, pause, open circuit or a recent complaint
can reduce newsletter capacity to zero. Confirmation and tests share the buyer
notice admission lock. Both producers reserve outstanding bulk work against
the same provider ceiling, including attempts since the quota snapshot.
The displayed number is an estimate. Per-recipient and byte checks still run
at enqueue. The worker rechecks consent, priority, rate and quota before
delivery. The original snapshot stays available while admission is pending.

The initial batch admits at most 1000 recipients. The existing minute job
`festapp_canonical_process_email_queue` calls `run_email_delivery_recovery()`
even when no messages are due. Its producer transaction tries one due campaign
in due-time order, at most 100 recipients per tick. The campaign row lock and
nonblocking bulk lock serialize work until commit, before the next transaction
runs `recover_email_delivery()`. A rollback
leaves the waiting rows intact. A mailbox limit defers that recipient. An
unexpected error rolls back the continuation, logs the campaign ID and SQLSTATE,
and delays retry for five minutes while ordinary recovery continues. See the
[email maintenance rollout](../../docs/operations/email-queue-maintenance.md).

Each admitted batch has its own 24-hour run and message expiry. The rolling
organization budget counts only linked recipients in unexpired runs, including
tests. Expired and unknown messages keep their original queue results and
are never readmitted. A missing activation pauses further admission. A new
activation generation, revoked authority or invalid sender stops the campaign.
Unsubscribed, suppressed and reassigned addresses are skipped. Organizer stop
cancels the waiting plan and the existing worker fence blocks further sends.
