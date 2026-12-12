# CI input reuse follow-up

1. Scope pending PR checks to their own ref. Keep terminal failures and matching
   pending main inputs as reasons to execute. Admit a finished lane while its
   siblings run only after the existing attempt, artifact and checkout checks.
2. Assign generated help to the web release contract, keeping exact Wix,
   WordPress and MCP help dependencies. Narrow translation inputs only for
   audited database and authentication scenarios that do not load UI catalogs.
3. Run the selector, registry and release gate tests. Compare per-unit input
   selection against the December 12 commits used in the audit. Preserve the
   exact-main release gate and the 90-day direct execution evidence window.

## Local verification

- 129 CI Python tests and 29 help and MCP reference tests passed. The canonical
  inventory and `git diff --check` passed.
- With the new map, `automation/release/help/en/orders.html` belongs to 5 of 58
  units (previously 50) and `assets/translations/cs.json` belongs to 41
  (previously 44).
- Recomputing fingerprints for `c3eea6cec2` to `ef90befacb` found 41 changed
  units under the new map versus 51 under the previous map. This measures input
  invalidation. Preparation dependencies and available evidence determine the
  actual hosted execution count.
- The first hosted run after the selector definition changes must establish
  new evidence. Subsequent runs can use the updated rules.
