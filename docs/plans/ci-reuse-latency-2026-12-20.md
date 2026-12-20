# Festapp CI latency on 2026-12-20

## Hosted measurements

| Sample | Observation |
| --- | --- |
| [Main b3e97ad34](https://github.com/festappnet/festapp/actions/runs/50646139960) and [PR #1529](https://github.com/festappnet/festapp/pull/1529/checks) | Main was triggered at 15:49 UTC. All 13 PR jobs were still unfinished at merge. The first finished at 15:51:00 and the last at 15:53:34. Several main database jobs first acquired a runner 2-3 minutes after the workflow was created. GitHub's job timestamps show the wait, while these runs alone cannot explain its scheduling cause. |
| [Main 791bd8b20, web and client](https://github.com/festappnet/festapp/actions/runs/50645615391) | A fully reused server-policy job took 37 seconds from runner start. Checkout took 10 seconds, selection about 18 seconds (13.4 discovery and 3.8 revalidation), and the DAG admission took 1 second. Five candidates and three evidence origins required 28 GitHub API requests across both phases. |
| [Main 791bd8b20, Wix and WordPress](https://github.com/festappnet/festapp/actions/runs/50645615296) | Wix exhausted the 20-second discovery budget after 22 candidates and 57 API requests, retained no proofs and executed its full lane in 118 seconds. WordPress spent 14 seconds in selection and ran its full lane in 126 seconds. |
| [Main edb7942f8, web and client](https://github.com/festappnet/festapp/actions/runs/50641233680) | All four jobs reused their complete coverage. They still took 25-29 seconds from runner start, including 10-12 seconds of checkout and 6-10 seconds of selection. The server-policy checkout spent about 9 seconds in Git fetch. |

Run creation to job start, verification on a runner and actual test execution
are distinct parts of end-to-end latency. The current gate requires a green
check on the exact main commit for each canonical job. A successful direct
execution can be reused only after the selector verifies its inputs and its
GitHub job and artifact. The current selector cannot use a result that is
still running at the moment it selects coverage. A reuse-only receipt does
not refresh the original execution's age.

The b3e97ad34 Webmail change also genuinely changes many of today's declared
input fingerprints. In a base-to-head comparison every lane had at least one
changed unit. A migration is an input to shared DB and CMS fixtures, the
migration ownership manifest has backend consumers, and the generated Dart
Webmail copy is in several broad client input groups. Changing those boundaries
requires tracing consumers and proving what an isolated fixture actually loads.

## First implementation

- Classify each commit tree once per lane for its aggregate and unit fingerprints.
- For push or manual history, skip status requests when the original checkout
  has no matching unresolved units. Refresh every matching candidate before it
  can block older evidence or supply a proof. PR selection continues to use the
  validated merge checkout.
- Locally, fingerprinting all 12 server-policy units plus the aggregate across
  12 first-parent commits took a median 1.179 to 0.469 seconds over five runs.
  Each comparison produced the same 156 digests. A separate comparison at
  b3e97ad34 matched every aggregate and unit digest across all 13 lanes.

This measures local fingerprinting, plus a fixture checks that a disjoint push
needs no run-detail request. Hosted savings remain to be measured. The trusted
definition digest changes when selector code changes, so adoption requires a
fresh full-execution baseline before measuring warm reuse.

## Next experiments in priority order

1. Replay a comparable change with every PR job green before merge. Compare
   PR-to-release-gate wall time, total runner time and reuse per unit against
   early merge. Waiting for PR CI can shift time before merge, so evaluate
   both elapsed time and total duplicate work before changing merge policy.
2. Prototype an index keyed by unit fingerprint and trusted definition that
   points to candidate direct run/job/artifact IDs. Treat it as a search hint.
   Keep current-attempt, provenance and freshness verification and preserve
   the rule that a newer matching failed or unresolved run may block old
   evidence. Compare history API calls, timeouts, reuse rate and selector p50/p95
   over successful, failed, cancelled and rerun histories.
3. Benchmark checkout with a narrower history fetch that retains canonical
   ancestry and can fetch an exact historical PR merge commit on demand.
   Measure full reuse from workflow creation to the last required green
   check, including runner queue. Use 15 seconds from runner start as an
   initial full-reuse target and report queue time separately.
4. Trace real migration, generated Dart and runtime dependencies of each broad
   test unit. Narrow inputs only after proving which data and code each
   fixture loads. Preserve full migration replay and runtime upgrade coverage
   for the actual shared database.

## Implementation plan

1. Keep the existing required jobs and verification rules. Report exact input
   differences between two revisions, including projected paths, registry
   changes, and required preparation. Use this report to review any test
   whose reason for executing is unclear.
2. Remove backend inputs from the two Wix lightweight units where their
   executors have no database dependency. Retain the Edge handler and shared
   modules imported by the quick transport tests, and all database inputs in
   the installed CMS fixture. Pin the expected positive and negative cases.
3. Overlap the current-attempt run query with the job query for historical
   runs that appear eligible. Consume both in the existing order and resolve
   an updated attempt before using the job. Keep the original minimal request
   path for obviously ineligible candidates and fresh revalidation before
   provisioning.
4. Benchmark blobless full history against the current checkout. Adopt it for
   canonical lanes only if it preserves ancestry and materially reduces the
   checkout cost. Compare repository-growth checks and historical evidence
   before enabling a new checkout configuration.
5. Check the CI unit suite and test registry. Produce a job-level read-only
   timing report for the PR-to-main experiment. Compare hosted warm reuse once
   the new trusted CI definition has established direct execution evidence.

A persistent evidence index can be evaluated against the new measurements.
It cannot let an old pass outrank a newer matching failure or replace
verification of the producer, attempt and artifact. This implementation keeps
GitHub run history canonical and introduces no separate evidence store.

## Implementation evidence

- The PR #1529 Actions jobs ran 13 full lanes, took 279 seconds from earliest
  workflow creation to the last required green job and used 2,450 total runner
  seconds. Runner waits were 6-13 seconds. Its main commit ran nine full lanes,
  three mixed lanes and one fully reused lane, took 400 seconds, and used
  2,340 runner seconds. Runner waits were 8-179 seconds. The
  database-service-regressions job finished last in both cohorts. These are
  baseline observations for early merge, before the implementation.
- Impact analysis with the proposed map on b3e97ad34 recommends rerunning
  `wix-cms` and its required `wix-install`. The two lightweight Wix units
  have identical inputs. The previous map invalidated all three test units.
- A local GitHub fetch and checkout of the same revision and refs took 20.8
  seconds with blobless history (141.2 MB of packs) and 29.6 seconds with full
  blobs (288.7 MB). These are one measurement per configuration from the
  workstation. The blobless clone verified the historical #1529 merge from
  its receipt source SHA, matched all 12 server-policy unit fingerprints and
  produced the same repository growth count of 301. That check took 2.8
  seconds including on-demand fetches.
- A concurrency fixture requires the status and jobs requests to overlap and
  proves that a failed query for a stale attempt cannot supply a job. Existing
  coverage verifies failed and unresolved runs, artifact provenance and
  exact-source release admission.

## Follow-up latency pass

The main cost of the blobless checkout was materializing the current tree.
In a same-revision comparison, a complete blobless checkout took 18.7 seconds
and transferred 141.2 MB. Checkout of only the CI scripts and manifests took
3.3 seconds and transferred 9.6 MB. The sparse clone ran the growth guard in
0.6 seconds with the same count of 301. Restoring the complete working tree
took 12.3 seconds in that run. Another trial used shallow checkout followed by
a targeted unshallow fetch and took 29.8 seconds. The implemented path keeps
full ancestry and defers restoring the rest of the tree until selection
requires test execution.

A read-only trial against three real historical server-policy origins reduced
median GitHub revalidation I/O from 3.88 to 1.05 seconds across three trials
per configuration. The same three run, attempt, job and artifact bindings
were checked. Requests fell from 10 to 9 because GitHub already supplies the
current repository ID. The benchmark warmed the artifact archive cache to
match revalidation after discovery. This measures provenance I/O separately
from selection, runner scheduling and local input hashing.

Validation ran 144 Python CI tests and 5 growth-guard tests. An isolated
checkout ran the committed inventory and growth guard with app sources absent.
A selection that required execution restored the complete checkout, and its
worktree inventory matched the committed inventory. The first hosted run of
the new CI definition will establish the execution baseline needed for a
comparable reuse measurement.
