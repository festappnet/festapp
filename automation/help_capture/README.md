# Repeatable help captures

The canonical scenario catalogue is
`docs/development/public-help-walkthrough-2026-10-25.json`. Its chapters own
steps, expected outcomes, screenshot identities and unverified boundaries.
`automation/release/help/media.json` owns published files, dimensions, captions
and hashes. These files are versioned; `.private/` logs are supporting evidence,
not the only source of scenario instructions. The catalogue includes manual
walkthroughs; it is not a fully automated end-to-end test suite.

All Festapp help captures must use **light** mode, regardless of the workstation
appearance. In the real web client call `ThemeService.setMode('light')`, persist
that preference and check that `body.dark-mode` is absent before every shot.
For Flutter select the actual application's light theme before starting the
chapter. External-site modal backdrops and PDF viewer chrome are not application
themes. Never recolor an existing screenshot or inject a successful RPC result.

All visible example data must match the guide's locale, including event and
form names, organizers, product names, field labels, venue names and addresses.
For Czech guides use natural Czech examples such as “Slavnostní ples U Lípy”,
“Spolek U Lípy” and “Vstupenka s místenkou”; use English equivalents for English
guides. Technical fixture labels such as “Synthetic seats” or “Synthetic
Organizer” belong only in internal metadata, never in published captures.
Localize the disposable fixture before capturing each locale, then recapture the
real UI and refresh the media hashes. Do not translate screenshots by painting
over them. Keep fixture IDs and routing keys stable for automated tests.

Use an isolated headless agent-browser session, synthetic data and a disposable
local backend. Follow `festapp-local-e2e` for a fresh Flutter/local-backend setup;
reuse an already running owned fixture when available. Never use production
credentials or repeat order/admission/settings writes against production.

## Existing-event settings

The `event-settings-current-20261112` chapter in the canonical catalogue records
the current Czech administration walkthrough, source hashes and runtime-only
loopback adapters. It owns the two `cs/administration/event-settings-*` media
identities used by the existing-event guide. Follow that chapter instead of
reusing the October settings capture.

A current-schema backend is required. The older navigation seed contains a
schemaVersion-2 ticket layout that current whole-event saves reject. In the
owned disposable fixture, use the valid schemaVersion-3 layout from
`test/fixtures/ticket_layout/layouts.json`, resolve its product references to that
fixture's actual products and require `validate_ticket_layout_references` to
succeed before walking through Save and reopening the settings. Keep the real
save RPC and validation enabled; a rejected save is not persistence evidence.

## Scanner errors and settings

`scanner_light.py` captures scanner settings, error and check-in states in Czech and English, using
actual local Auth/RPC responses and the current webclient UI. Requirements:
Python 3, agent-browser, a running webclient configured exclusively for the local
backend, a scanner code, an editor account and an existing used ticket belonging
to the synthetic occasion. The October 25 fixture is named Slavnostní ples U Lípy.
Provide current fixture identifiers rather than depending on yesterday's IDs.

```sh
export HELP_CAPTURE_EMAIL='<local editor email>'
export HELP_CAPTURE_PASSWORD='<local editor password>'
python3 automation/help_capture/scanner_light.py \
  --origin http://127.0.0.1:57982 \
  --scan-code '<fixture scanner code>' \
  --occasion '<fixture occasion ID>' \
  --ticket '<Czech used fixture ticket symbol>' \
  --ticket-en '<English used fixture ticket symbol>' \
  --locale-command "$PWD/automation/help_capture/scanner_fixture_localize.sh" \
  --search-command "$PWD/automation/help_capture/scanner_fixture_search.sh"
```

The supplied guarded commands target only the retained `festapp-wizard-help-20261025` fixture and event 2. The locale command accepts `cs` or `en` and localizes all visible event, form,
product and ticket-holder data in the owned disposable database. Use natural
examples for each locale. For a recent used result, set only the used fixture
ticket's `updated_at` to five minutes before capture; do not alter a receipt.
The search command accepts `off` or `on` and changes both
`scanner_settings.config.manual_search.tickets` and `.users` for that fixture.
The script opens a fresh scanner session with search off to capture an actual
failed ticket lookup, then restores search and opens a fresh session for the
ordinary search walkthrough. Both commands must reject unrelated databases. The
script restores search and the Czech fixture in its cleanup.

The script only permits loopback origins. It authenticates through AuthService,
looks up a deliberately missing ticket, opens editor settings, changes a draft
and previews an existing ticket. It does not save settings or confirm admission.
It checks light mode and overflow before capture and updates both provenance
registries after all captures succeed. If a capture fails, review any
partially replaced PNGs before rendering; registry updates are withheld.
A saved-settings/reopen scenario remains a separate manual chapter in the
catalogue. Camera acquisition and offline synchronization remain separate checks.

