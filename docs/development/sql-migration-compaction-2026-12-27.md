# SQL migration compaction, 2026-12-27

The [baseline](../../supabase/baseline/manifest.json) captures main at
`4152e2e8e2a9eafa88fa37f2929e6b407395fe66` through migration
`20261227110100`. It folds 176 forwards into the schema and reference seed and
preserves 793 migration versions. Active SQL falls from 175,127 to 110,085 lines,
a reduction of 65,042 lines (37.1%).

Fresh installs restore the baseline and register the covered ledger versions.
Existing installations use `automation/baseline.py upgrade-local` on a
disposable predecessor to replay missing originals from the digest-verified
archive. The original execution role boundary, order-symbol backfill and frozen
email rehearsal inputs remain available. New forwards go in
`supabase/migrations/`. Production installations use the existing reviewed
migration procedure for individual missing versions.

The snapshot includes the `mail` and `billing` schemas, the application
indexes on Auth users, and the historical PostgreSQL 17 table privileges. The
seed recreates installation-local keys, pinned font data, reference catalogs
and the two cron definitions from the replay. The cron sequence position is
included in the parity check. Three newsletter contact checks use the original
`BETWEEN` syntax to round-trip their catalog expression trees.

## Verification

Each comparison used independent owned containers for the original replay and
the compacted restore, with cron execution disabled. PostgreSQL 15.8 and 17.6
matched on the complete same-major catalog and ACLs, roles and memberships,
extensions, 793 ledger versions, sequence positions and all 20 reference
tables. Both reported zero dangling catalog references.

A populated predecessor at the December 1 baseline replayed all 176 missing
originals through `baseline.py upgrade-local`. A second execution applied zero.
The upgrade preserved IDs and values in 13 fixture datasets, including the
tenant, profile, order and ticket rows. The compacted first-login backfill
created the two expected pending rows, retained the earlier login receipt and
left the outbound queue empty.

The canonical runtime contract and migration layout checks passed. Eleven
targeted SQL files passed on each provider.

The compaction is a repository and clean-install change. Existing production
migration receipts remain the record of what has run on the live database.
