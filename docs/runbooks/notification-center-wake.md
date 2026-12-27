# Notification center wake rollout

The worker receives one coalesced post-commit wake from domain writers. The
one-second cron remains the fallback for eligible delivery retries, prepared
scope deadlines, expired view leases and due digest envelopes. During steady
state, cross-table discovery runs at most once every 15 seconds. With a healthy
scheduler and available worker, budget up to two seconds for indexed deadlines
and up to 17 seconds for a stale retained view or email cursor after a lost wake.
These bounds include the one-second coalescer and one cron tick. Add dispatch
and worker time, and account separately for lock contention, queued batches and
explicit retry or quarantine. Feed, badge, and email context
validate permissions on each read.

Keep the canonical minute maintenance job. It evaluates overdue email problems
and form availability, projects pending recipients, and applies 90-day
retention. The legacy job `festapp_notification_center_3` shares its exact SQL
command, database and schedule. The installer retires the legacy job only when
its database and command match. Preserve the separate five-minute health
invocation and its operational schedule during this rollout.

## Deploy

1. Confirm the canonical database identity, exact migration and worker source
   against the approved release. On the cron control database, record the
   active schedules, commands and job identities. Capture the old function
   definitions for `wake_notification_center()` and `setup_crons(text)`.
   Capture idle and active baselines from `pg_stat_statements` deltas and worker
   health. Check lock and scan budget for the three new indexes on the actual tables.
2. Apply the forward migration through the canonical database release, with
   a bounded lock timeout and its ledger entry in the same transaction. Run
   PostgREST schema reload and confirm the worker's service-only continuation RPC
   is visible. The preceding worker can drain while the new SQL is active.
3. Deploy the approved worker through the existing Functions restart workflow.
   Pause and drain the outbound email worker and use
   `restart-production-functions.py` as documented in the production host
   access runbook. Verify the worker probe and resume the email queue. Run
   `install-notification-center.sh` through the authorized host workflow to
   register the canonical schedules and retire the matched duplicate.
4. Verify one canonical minute SQL maintenance job, the single one-second
   scheduler and the preserved five-minute job. Watch several idle windows
   and an active period. Check commit-to-prepared latency, wake and worker
   counts, oldest projection and email cursor debt, retry and quarantine
   counts, digest idempotency, `get_email_delivery_health()` and cron
   failures. Compare the same observation windows and require stable backlog
   after retiring the extra minute pass. Stop the rollout or roll back if
   sustained debt rises or the normal event-to-prepared latency regresses.

## Roll back

1. Restore the previous worker through the same restart workflow, keeping
   the continuation RPC available until the new worker has drained.
2. Apply an approved corrective migration restoring the captured function
   definitions. Restore the captured schedule using the cron control database
   only if needed to reproduce the previous maintenance capacity. Keep the
   one-second wake running throughout. The auxiliary indexes can remain while recovery is verified.
3. Check live worker and scheduler health, projection and email backlog,
   and idempotent email admission. Keep the projection rows, email collection
   cursors, digest dispatches and `email_messages` intact throughout the
   rollback.