For the other chapters, repeat the catalogue's real UI actions in order against
a reset local fixture. Use fresh accessibility refs after each state change.
Record actual outcomes, timestamps and hashes in both registries. Preserve
explicitly unverified steps; do not infer success from a screenshot alone.

The `joomla-module-installation` chapter adds the public ZIP install, module
configuration, native article save and public desktop/mobile result. Start the
disposable Joomla environment with `integrations/joomla/scripts/environment.py`.
The CLI readiness probe now runs as `www-data`, so the namespace cache remains
writable by the web installer. Use the official matching cs-CZ language package
for Czech administration captures. Follow the recorded local HTTPS/DNS fixture
boundary; never navigate a synthetic form URL against production. English
captures use the English Joomla administration.

The completed seating follow-up uses its own current-schema Supabase project
`festapp-joomla-help-20261029` (API 59931, PostgreSQL 59932). The Vite fixture
checks its disposable identity before allowing that API. Load the canonical
baseline, reference tenants, ledger and forward migrations using the same
extension-owner/ownership steps as `automation/bootstrap_local_db.sh`; then
load `supabase/seed.sql`, `web_client/tests/fixtures/embedded-checkout/tenant.sql`
and the WordPress fixture fixes. Remove the synthetic migration reference
organization before the embed tenant's fresh-backend check; do not load demo
occasion data into this dedicated embed fixture. Register its disposable marker.
After the fixture fixes and before captures, apply the locale overlay to this
owned local database only:

```sh
docker exec -i supabase_db_festapp-joomla-help-20261029 \
  psql -U postgres -d postgres -v help_locale=cs \
  < automation/help_capture/localize_embed_fixture.sql
```

Use `help_locale=en` for English captures and select the same UI locale. The
overlay is repeatable, keeps the original fixture links as aliases and rejects
unrelated fixture data. Use the localized public link in module screenshots.

The shared embed seed creates V2 geometry and one binding for each of twelve
places directly. Older branch-specific databases with incompatible ledgers
must not be reused for this capture. The completion receipt records a real A1
hold/release through the UI, verified in PostgreSQL, and zero submitted orders.

Generate and inspect self-contained static previews, then run the targeted gates:

```sh
node automation/release/preview_help.mjs
node automation/release/preview_help.mjs --en
node --test automation/tests/help_pages.test.mjs automation/tests/help_search.test.mjs
```

These changes do not publish or deploy help. The production release remains a
separate authorized operation.

## Customer self-service

Run `node web_client/scripts/customer_order_changes_preview.mjs` from the repository.
It leases a verified disposable database and starts loopback PostgREST, the production
Edge handler and the actual order renderer. Its private mode-0600 locator file holds
CS/EN overview URLs. Never print those URLs or verification fragments. Actual queued
prepared mail is decrypted only by the local `/fixture/mail?order_id=...` sink; no
SMTP provider is invoked. Only external queue wake is suppressed by a fixture-only
pre-request function; authorization, throttles, receipts and domain SQL remain real.

In an isolated muted light browser session, open the locale's overview, choose
cancellation, verify the required reason, send the verification email and open its
actual anchor. Capture preview before explicitly submitting the request. Verify
one pending request with the order still valid, then capture desktop and mobile.
Confirm that no date-change action or term selector is offered.
Respect the real minimum 60 seconds between challenge emails per IP and order,
and maximum three per hour. Generic 202 deliberately does not prove mail enqueue.

Use absolute screenshot paths. Register current images and SHA-256 values in
`media.json` and the `customer-self-service-20261115` catalogue chapter. Stop the
owned Node process with SIGTERM, which releases its DB lease, local Edge process,
PostgREST container and private files. Do not stop another session's runtime.

For a ticket transfer recording, start the same harness with
`CUSTOMER_PREVIEW_TRANSFER=1 CUSTOMER_PREVIEW_SEATS=1`. Its Czech and English
orders include two paid tickets, an organizer payout account and a disposable
BankSync connection. The holder's actual invitation is in
`/fixture/mail?order_id=…&recipient=holder`. Open email links in fresh recording
tabs so the document captures the private fragment before the application starts.

The mode-0600 locator also contains a local fixture key. Use it as the
`x-fixture-key` header for the test-only `POST /fixture/bank?order_id=…&direction=incoming`
after acceptance and `direction=outgoing` after payout becomes due. These routes
submit signed synthetic movements to the actual BankSync webhook. The authorized
`GET /fixture/payouts?order_id=…` returns the recorded pending or settled payout.
Keep the fixture key, mail links and private URLs out of the recording.
