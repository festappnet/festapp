# Reduce repeated Festapp CI work

Status: Implemented and verified locally
Verification: standard
Audit base: `aebaf8b279d2eb965472ceb4358f8c141939e61a`
Implementation base: `f2a01f38219ce102559c18e37d43ba4854b59397`

## Outcome and constraints

Make a local, validated change on an isolated branch from canonical main.
Reduce executed units for unrelated changes and make selector fallbacks
observable. Fix the confirmed newsletter ACL regression. GitHub must still
verify every required job and every declared unit on the exact release SHA.
Only directly executed, identical-input results can attest a reused unit.
Unknown paths and unregistered tests must still trigger conservative selection.

## Evidence and execution

1. **Register the existing core tests.** `automation/ci/run.py inventory`
   omits `packages/festapp_core/test/` while `checks.json` executes tests
   from that directory. Register the existing files, extend preflight to
   detect additions and removals, and verify database and installed CMS
   fingerprints remain stable for an existing core test. New, unregistered
   tests must still fail preflight and select the whole scope.
2. **Reduce translation and measurement fan-out.** One Czech catalog edit
   currently touches 41 of 58 unit fingerprints. Use source and fixture
   traces to identify consumers and remove the catalog dependency from
   audited independent groups. Preserve dependencies on shared checkout
   runtime, browser fixtures, locks and the canonical catalogs where used.
   Audit the multi-command `web-measurement` unit and separate independently
   reusable work where the new boundary can be established. Compare the
   old and new selector against representative paths and main changes.
3. **Expose why reuse fell back.** Lookup and revalidation have distinct
   deadlines. Preserve lookup counters through revalidation, record its
   result separately and test the timeout, failure and full-execution paths.
   Keep run ordering, artifact verification, execution markers and release
   admission intact.
4. **Fix the exact ACL expectation.** The current canonical authorization
   job found seven extra owner ACL rows on
   `public.newsletter_activity_optouts`. Verify its canonical declaration
   revokes all API-role access and add it to the existing reviewed source
   map. Upstream PR #1274 merged the same one-line correction during
   execution. Adopt that revision as the branch base and verify its hosted
   result. Run the canonical MCP database lane against a task-owned runtime.
   Preserve exact table and column ACL comparison and fix confirmed,
   in-scope failures found in validation.

## Acceptance

- CI unit tests and inventory pass. Test narrower input ownership and
  fallback behavior against representative old and new paths.
- Run the affected browser or contract scenarios when their execution unit
  changes. Run the canonical MCP database lane with disposable SQL fixtures.
- Record observed invalidation reductions and distinguish them from actual
  hosted runtime. The first changed CI definition requires a fresh baseline.
- Keep production deployment and repository publication outside this execution.

## Result

- Registered 46 existing `festapp_core` tests. Editing
  `test/forms/form_metadata_test.dart` in that package selects 14 units
  including preparation, down from 58. An unregistered test still selects
  full coverage and fails preflight.
- Kept all 12 job names and all 230 nonempty command lines. Split web
  measurement into independent Node contracts and browser fixtures. A help or
  software-version file edit can reuse both results. A Czech catalog edit
  selects 44 units including preparation, down from 47.
- Replayed 18 recent first-parent changes with identical-input evidence assumed
  available. Normalized the old measurement unit into its two command groups
  for comparison and counted preparation. Selected work decreased from 802
  to 760 units. Hosted elapsed time is pending publication and a fresh baseline.
- Passed 133 CI infrastructure tests, inventory and diff validation.
  The local mirror passed all 34 units in `server-policy`, `seat-checkout`,
  `database-regressions` and `mcp-database-contracts` in 406 seconds.
  The run recorded unchanged inputs. Receipt ID `20261213T020239-4ac9bed8d7cc`.
- Upstream PR #1274 corrected the newsletter ACL inventory. The exact local
  comparison passed and the existing release gate verified all 12 required
  GitHub jobs for `f2a01f38219ce102559c18e37d43ba4854b59397`.
