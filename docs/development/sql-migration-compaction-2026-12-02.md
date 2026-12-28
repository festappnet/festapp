# SQL migration compaction, 2026-12-02

The baseline incorporates the 136 forward migrations on main at
`fa2a59354906cde2262b3a77cdeb8a91c00e5c63`, through
`20261201150000`. The previous baseline and forwards totaled 179,299 SQL
lines. Their replacement schema and reference seed total 117,790 SQL lines,
saving 61,509 lines (34.3%).

Clean installs restore the [baseline](../../supabase/baseline/manifest.json)
and register all 617 migration versions. Existing local databases replay
missing originals from the checksum-verified gzip archive. The upgrade
retains the original statement order, order-symbol backfill boundary and
forward execution role. New migrations still go in `supabase/migrations/`.

The original chain and a fresh restore matched on Supabase PostgreSQL 15.8
and 17.6. The comparison covered the full schema and ACLs, roles and
memberships, extensions, all 617 ledger versions, application sequences,
the disabled Meta cron job and reference rows in 19 tables. The manifest
lists the five timestamps excluded from row comparison. The reference seed
generates four installation-local keys and loads the pinned font seeds.

A populated November predecessor preserved a synthetic organization's ID and
data while migrating its legacy cash selection into the canonical payment
policy. The live production database was outside the scope of this work.

## Layout and unused functions

The [layout formatter](../../automation/compact_baseline_sql.py) reduces
pg_dump headers and blank lines between statements. It preserves all 11,121
SQL statements and every routine body. The schema, seed and new forward now
total 90,869 SQL lines, down another 26,921 lines (22.9%).

The [forward migration](https://github.com/festappnet/festapp/blob/4152e2e8e2a9eafa88fa37f2929e6b407395fe66/supabase/migrations/20261202120000_retire_unused_private_functions.sql)
removes six owner-only routines. They had no callers in application or
database code, scheduled jobs, or catalog dependents. It uses `RESTRICT`
and records their signatures in the canonical absence checks. The snapshot
keeps its existing coverage boundary, so an earlier pending forward can
still be applied in order.

Same-major comparisons on PostgreSQL 15 and 17 verified the compact layout
against the previous snapshot. After applying the new forward, the restored
catalogs showed the six expected routine removals and a ledger of 618
versions.
Seven targeted SQL tests passed. The payment-reference checkout fixture
needed explicit bank payment settings for its new organization and form.
Its earlier failure reproduced on the preceding baseline.

## Shared notification batches and form-link catalogs

Notification projection, captured scope membership and view repair now share
one private batch calculation. Captured views still limit receipts by their
anchor. Live repair still recognizes the recipient's own order actions.
The forward removes both former private signatures.

The two released form-link product catalog RPCs share authorization,
product selection and sales counts. Their response fields and grants remain
compatible with released callers. The shortened response omits description
and product-type title. The extended response includes them.

This pass removes 136 lines from the maintained SQL. The
[217-line forward](https://github.com/festappnet/festapp/blob/4152e2e8e2a9eafa88fa37f2929e6b407395fe66/supabase/migrations/20261202130000_unify_notification_batches_and_form_catalog_reads.sql)
carries the unified definitions to existing databases. Catalog permissions,
response fields, sales counts, notification history and scope authority were
checked by six targeted tests on PostgreSQL 15 and three on PostgreSQL 17.
