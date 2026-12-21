"""CI input invalidation and trusted executed-check reuse boundaries."""
from datetime import datetime, timedelta, timezone
import fnmatch
import hashlib
import os
import json
import copy
from pathlib import Path
import subprocess
import sys
import tempfile
from threading import Barrier
import unittest
from unittest.mock import patch

import selection

ROOT = Path(__file__).resolve().parents[2]
CONTRACT = json.loads((ROOT / 'automation/ci/checks.json').read_text())
POLICY = json.loads((ROOT / selection.POLICY).read_text())
SHA = 'a' * 40
BASE = 'b' * 40
URL = 'https://github.com/fixture/repo/actions/runs/123'


class GlobOwnershipTest(unittest.TestCase):
    def test_compiled_groups_match_fnmatch(self):
        groups = [(), ('',), ('a/?/[!x].js', 'a/**/x*.js', 'čísla/[0-9]', 'literal[[]')]
        for lane in CONTRACT['jobs'].values():
            groups.append(tuple(selection.lane_inputs(lane)))
            groups.extend(tuple(group['inputs']) for group in lane.get('inputGroups', []))
        groups.append(tuple(CONTRACT.get('independentInputs', [])))
        groups.extend(tuple(step['inputs']) for step in CONTRACT['steps'].values() if 'inputs' in step)
        paths = ['', 'a/b/y.js', 'a/b/x.js', 'a/b/c/x\n.js', 'a/B/Y.JS', 'a/b/y.js.extra',
                 'čísla/5', 'literal[', 'unknown/path', '.github/workflows/test.yml']
        paths.extend(entry.split(b'\t', 1)[1].decode() for entry in selection.tree('HEAD')[::101] if entry)
        for patterns in groups:
            match = selection._glob_matcher(patterns)
            for path in paths:
                self.assertEqual(bool(match(os.path.normcase(path))),
                                 any(fnmatch.fnmatch(path, p) for p in patterns), (path, patterns))


class CanonicalTranslationOwnershipTest(unittest.TestCase):
    def test_every_web_catalog_consumer_is_invalidated_by_the_canonical_source(self):
        consumers={name for name,job in CONTRACT['jobs'].items() if 'web_client/**' in selection.lane_inputs(job)}
        # The database runner uses web_client SQL helpers, not its UI catalog.
        consumers.remove('database-regressions')
        for locale in ['cs','en','sk','de','pl','uk','es']:
            self.assertTrue(consumers.issubset(selection.owners(f'assets/translations/{locale}.json',CONTRACT)))

    def test_ui_catalogs_skip_audited_sql_units_but_invalidate_their_real_consumers(self):
        path = 'assets/translations/cs.json'
        self.assertTrue({'seat-authorization', 'seat-orders'}.isdisjoint(
            selection.unit_owners(path, 'seat-checkout', CONTRACT)))
        self.assertTrue({'seat-browser', 'seat-delivery'}.issubset(
            selection.unit_owners(path, 'seat-checkout', CONTRACT)))
        self.assertNotIn('database-regressions', selection.owners(path, CONTRACT))
        for source in ['packages/festapp_contracts/waitlist-email-copy.json',
                       'packages/festapp_core/lib/src/email_templates/email_variables.dart',
                       'lib/components/unit/unit_settings_fields.dart', 'web_client/scripts/run_db_tests.js']:
            self.assertIn('seat-measurement', selection.unit_owners(source, 'database-regressions', CONTRACT), source)


class WebmailOwnershipTest(unittest.TestCase):
    def test_browser_harness_and_test_asset_invalidate_both_viewports(self):
        for path in ('web_client/scripts/test_festapp_webmail.mjs',
                     'web/organizers-media/layout-scout.jpg', 'web_client/pnpm-lock.yaml'):
            matches = selection.unit_owners(path, 'server-policy', CONTRACT)
            self.assertTrue({'webmail-browser-desktop', 'webmail-browser-mobile'}.issubset(matches))
        self.assertIn('webmail-contract', selection.unit_owners(
            'supabase/functions/deno.lock', 'server-policy', CONTRACT))


class MeasurementOwnershipTest(unittest.TestCase):
    def test_measurement_proofs_track_browser_and_generator_inputs_separately(self):
        node = 'web-measurement-contract'
        browser = 'web-measurement'
        generators = 'web-measurement-source-contract'
        for expected, paths in (
            ({node, browser}, [
                'assets/translations/cs.json', 'web_client/public/assets/translations/en.json',
                'workers/form-measurement/src/worker.mjs', 'web_client/pnpm-lock.yaml',
                'web_client/src/components/forms/form_measurement_runtime.js',
                'web_client/public/embed.js',
                'web_client/vendor/venue-layout.tgz', 'web_client/pnpm-patches/example.patch',
                'supabase/functions/_shared/communicationTone.ts', 'supabase/functions/_shared/numberFormatting.ts',
            ]),
            ({node, browser, generators}, [
                'unclassified/shared-input', 'web_client/src/services/authorization_capabilities.js',
                'web_client/src/components/forms/form_measurement_limits.js',
            ]),
            ({node}, [
                'web_client/tests/forms/form_measurement_contract.test.js',
                'web_client/scripts/build_embed.mjs', 'web/index.html',
            ]),
            ({generators}, [
                'automation/generate_authorization_projection.py',
                'automation/authorization/context_capabilities.sql.in',
                'automation/assemble-configuration-migration.py',
                'lib/components/unit/unit_settings_fields.dart', 'database/functions/user_permissions/operation_rules.sql',
                'supabase/migrations/new.sql', 'database/tests/canonical_mutation_source_parity_test.sql',
            ]),
            ({browser}, [
                'web_client/scripts/native_browser.mjs', 'web_client/scripts/test_form_measurement_browser.mjs',
                'web_client/scripts/test_form_measurement_runtime_adversarial.mjs',
            ]),
            (set(), ['automation/release/help/en/orders.html', 'automation/release/software-version.conf']),
        ):
            for path in paths:
                with self.subTest(path=path):
                    owners = selection.unit_owners(path, 'server-policy', CONTRACT)
                    self.assertEqual(owners & {node, browser, generators}, expected)

    def test_measurement_units_install_dependencies_without_requiring_each_others_execution(self):
        steps = CONTRACT['steps']
        browser = 'web-measurement'
        node = 'web-measurement-contract'
        for unit in ('web-startup', node, browser):
            self.assertEqual(steps[unit]['after'], ['web-install'])
        self.assertEqual(steps['web-startup']['resources']['browser'], steps[browser]['resources']['browser'])
        for unit in (node, browser):
            self.assertEqual(steps[unit].get('requires', steps[unit]['after']), ['web-install'])
            self.assertEqual(selection.provisioning_flags([unit], CONTRACT)['browser'], unit == browser)
        self.assertIn('form_measurement*.test.js', steps[node]['script'])
        self.assertEqual(steps[browser]['script'].splitlines(), [
            'pnpm --dir web_client run test:measurement-browser -- --both',
            'pnpm --dir web_client run test:measurement-runtime-browser',
            'pnpm --dir web_client run test:measurement-nested-browser',
            'pnpm --dir web_client run test:measurement-adversarial-browser',
        ])


class HelpDependencyOwnershipTest(unittest.TestCase):
    def test_regular_help_content_only_invalidates_the_web_release_group(self):
        path = 'automation/release/help/en/orders.html'
        self.assertEqual(selection.owners(path, CONTRACT), {'server-policy'})
        self.assertEqual(selection.unit_owners(path, 'server-policy', CONTRACT),
                         {'web-install', 'web-startup', 'renderer-install', 'deploy-contract'})

    def test_shared_help_is_kept_for_all_of_its_consumers(self):
        for path, owners in (
            ('en/wordpress.html', {'wix-quick'}),
            ('embed-generator.html', {'wix-quick'}),
            ('en/embed-generator.html', {'wix-quick', 'wix-cms'}),
            ('help.js', {'wix-quick', 'wix-cms'}),
        ):
            with self.subTest(path=path):
                path = f'automation/release/help/{path}'
                self.assertEqual(selection.unit_owners(path, 'wix-checkout-compatibility', CONTRACT), owners)
        for path in ('help.js', 'en/embed-generator.html'):
            self.assertEqual(selection.unit_owners(f'automation/release/help/{path}',
                                                  'wordpress-checkout-compatibility', CONTRACT), {'wordpress-cms'})
        for path, unit in (('en/ai-agents.html', 'mcp-auth-contract'), ('mcp-reference.json', 'mcp-api-contract')):
            units = selection.unit_owners(f'automation/release/help/{path}', 'backend-policy', CONTRACT)
            self.assertIn(unit, units)
            self.assertIn('deploy-contract', selection.unit_owners(f'automation/release/help/{path}',
                                                                  'server-policy', CONTRACT))


class CmsDependencyOwnershipTest(unittest.TestCase):
    def test_isolated_seat_demo_keeps_web_coverage_without_database_workspaces(self):
        database_jobs = {'database-regressions', 'database-service-regressions'}
        for path in ('seat_demo.js', 'seat_demo_entry.js', 'seat_demo_layout.en.json', 'seat_demo_layout.json'):
            path = f'web_client/src/marketing/{path}'
            with self.subTest(path=path):
                owners = selection.owners(path, CONTRACT)
                self.assertTrue(database_jobs.isdisjoint(owners))
                self.assertIn('web-startup', selection.unit_owners(path, 'server-policy', CONTRACT))
                self.assertIn('seat-browser', selection.unit_owners(path, 'seat-checkout', CONTRACT))
        for path in ('web_client/src/components/forms/order_result.js', 'supabase/migrations/example.sql'):
            self.assertTrue(database_jobs.issubset(selection.owners(path, CONTRACT)))

    def test_server_and_backend_jobs_retain_independent_input_groups(self):
        for lane in ('server-policy', 'backend-policy'):
            job = CONTRACT['jobs'][lane]
            groups = [unit for group in job['inputGroups'] for unit in group['steps']]
            self.assertCountEqual(groups, job['steps'])
        for lane, path, expected in (
            ('backend-policy', 'workers/image-worker/src/index.ts',
             {'image-install', 'image-policy', 'image-preflight', 'image-storage'}),
            ('server-policy', 'automation/release/software-version.conf',
             {'web-install', 'web-startup', 'renderer-install', 'deploy-contract'}),
            ('backend-policy', 'tools/festapp/src/remote/config.mjs',
             {unit for unit in CONTRACT['jobs']['backend-policy']['steps']
              if unit.startswith('mcp-') and unit != 'mcp-web-contract'}),
        ):
            self.assertIn(lane, selection.owners(path, CONTRACT))
            self.assertEqual(selection.unit_owners(path, lane, CONTRACT), expected)

    def test_mcp_web_edits_preserve_unrelated_backend_proofs(self):
        lane = 'backend-policy'
        for path in ('web_client/src/components/forms/waitlist_form.js',
                     'web_client/tests/forms/waitlist_presentation.test.js'):
            self.assertEqual(selection.unit_owners(path, lane, CONTRACT), {'mcp-web-contract'})
        for path in ('web_client/pnpm-lock.yaml', 'web_client/src/theme_config.css',
                     'web_client/src/components/users/connection_page_styles.js',
                     'web_client/src/assets/fonts/fixture.woff2'):
            required = {'mcp-auth-install', 'mcp-auth-contract', 'mcp-web-contract'}
            self.assertTrue(required.issubset(selection.unit_owners(path, lane, CONTRACT)))
        self.assertEqual(selection.unit_owners('web_client/tests/unregistered.test.js', lane, CONTRACT),
                         set(CONTRACT['jobs'][lane]['steps']))

    def test_consolidated_migration_checks_keep_input_ownership(self):
        for lane, owner, name in (
            ('database-regressions', 'seat-measurement', 'configuration'),
            ('database-regressions', 'seat-measurement', 'form-measurement-consent'),
            ('database-regressions', 'seat-measurement', 'form-measurement-consent-bridge'),
            ('seat-checkout', 'seat-delivery', 'apple-ticket-wallet'),
        ):
            path = f'automation/assemble-{name}-migration.py'
            command = f'python3 {path} --check'
            with self.subTest(path=path):
                executors = {unit for unit, row in CONTRACT['steps'].items() if command in row['script'].splitlines()}
                self.assertEqual(executors, {owner})
                self.assertIn(owner, selection.unit_owners(path, lane, CONTRACT))

    def test_wallet_assembler_tracks_recipe_and_shared_migration_helpers(self):
        for path in ('automation/migration_forward_owners.py', 'automation/migration-forward-owners.json',
                     'automation/generate_canonical_source_contract.py', 'automation/apple-ticket-wallet-migration.json'):
            self.assertIn('seat-delivery', selection.unit_owners(path, 'seat-checkout', CONTRACT))

    def test_mcp_source_does_not_invalidate_independent_sql_executors(self):
        independent={'seat-authorization','seat-payments','seat-orders','seat-delivery','seat-browser'}
        for path in ['tools/festapp/src/remote/views.mjs', 'tools/festapp/src/operations/orders.mjs']:
            self.assertTrue(independent.isdisjoint(selection.unit_owners(path,'seat-checkout',CONTRACT)),path)
            self.assertTrue({'seat-mcp-prepare','seat-mcp-authorization','seat-mcp-contracts-1'}
                            .issubset(selection.unit_owners(path,'mcp-database-contracts',CONTRACT)),path)
            self.assertIn('seat-mcp-contracts-2', selection.unit_owners(path,'database-service-regressions',CONTRACT))
        for path in ['database/functions/eshop/finalize_ticket_order.sql','database/tests/helpers/reset_owned_sequences.sql']:
            self.assertTrue(independent.issubset(selection.unit_owners(path,'seat-checkout',CONTRACT)),path)
        self.assertIn('seat-services',selection.unit_owners('tools/festapp/test/postgres.mjs','database-service-regressions',CONTRACT))

    def test_ticket_core_and_edge_have_only_their_actual_platform_inputs(self):
        lane='ticket-preview-and-delivery'
        for path in ['lib/components/occasion_settings/occasion_settings_layout.dart',
                     'test/components/occasion/occasion_setup_feedback_cases.dart']:
            units=selection.unit_owners(path,lane,CONTRACT)
            self.assertIn('ticket-client',units)
            self.assertTrue({'ticket-core','ticket-edge','ticket-install'}.isdisjoint(units))
        self.assertIn('ticket-core',selection.unit_owners('packages/festapp_core/lib/eshop/customer_label.dart',lane,CONTRACT))
        self.assertIn('ticket-edge',selection.unit_owners('supabase/functions/preview-ticket-layout/entrypoint_test.ts',lane,CONTRACT))
        for path in ['test/fixtures/ticket_layout/background.png',
                     'database/fixtures/demo_occasions/concert-layout.json',
                     'assets/brand/apple-wallet/provenance.json']:
            self.assertIn(lane,selection.owners(path,CONTRACT))
            self.assertIn('ticket-edge',selection.unit_owners(path,lane,CONTRACT))
        self.assertIn('ticket-core',selection.unit_owners('assets/email_templates/preview_examples.json',lane,CONTRACT))
        self.assertEqual(selection.unit_owners('unknown_shared/input.dat',lane,CONTRACT),set(CONTRACT['jobs'][lane]['steps']))

    def test_image_health_checker_has_only_actual_consumers(self):
        self.assertEqual(selection.owners('automation/verify_image_service.mjs',CONTRACT),
                         {'server-policy', 'backend-policy'})

    def fingerprints(self, changed):
        import hashlib
        lane='wix-checkout-compatibility'
        paths=['web_client/src/components/forms/form_page.js',changed]
        def tree(sha):
            return [b'100644 blob '+hashlib.sha1((path+('changed' if sha==SHA and path==changed else 'original')).encode()).hexdigest().encode()+b'\t'+path.encode() for path in paths]
        with patch.object(selection,'tree',side_effect=tree):
            return {unit:(selection.fingerprint(BASE,lane,CONTRACT,unit),selection.fingerprint(SHA,lane,CONTRACT,unit)) for unit in ['wix-quick','wix-cms']}

    def test_edge_order_handler_change_reruns_transport_contracts_without_reinstalling_real_cms(self):
        result=self.fingerprints('supabase/functions/send-ticket-order/ticketOrderRpc.ts')
        self.assertEqual(*result['wix-cms'])
        self.assertNotEqual(*result['wix-quick'])

    def test_wix_database_only_change_keeps_lightweight_proofs_and_explains_cms_setup(self):
        path = 'supabase/migrations/20261220210000_webmail_reuse_clear_spam.sql'
        entry = b'100644 blob ' + b'c'*40 + b'\t' + path.encode()
        with patch.object(selection, 'tree', side_effect=lambda sha: [entry] if sha == SHA else []), \
             patch.object(selection, 'definition', return_value='trusted'):
            impact = selection.explain_impact(BASE, SHA, policy=CONTRACT)
        self.assertEqual(impact['jobs']['wix-checkout-compatibility'], {
            'changed': {'wix-cms': {'paths': [path], 'registryChanged': False, 'definitionChanged': False}},
            'preparation': ['wix-install'],
            'unchanged': ['wix-quick', 'wix-adapters'],
        })
        self.assertEqual(selection.unit_owners('supabase/functions/_shared/abuseLimit.ts',
                                               'wix-checkout-compatibility', CONTRACT),
                         {'wix-quick', 'wix-adapters', 'wix-cms'})

    def test_form_schema_browser_and_shared_runtime_changes_still_invalidate_cms(self):
        for path in ['web_client/src/components/forms/form_page.js',
                     'supabase/migrations/20261116120000_bank_multicurrency_availability.sql',
                     'supabase/functions/_shared/communicationTone.ts',
                     'web_client/scripts/test_cms_managed_consent_browser.mjs',
                     'automation/testing/cms_consent_fixture.py','new_area/unclassified.ts']:
            with self.subTest(path=path):
                self.assertNotEqual(*self.fingerprints(path)['wix-cms'])

    def test_canonical_software_version_has_an_explicit_release_contract_owner(self):
        self.assertEqual(selection.owners('automation/release/software-version.conf',CONTRACT),{'server-policy'})

    def test_checkout_ui_does_not_reexecute_unrelated_backend_contracts(self):
        units=selection.unit_owners('web_client/src/components/forms/order_result.js','seat-checkout',CONTRACT)
        self.assertIn('seat-browser',units)
        self.assertNotIn('seat-authorization', units)
        sql = 'database/functions/eshop/finalize_ticket_order.sql'
        self.assertIn('seat-authorization', selection.unit_owners(sql,'seat-checkout',CONTRACT))
        for backend in ['seat-google-auth','seat-notifications','occasion-lifecycle']:
            self.assertIn(backend, selection.unit_owners(sql,'database-regressions',CONTRACT))

    def test_mcp_database_groups_follow_their_backend_and_browser_inputs(self):
        for lane, groups in (
            ('mcp-database-contracts', {'seat-mcp-authorization','seat-mcp-contracts-1'}),
            ('database-service-regressions', {'seat-mcp-contracts-2'}),
        ):
            for path in ['database/functions/eshop/finalize_ticket_order.sql',
                         'tools/festapp/src/operations.mjs',
                         'tools/festapp/scripts/test-postgres.mjs',
                         'database/tests/helpers/authorization_context_reference.sql']:
                self.assertTrue(groups.issubset(selection.unit_owners(path,lane,CONTRACT)),path)
        # The registered Auth browser fixture loads AuthService, RouterService
        # and the public form route. The MCP-only lane has no browser fixture.
        order_result = 'web_client/src/components/forms/order_result.js'
        self.assertIn('seat-mcp-contracts-2',
                      selection.unit_owners(order_result, 'database-service-regressions', CONTRACT))
        self.assertTrue({'seat-mcp-authorization', 'seat-mcp-contracts-1'}.isdisjoint(
            selection.unit_owners(order_result, 'mcp-database-contracts', CONTRACT)))


class VersionProjectionTest(unittest.TestCase):
    def test_real_version_commit_reuses_functional_units_while_startup_and_checkout_still_run(self):
        with tempfile.TemporaryDirectory() as directory:
            root=Path(directory)
            def git(*args):
                return subprocess.check_output(['git',*args],cwd=root,stderr=subprocess.DEVNULL).decode().strip()
            git('init','-q');git('config','user.email','test@example.invalid');git('config','user.name','CI fixture')
            def commit(version):
                files={'web_client/package.json':json.dumps({'name':'festapp-web-client','version':version,'dependencies':{'pg':'8'}},indent=2),
                       'web_client/src/version.js':"// Auto-generated by automation/configure_version.js\nexport const APP_VERSION = '"+version+"+1';\n",
                       'web_client/index.html':'<script>window.__FESTAPP_BUILD_VERSION__ = "'+version+'+1"; start();</script>'}
                for path,body in files.items():
                    target=root/path;target.parent.mkdir(parents=True,exist_ok=True);target.write_text(body)
                git('add','.');git('commit','-qm',version);return git('rev-parse','HEAD')
            before=commit('0.20.625');after=commit('0.20.626')
            with patch.object(selection,'ROOT',root),selection.lookup():
                for lane,unit in [('wix-checkout-compatibility','wix-cms'),('mcp-database-contracts','seat-mcp-prepare'),
                                  ('mcp-database-contracts','seat-mcp-authorization'),('mcp-database-contracts','seat-mcp-contracts-1'),
                                  ('database-service-regressions','seat-mcp-contracts-2')]:
                    self.assertEqual(selection.fingerprint(before,lane,CONTRACT,unit),selection.fingerprint(after,lane,CONTRACT,unit),unit)
                for lane,unit in [('server-policy','web-startup'),('seat-checkout','seat-browser')]:
                    self.assertNotEqual(selection.fingerprint(before,lane,CONTRACT,unit),selection.fingerprint(after,lane,CONTRACT,unit),unit)

    def entry(self,body,path='web_client/package.json',rule='package-version',mode=b'100644'):
        import hashlib
        entry=mode+b' blob '+hashlib.sha1(body.encode()).hexdigest().encode()+b'\t'+path.encode()
        with patch.object(selection,'git',return_value=body.encode()):
            return selection.projected_entry(entry,{path:rule})

    def test_package_version_only_is_stable_but_dependencies_scripts_and_export_order_are_inputs(self):
        base={'name':'festapp-web-client','version':'0.20.625','dependencies':{'pg':'8.0.0'},
              'scripts':{'build':'vite build'},'exports':{'node':'./node.js','default':'./fallback.js'}}
        original=self.entry(json.dumps(base,indent=2))
        self.assertEqual(original,self.entry(json.dumps({**base,'version':'0.20.626'},indent=2)))
        for fields in [{'dependencies':{'pg':'9.0.0'}},{'scripts':{'build':'other command'}},
                       {'exports':{'default':'./fallback.js','node':'./node.js'}},
                       {'unknownFutureField':'new'}]:
            self.assertNotEqual(original,self.entry(json.dumps({**base,**fields},indent=2)))
        self.assertNotEqual(original,self.entry(json.dumps(base,indent=2),mode=b'100755'))

    def test_generated_stamp_and_html_version_only_are_stable_but_code_changes_are_inputs(self):
        for path,rule,template in [
            ('web_client/src/version.js','generated-web-version',"// Auto-generated by automation/configure_version.js\nexport const APP_VERSION = '__VALUE__';\n"),
            ('web_client/index.html','html-build-version','<script>window.__FESTAPP_BUILD_VERSION__ = "__VALUE__"; start();</script>')]:
            before=template.replace('__VALUE__','0.20.625+1156');after=template.replace('__VALUE__','0.20.626+1157')
            original=self.entry(before,path,rule)
            self.assertEqual(original,self.entry(after,path,rule))
            self.assertNotEqual(original,self.entry(after+'\nchangedCode();',path,rule))
        self.assertNotEqual(self.entry('not JSON'),self.entry('different malformed JSON'))
        with self.assertRaisesRegex(ValueError,'Unknown CI input projection'):
            self.entry('{}',rule='unknown-rule')


class ScopedPolicyTest(unittest.TestCase):
    def test_registered_test_in_another_lane_does_not_invalidate_cms(self):
        changed=copy.deepcopy(CONTRACT)
        path='test/sessions/new_ticket_test.dart'
        changed['knownTestInputs'].append(path)
        changed['steps']['ticket-client']['script']+='fvm flutter test --concurrency=1 '+path+'\n'
        with selection.lookup(), patch.object(selection,'tree',return_value=[]):
            cms=selection.fingerprint(BASE,'wix-checkout-compatibility',CONTRACT,'wix-cms')
            self.assertEqual(cms,selection.fingerprint(SHA,'wix-checkout-compatibility',changed,'wix-cms'))
            self.assertNotEqual(selection.fingerprint(BASE,'ticket-preview-and-delivery',CONTRACT,'ticket-client'),
                                selection.fingerprint(SHA,'ticket-preview-and-delivery',changed,'ticket-client'))

    def test_own_contract_environment_and_shared_policy_changes_invalidate(self):
        mutations=[lambda p:p['steps']['wix-cms'].update(script='different command'),
                   lambda p:p['steps']['wix-install'].update(script='different install'),
                   lambda p:p['steps']['wix-cms']['inputs'].append('new/**'),
                   lambda p:p['steps']['wix-cms']['resources'].update(ramMiB=4000),
                   lambda p:p['reusePolicy'].update(maxAgeDays=8),
                   lambda p:p.update(unknownFuturePolicy=True),
                   lambda p:p['knownTestInputs'].append('integrations/tests/new.test.mjs')]
        for mutate in mutations:
            changed=copy.deepcopy(CONTRACT);mutate(changed)
            with self.subTest(mutation=mutate),selection.lookup(),patch.object(selection,'tree',return_value=[]):
                self.assertNotEqual(selection.fingerprint(BASE,'wix-checkout-compatibility',CONTRACT,'wix-cms'),
                                    selection.fingerprint(SHA,'wix-checkout-compatibility',changed,'wix-cms'))

    def test_independent_sibling_command_does_not_reinstall_cms(self):
        changed=copy.deepcopy(CONTRACT)
        changed['steps']['wix-quick']['script']+='\nnode --test another-contract.test.js\n'
        with selection.lookup(),patch.object(selection,'tree',return_value=[]):
            self.assertEqual(selection.fingerprint(BASE,'wix-checkout-compatibility',CONTRACT,'wix-cms'),
                             selection.fingerprint(SHA,'wix-checkout-compatibility',changed,'wix-cms'))
            self.assertNotEqual(selection.fingerprint(BASE,'wix-checkout-compatibility',CONTRACT),
                                selection.fingerprint(SHA,'wix-checkout-compatibility',changed))

    def test_independent_group_input_edit_preserves_sibling_proof(self):
        changed = copy.deepcopy(CONTRACT)
        job = changed['jobs']['backend-policy']
        image = next(group for group in job['inputGroups'] if 'image-storage' in group['steps'])
        image['inputs'].append('automation/image-migration/example.txt')
        with selection.lookup(), patch.object(selection, 'tree', return_value=[]):
            self.assertEqual(selection.fingerprint(BASE,'server-policy',CONTRACT,'web-startup'),
                             selection.fingerprint(SHA,'server-policy',changed,'web-startup'))
            self.assertNotEqual(selection.fingerprint(BASE,'backend-policy',CONTRACT,'image-storage'),
                                selection.fingerprint(SHA,'backend-policy',changed,'image-storage'))

    def test_raw_registry_is_projected_but_executable_ci_remains_trusted(self):
        def entries(sha):
            return b'100644 blob '+sha.encode()+b'\t'+selection.POLICY.encode()+b'\0'+b'100644 blob stable\tautomation/ci/run.py\0'
        with selection.lookup(),patch.object(selection,'git',side_effect=lambda *args:entries(args[3])) as git:
            self.assertEqual(selection.definition(BASE),selection.definition(SHA))
            self.assertIn('.github/actions', git.call_args.args)
        for path in ['automation/ci/run.py','.github/workflows/seat-checkout-regressions.yml']:
            with selection.lookup(),patch.object(selection,'git',side_effect=lambda *args:b'100644 blob '+args[3].encode()+b'\t'+path.encode()+b'\0'):
                self.assertNotEqual(selection.definition(BASE),selection.definition(SHA))
        with selection.lookup(),patch.object(selection,'tree',side_effect=lambda sha:entries(sha).split(b'\0')):
            self.assertEqual(selection.fingerprint(BASE,'wix-checkout-compatibility',CONTRACT,'wix-cms'),
                             selection.fingerprint(SHA,'wix-checkout-compatibility',CONTRACT,'wix-cms'))


class InventoryPreflightTest(unittest.TestCase):
    def test_provisioning_follows_selected_executors(self):
        flags=selection.provisioning_flags
        self.assertEqual(flags([],CONTRACT),dict(flutter=False,sql=False,browser=False,go=False,deno=False,python_yaml=False,webmail_build=False))
        self.assertEqual(flags(['ticket-edge'],CONTRACT),dict(flutter=False,sql=False,browser=False,go=False,deno=True,python_yaml=False,webmail_build=False))
        self.assertTrue(flags(['ticket-core'],CONTRACT)['flutter'])
        self.assertEqual(flags(['ticket-rendering-install','ticket-rendering-client'],CONTRACT),
                         dict(flutter=True,sql=False,browser=False,go=False,deno=False,python_yaml=False,webmail_build=False))
        self.assertTrue(flags(['image-storage'],CONTRACT)['python_yaml'])
        self.assertTrue(flags(['webmail-build'],CONTRACT)['webmail_build'])
        self.assertTrue(flags(['mcp-edge-policy'],CONTRACT)['deno'])
        self.assertFalse(flags(['web-startup'],CONTRACT)['deno'])
        self.assertEqual(flags(['seat-mcp-contracts-1'],CONTRACT),dict(flutter=False,sql=True,browser=False,go=False,deno=False,python_yaml=False,webmail_build=False))
        self.assertEqual(flags(['seat-browser'],CONTRACT),dict(flutter=False,sql=True,browser=True,go=False,deno=False,python_yaml=False,webmail_build=False))
        self.assertTrue(flags(['seat-mcp-contracts-2'],CONTRACT)['go'])
        with self.assertRaises(KeyError):flags(['unregistered-executor'],CONTRACT)

    def test_registration_failure_prevents_selection_and_reuse(self):
        with patch.object(sys,'argv',['selection.py','seat-checkout']), \
             patch.object(selection,'preflight_inventory',side_effect=ValueError('registration failed')), \
             patch.object(selection,'decide') as decide:
            with self.assertRaisesRegex(ValueError,'registration failed'):
                selection.main()
            decide.assert_not_called()


class ApiTransportTest(unittest.TestCase):
    def test_repository_root_has_no_trailing_slash_and_nested_endpoints_keep_separator(self):
        with patch.object(selection,'command',return_value=b'{"id":7}') as call:
            self.assertEqual(selection.api('fixture/repo',''),{'id':7})
            self.assertEqual(call.call_args.args[0],['gh','api','repos/fixture/repo'])
            selection.api('fixture/repo','actions/runs',paginate=True)
            self.assertEqual(call.call_args.args[0],['gh','api','--paginate','--slurp',
                                                    'repos/fixture/repo/actions/runs'])


class InputTreeTest(unittest.TestCase):
    def test_real_git_tree_invalidates_content_modes_names_deletions_and_unknowns(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            def git(*args):
                return subprocess.check_output(['git', *args], cwd=root, stderr=subprocess.DEVNULL).decode().strip()
            git('init', '-q')
            git('config', 'user.email', 'test@example.invalid')
            git('config', 'user.name', 'CI input fixture')
            def commit(path, content):
                target = root / path
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_text(content)
                git('add', '.')
                git('commit', '-qm', path)
                return git('rev-parse', 'HEAD')
            baseline = commit('lib/screen.dart', 'original')
            with patch.object(selection, 'ROOT', root):
                initial = {lane: selection.fingerprint(baseline, lane, POLICY) for lane in CONTRACT['jobs']}
                ui = commit('lib/screen.dart', 'changed')
                self.assertEqual(selection.fingerprint(ui, 'wix-checkout-compatibility', POLICY), initial['wix-checkout-compatibility'])
                self.assertNotEqual(selection.fingerprint(ui, 'navigation-interactions', POLICY), initial['navigation-interactions'])
                documentation = commit('docs/guide.md', 'Documentation only')
                for lane in CONTRACT['jobs']:
                    self.assertEqual(selection.fingerprint(documentation, lane, POLICY),
                                     selection.fingerprint(ui, lane, POLICY))
                for path in ['packages/festapp_core/lib/rules.dart', 'packages/festapp_core/pubspec.lock',
                             'supabase/functions/_shared/ticket-assets/font.ttf', 'test/widgets/example.dart',
                             'automation/ci/selection.py', 'automation/project.conf', 'pubspec.lock',
                             'packages/new_unknown_package/file', 'new-unknown-file']:
                    with self.subTest(path=path):
                        head = commit(path, 'input')
                        self.assertNotEqual(selection.fingerprint(head, 'client-contract', POLICY),
                                            selection.fingerprint(git('rev-parse', 'HEAD^'), 'client-contract', POLICY))
                # Renames, mode changes and deleted inputs must also invalidate.
                before = selection.fingerprint(head, 'client-contract', POLICY)
                git('mv', 'lib/screen.dart', 'lib/renamed.dart')
                git('commit', '-qm', 'rename')
                renamed = selection.fingerprint('HEAD', 'client-contract', POLICY)
                self.assertNotEqual(before, renamed)
                (root / 'lib/renamed.dart').chmod(0o755)
                git('add', 'lib/renamed.dart')
                git('commit', '-qm', 'executable mode')
                mode = selection.fingerprint('HEAD', 'client-contract', POLICY)
                self.assertNotEqual(renamed, mode)
                git('rm', 'lib/renamed.dart')
                git('commit', '-qm', 'delete')
                self.assertNotEqual(mode, selection.fingerprint('HEAD', 'client-contract', POLICY))

    def test_real_pr_merge_tree_squash_rebase_and_changed_base(self):
        with tempfile.TemporaryDirectory() as directory:
            root=Path(directory)
            def git(*args):
                return subprocess.check_output(['git',*args],cwd=root,stderr=subprocess.DEVNULL).decode().strip()
            git('init','-q','-b','main');git('config','user.email','test@example.invalid');git('config','user.name','Merge fixture')
            (root/'lib').mkdir();(root/'lib/screen.dart').write_text('base')
            git('add','.');git('commit','-qm','base');base=git('rev-parse','HEAD')
            git('checkout','-qb','feature');(root/'lib/screen.dart').write_text('feature')
            git('add','.');git('commit','-qm','feature');head=git('rev-parse','HEAD')
            git('checkout','main');git('merge','--no-ff','-m','synthetic merge','feature')
            merge=git('rev-parse','HEAD');git('update-ref','refs/remotes/origin/main',base)
            with patch.object(selection,'ROOT',root):
                selection.validate_checkout(merge,{'event':'pull_request','head_sha':head})
                expected=selection.fingerprint(merge,'navigation-interactions',CONTRACT)
                git('checkout','-qb','squash',base);git('merge','--squash','feature');git('commit','-qm','squash')
                self.assertEqual(selection.fingerprint('HEAD','navigation-interactions',CONTRACT),expected)
                git('checkout','-qb','rebased',base);git('cherry-pick',head)
                self.assertEqual(selection.fingerprint('HEAD','navigation-interactions',CONTRACT),expected)
                # A changed base that contributes source bytes must invalidate.
                (root/'lib/base.dart').write_text('base advanced');git('add','.');git('commit','-qm','changed base')
                self.assertNotEqual(selection.fingerprint('HEAD','navigation-interactions',CONTRACT),expected)
                with self.assertRaises(ValueError):
                    selection.validate_checkout(head,{'event':'pull_request','head_sha':head})

    def test_real_unit_inputs_track_renames_deletions_helpers_and_locks(self):
        with tempfile.TemporaryDirectory() as directory:
            root=Path(directory)
            def git(*args):return subprocess.check_output(['git',*args],cwd=root,stderr=subprocess.DEVNULL).decode().strip()
            git('init','-q');git('config','user.email','test@example.invalid');git('config','user.name','Unit fixture')
            (root/'web_client').mkdir()
            path=root/'web_client/pnpm-lock.yaml';path.write_text('frozen')
            git('add','.');git('commit','-qm','lock')
            with patch.object(selection,'ROOT',root),selection.lookup():
                lane='wix-checkout-compatibility';unit='wix-cms'
                before=selection.fingerprint('HEAD',lane,CONTRACT,unit)
                git('mv','web_client/pnpm-lock.yaml','web_client/pnpm-old.yaml');git('commit','-qm','rename')
                after=selection.fingerprint(git('rev-parse','HEAD'),lane,CONTRACT,unit)
                self.assertNotEqual(before,after)
                git('rm','web_client/pnpm-old.yaml');git('commit','-qm','delete')
                deleted=selection.fingerprint(git('rev-parse','HEAD'),lane,CONTRACT,unit)
                self.assertNotEqual(after,deleted)
                for name in ['integrations/measurement/consent-export.php','automation/testing/cms_consent_fixture.py','web_client/scripts/native_browser.mjs']:
                    file=root/name;file.parent.mkdir(parents=True,exist_ok=True);file.write_text('helper')
                    git('add','.');git('commit','-qm','helper')
                    changed=selection.fingerprint(git('rev-parse','HEAD'),lane,CONTRACT,unit)
                    self.assertNotEqual(deleted,changed);deleted=changed

    def test_shared_contracts_and_new_packages_are_never_excluded(self):
        for path in ['packages/festapp_contracts/email.json', 'packages/new_package/pubspec.yaml',
                     '.github/workflows/new.yml', 'automation/ci/checks.json']:
            self.assertEqual(selection.owners(path, CONTRACT), set(CONTRACT['jobs']))

    def test_local_and_hosted_owners_agree_and_ui_has_no_sql_or_wix_consumer(self):
        import run as runner
        for path in ['lib/screen.dart', 'web_client/src/main.js', 'pubspec.lock',
                     'database/functions/example.sql', 'README.md', 'docs/guide.md', 'unknown',
                     'packages/festapp_contracts/payments.json']:
            self.assertEqual(set(runner.affected([path])), selection.owners(path, CONTRACT))
        self.assertNotIn('seat-checkout', selection.owners('lib/screen.dart', CONTRACT))
        self.assertNotIn('wix-checkout-compatibility', selection.owners('lib/screen.dart', CONTRACT))



class ReusePolicyTest(unittest.TestCase):
    def setUp(self):
        import copy
        self.contract = copy.deepcopy(CONTRACT)
        lane = self.contract['jobs']['backend-policy']
        image_group = next(group for group in lane['inputGroups'] if 'image-storage' in group['steps'])
        lane['steps'] = image_group['steps'][:]
        lane['inputGroups'] = [image_group]
        self.source = BASE
        self.run = dict(id=123, run_number=1, run_attempt=1, head_sha=BASE,
                        repository={'id':7}, head_repository={'id':7}, head_branch='main',
                        event='push', status='completed', conclusion='success',
                        path='.github/workflows/image-upload-regressions.yml',
                        created_at=datetime.now(timezone.utc).isoformat(), html_url=URL)
        self.job = dict(id=456, run_id=123, run_attempt=1, name='backend-policy',
                        status='completed', conclusion='success', html_url=URL+'/job/456',
                        completed_at=datetime.now(timezone.utc).isoformat(),
                        steps=[dict(name='All lane tests executed', conclusion='success'),dict(name='Lane coverage verified',conclusion='success')])
        self.tools = dict(RUNNER_OS='Linux',RUNNER_ARCH='X64',ImageOS='ubuntu24',ImageVersion='fixture',
                          node='22.23.4',pnpm='11.24.0',python='fixture')
        self.receipt = dict(complete=True, dirty=False, inputsUnchanged=True,
                            selectedJobs=['backend-policy'],
                            units={unit: {'status':'PASS','state':'executed','inputSha256':'same-inputs'} for unit in lane['steps']},
                            execution=dict(schemaVersion=2,state='executed',repositoryId=7,runId=123,
                                attempt=1,jobId=456,lane='backend-policy',event='push',workflow=self.run['path'],
                                definition='trusted',checkoutSha=BASE,tree='tested-tree',toolchain=self.tools,
                                inputSha256='same-inputs',inventory=CONTRACT['knownTestInputs']))
        self.artifact = dict(id=99,name='ci-backend-policy-1',expired=False,
                             workflow_run=dict(id=123,repository_id=7,head_repository_id=7,head_sha=BASE))
        self.missing = False
        self.corrupt = False
        self.parents = ('c'*40)+' '+BASE
        self.checkout_available = True
        self.original_contract=copy.deepcopy(self.contract)

    def evaluate(self, fingerprint=None, runs=None, definition=None, consume=False,
                 expire_endpoint=None, expire_unit=None, jobs=None, artifacts=None, before_consume=None,
                 event='push', pr_head_sha=None):
        import hashlib, io, zipfile
        archive = io.BytesIO()
        with zipfile.ZipFile(archive,'w') as bundle:
            bundle.writestr('run/receipt.json', json.dumps(self.receipt))
        payload=archive.getvalue()
        self.artifact['digest']='sha256:'+hashlib.sha256(payload).hexdigest()
        def api(repository, endpoint, paginate=False):
            if endpoint==expire_endpoint:
                selection.LOOKUP.get()['deadline']=0
                raise selection.BudgetExpired('fixture lookup deadline')
            if not endpoint: return {'id':7}
            if endpoint.startswith('actions/runs/') and endpoint.count('/') == 2:
                run_id = int(endpoint.rsplit('/', 1)[1])
                if run_id == self.run['id']:
                    return self.run
                return next(run for run in runs if run['id'] == run_id)
            if endpoint.startswith('actions/workflows/'):
                page = int(endpoint.rsplit('&page=', 1)[1]) if '&page=' in endpoint else 1
                listed = runs if runs is not None else [self.run]
                return {'workflow_runs':listed[(page-1)*100:page*100]}
            if endpoint.endswith('/artifacts?per_page=100'):
                run_id = int(endpoint.split('/')[2])
                return {'artifacts':(artifacts or {}).get(run_id, [] if self.missing else [self.artifact])}
            if endpoint == f'actions/artifacts/{self.artifact["id"]}':
                if self.missing:
                    raise selection.EvidenceArtifactMissing('Deleted before revalidation')
                return self.artifact
            if '/jobs?' in endpoint:
                run_id = int(endpoint.split('/')[2])
                return {'jobs': (jobs or {}).get(run_id, [self.job])}
            raise AssertionError(endpoint)
        def git(*args):
            if args[:2] == ('rev-parse',BASE+'^{tree}'):return b'tested-tree'
            if args[0]=='show':return self.parents.encode()
            if args[0]=='merge-tree':return b'tested-tree'
            if args[0]=='merge-base':
                if not self.checkout_available: raise ValueError('foreign base')
                return b''
            raise AssertionError(args)
        original_verify=selection.verify_execution
        def verify(*args,**kwargs):
            unit=args[-1]
            if unit==expire_unit:
                selection.LOOKUP.get()['deadline']=0
                raise selection.BudgetExpired('fixture verification deadline')
            return original_verify(*args,**kwargs)
        with tempfile.TemporaryDirectory() as directory, \
             patch.object(selection.Path,'home',return_value=Path(directory)), \
             patch.object(selection,'git',side_effect=git), \
             patch.object(selection,'ensure_commit'), \
             patch.object(selection,'source_policy',return_value=self.original_contract), \
             patch.object(selection,'verify_execution',side_effect=verify), \
             patch.object(selection,'definition',side_effect=definition or (lambda *args:'trusted')), \
             patch.object(selection,'fingerprint',side_effect=fingerprint or (lambda *args:'same-inputs')), \
             patch.object(selection,'toolchain',return_value=self.tools), \
             patch.object(selection,'api',side_effect=api), \
             patch.object(selection,'command',return_value=payload+(b'changed' if self.corrupt else b'')):
            ref = 'refs/pull/1/merge' if event == 'pull_request' else 'refs/heads/main'
            result=selection.decide('backend-policy',event,ref,SHA,
                                    'fixture/repo',self.contract,self.contract,pr_head_sha=pr_head_sha)
            if consume:
                if before_consume:
                    before_consume()
                result.update(schemaVersion=2,sha=SHA,lane='backend-policy',definition='trusted')
                with selection.lookup():selection.verify_plan(result,'backend-policy',SHA,'fixture/repo',self.contract)
            return result

    def test_direct_executed_receipt_and_identical_inputs(self):
        result=self.evaluate()
        self.assertFalse(result['run'])
        self.assertEqual(result['source'],BASE)
        self.assertEqual(result['jobId'],456)
        self.assertTrue(self.evaluate(fingerprint=lambda sha,*args:sha)['run'])

    def test_first_internal_pr_check_requires_verified_evidence_for_identical_inputs(self):
        result = self.evaluate(event='pull_request', consume=True)
        self.assertFalse(result['run'])
        self.assertEqual(result['runId'], self.run['id'])
        result = self.evaluate(event='pull_request', fingerprint=lambda sha,*args:sha)
        self.assertTrue(result['run'])
        self.assertEqual(result['execute'], self.contract['jobs']['backend-policy']['steps'])

    def test_host_image_build_id_is_audit_only_but_os_and_pinned_tools_stay_exact(self):
        self.receipt['execution']['toolchain']={**self.tools,'ImageVersion':'other-host-image-build'}
        self.assertFalse(self.evaluate(consume=True)['run'])
        for field in ['RUNNER_OS','RUNNER_ARCH','ImageOS','node','pnpm','python']:
            self.receipt['execution']['toolchain']={**self.tools,field:'different'}
            self.assertTrue(self.evaluate()['run'],field)
        for value in [None,'',123,{'not':'a build ID'}]:
            self.receipt['execution']['toolchain']={**self.tools,'ImageVersion':value}
            self.assertTrue(self.evaluate()['run'])
        self.receipt['execution']['toolchain']={**self.tools,'unknownFutureTool':'unverified'}
        self.assertTrue(self.evaluate()['run'])

    def test_historical_inventory_is_verified_against_its_source_contract(self):
        self.contract['knownTestInputs'].append('test/sessions/new_ticket_test.dart')
        self.assertFalse(self.evaluate(consume=True)['run'])
        # Relabelling old aggregate evidence with today's inventory is rejected.
        self.receipt['execution']['inventory']=self.contract['knownTestInputs']
        self.assertTrue(self.evaluate()['run'])

    def test_current_unit_cannot_reuse_a_different_source_command(self):
        import hashlib
        def digest(sha,lane,policy,unit=None):
            return hashlib.sha256(selection.policy_inputs(lane,policy,unit)).hexdigest()
        self.receipt['execution']['inputSha256']=digest(BASE,'backend-policy',self.original_contract)
        for name,row in self.receipt['units'].items():
            row['inputSha256']=digest(BASE,'backend-policy',self.original_contract,name)
        self.contract['steps']['image-policy']['script']+='\nnew meaningful test'
        result=self.evaluate(fingerprint=digest,consume=True)
        self.assertIn('image-policy',result['execute'])
        self.assertNotIn('image-policy',result['reuse'])

    def test_pr_merge_squash_and_rebase_commit_identity_is_not_input_identity(self):
        self.run['event']='pull_request'
        self.receipt['execution']['event']='pull_request'
        for main_identity in ['merge-result','squash-result','rebase-result']:
            with self.subTest(main=main_identity):
                self.assertFalse(self.evaluate()['run'])
        self.parents=('c'*40)+' '+('d'*40)
        self.assertTrue(self.evaluate()['run'])
        self.parents=('c'*40)+' '+BASE
        self.checkout_available=False
        self.assertTrue(self.evaluate()['run'])

    def test_fork_foreign_repository_attempt_and_expiry_are_rejected(self):
        for field,value in [('head_repository',{'id':8}),('repository',{'id':8}),
                            ('run_attempt',2),('event','pull_request_target'),
                            ('path','.github/workflows/other.yml'),
                            ('created_at',(datetime.now(timezone.utc)-timedelta(days=91)).isoformat())]:
            with self.subTest(field=field):
                old=self.run[field];self.run[field]=value
                self.assertTrue(self.evaluate()['run']);self.run[field]=old

    def test_retention_uses_direct_job_completion_and_allows_an_old_workflow_rerun(self):
        now = datetime.now(timezone.utc)
        self.run.update(created_at=(now-timedelta(days=120)).isoformat(),
                        updated_at=(now-timedelta(days=45)).isoformat(), run_attempt=2)
        self.job.update(completed_at=(now-timedelta(days=45)).isoformat(), run_attempt=2)
        self.receipt['execution']['attempt'] = 2
        self.artifact['name'] = 'ci-backend-policy-2'
        self.assertFalse(self.evaluate(consume=True)['run'])
        self.job['completed_at'] = (now-timedelta(days=91)).isoformat()
        self.assertTrue(self.evaluate()['run'])

    def test_the_ninetieth_day_boundary_and_consumption_recheck(self):
        now = datetime(2026, 11, 19, tzinfo=timezone.utc)
        cutoff, _ = selection.evidence_window(self.contract, now)
        self.assertEqual(cutoff, now-timedelta(days=90))
        self.assertTrue(selection.recent_execution({'completed_at': cutoff.isoformat()}, cutoff, now))
        self.assertFalse(selection.recent_execution(
            {'completed_at': (cutoff-timedelta(seconds=1)).isoformat()}, cutoff, now))
        self.assertFalse(selection.recent_execution(
            {'completed_at': (now+timedelta(seconds=1)).isoformat()}, cutoff, now))

        def expire():
            self.job['completed_at'] = (datetime.now(timezone.utc)-timedelta(days=91)).isoformat()
        with self.assertRaises(ValueError):
            self.evaluate(consume=True, before_consume=expire)

    def test_workflow_history_continues_past_the_first_page(self):
        forks = [dict(self.run, id=1000+index, run_number=1000+index,
                      head_repository={'id':8}) for index in range(100)]
        result = self.evaluate(runs=forks+[self.run], consume=True)
        self.assertFalse(result['run'])
        self.assertEqual(result['runId'], self.run['id'])

    def test_missing_or_expired_newer_artifact_does_not_hide_older_direct_execution(self):
        newer = dict(self.run, id=124, run_number=2)
        job = dict(self.job, id=457, run_id=124)
        expired = {**self.artifact, 'workflow_run':dict(self.artifact['workflow_run'], id=124),
                   'expires_at':(datetime.now(timezone.utc)-timedelta(seconds=1)).isoformat()}
        for stale in ([], [expired]):
            result = self.evaluate(runs=[newer,self.run], jobs={124:[job]}, artifacts={124:stale})
            self.assertFalse(result['run'])
            self.assertEqual(result['runId'], self.run['id'])

    def test_pending_failure_skipped_and_newer_attempt_never_hide_behind_old_success(self):
        for field,value in [('status','in_progress'),('conclusion','skipped')]:
            old=self.run[field];self.run[field]=value
            self.assertTrue(self.evaluate()['run']);self.run[field]=old
        older=dict(self.run)
        self.run['run_attempt']=2;self.run['conclusion']='failure'
        self.assertTrue(self.evaluate(runs=[older,self.run])['run'])

    def test_completed_successful_lane_can_reuse_despite_a_failed_sibling(self):
        self.run['conclusion'] = 'failure'
        sibling = {**self.job, 'id': 457, 'name': 'client-contract', 'conclusion': 'failure'}
        result = self.evaluate(jobs={123: [self.job, sibling]}, consume=True)
        self.assertFalse(result['run'])
        self.assertEqual(set(result['reuse']), set(self.receipt['units']))
        self.job['conclusion'] = 'failure'
        self.assertTrue(self.evaluate(jobs={123: [self.job, sibling]})['run'])

    def test_completed_successful_pr_lane_survives_cancellation_of_siblings(self):
        self.run.update(event='pull_request', conclusion='cancelled')
        self.receipt['execution']['event'] = 'pull_request'
        self.assertFalse(self.evaluate(consume=True)['run'])
        self.job['conclusion'] = 'cancelled'
        self.assertTrue(self.evaluate()['run'])

    def test_cancelled_pr_without_runner_keeps_older_evidence(self):
        cancelled = dict(self.run, id=124, run_number=2, event='pull_request', conclusion='cancelled')
        job = dict(self.job, id=457, run_id=124, conclusion='cancelled', steps=[], runner_id=0, runner_name='')
        result = self.evaluate(runs=[cancelled, self.run], jobs={124: [job]}, consume=True)
        self.assertFalse(result['run'])
        self.assertEqual(result['runId'], self.run['id'])
        self.assertEqual(result['ignoredCancellations'][0]['jobId'], 457)
        for rows in ([{**job, 'name': 'other-lane'}], [{**job, 'runner_id': 99}], [{**job, 'run_attempt': 2}],
                     [{**job, 'steps': [{'name': 'Run canonical regression DAG'}]}],
                     [{**job, 'conclusion': 'failure'}]):
            with self.subTest(rows=rows):
                result = self.evaluate(runs=[cancelled, self.run], jobs={124: rows})
                self.assertTrue(result['run'])
                self.assertFalse(result['reuse'])

        def rerun():
            cancelled.update(status='queued', conclusion=None, run_attempt=2)

        with self.assertRaisesRegex(ValueError, 'Ignored cancelled attempt changed'):
            self.evaluate(runs=[cancelled, self.run], jobs={124: [job]}, consume=True, before_consume=rerun)

    def test_cancelled_main_without_jobs_does_not_block_older_evidence(self):
        cancelled = dict(self.run, id=124, run_number=2, conclusion='cancelled')
        jobs = {124: []}
        result = self.evaluate(runs=[cancelled, self.run], jobs=jobs, consume=True)
        self.assertFalse(result['run'])
        self.assertIsNone(result['ignoredCancellations'][0]['jobId'])

        def late_runner():
            jobs[124] = [dict(self.job, id=457, run_id=124, conclusion='cancelled')]

        with self.assertRaisesRegex(ValueError, 'Ignored cancelled attempt now has runner activity'):
            self.evaluate(runs=[cancelled, self.run], jobs=jobs, consume=True, before_consume=late_runner)
        result = self.evaluate(runs=[cancelled, self.run], jobs=jobs)
        self.assertTrue(result['run'])
        self.assertEqual(result['evidenceBlockers'][0]['runId'], 124)
        self.assertNotIn('ignoredCancellations', result)

    def test_cancelled_setup_is_ignored_only_when_regressions_never_started(self):
        cancelled = dict(self.run, id=124, run_number=2, event='pull_request',
                         head_sha='d'*40, conclusion='cancelled')
        setup = 'Materialize sources for selected tests'
        regression = 'Run canonical regression DAG'
        outcomes = {setup:'cancelled', regression:'skipped', 'All lane tests executed':'skipped',
                    'Some lane tests executed':'skipped', 'Lane coverage verified':'skipped'}

        def evaluate(outcomes, definition=None, consume=False):
            job = dict(self.job, id=457, run_id=124, conclusion='cancelled', runner_id=9,
                       steps=[dict(name=name, status='completed', conclusion=conclusion)
                              for name, conclusion in outcomes.items()])
            return self.evaluate(runs=[cancelled, self.run], jobs={124:[job]},
                                 definition=definition, consume=consume)

        result = evaluate(outcomes, consume=True)
        self.assertFalse(result['run'])
        self.assertEqual(result['ignoredCancellations'][0]['phase'], 'during preparation')
        for mutation in ({regression:'cancelled'}, {regression:'success'},
                         {'Require justification for large repository growth':'failure'},
                         {'Lane coverage verified':'success'}, {setup:'success'}):
            with self.subTest(mutation=mutation):
                result = evaluate({**outcomes, **mutation})
                self.assertTrue(result['run'])
                self.assertEqual(result['evidenceBlockers'][0]['jobId'], 457)
        self.assertTrue(evaluate({key:value for key,value in outcomes.items() if key != regression})['run'])
        self.assertTrue(evaluate(outcomes, definition=lambda sha:
                                 'untrusted' if sha == cancelled['head_sha'] else 'trusted')['run'])

    def test_pending_pr_on_another_ref_does_not_hide_verified_evidence(self):
        pending = dict(self.run, id=124, run_number=2, event='pull_request',
                       head_branch='other-pr', head_sha='d'*40, status='in_progress', conclusion=None)
        job = dict(self.job, run_id=124, status='in_progress', conclusion=None)
        for jobs in ([], [job]):
            with self.subTest(jobs=jobs):
                result = self.evaluate(runs=[pending, self.run], jobs={124: jobs}, consume=True)
                self.assertFalse(result['run'])
                self.assertEqual(result['runId'], self.run['id'])
        with patch.dict(selection.os.environ, {'GITHUB_HEAD_REF': 'this-pr'}):
            self.assertFalse(self.evaluate(runs=[pending, self.run], jobs={124: [job]}, event='pull_request')['run'])
            self.assertTrue(self.evaluate(runs=[pending, self.run], jobs={124: [job]},
                                          event='pull_request', pr_head_sha=pending['head_sha'])['run'])
        with patch.dict(selection.os.environ, {'GITHUB_HEAD_REF': 'other-pr'}):
            self.assertTrue(self.evaluate(runs=[pending, self.run], jobs={124: [job]}, event='pull_request')['run'])
        for binding in ({'head_sha': SHA}, {'head_branch': None}, {'event': 'push', 'head_branch': 'main'}):
            self.assertTrue(self.evaluate(runs=[{**pending, **binding}, self.run], jobs={124: [job]})['run'])

    def test_failed_pr_lane_blocks_older_evidence_while_siblings_are_running(self):
        pending = dict(self.run, id=124, run_number=2, event='pull_request',
                       head_branch='other-pr', status='in_progress', conclusion=None)
        failed = dict(self.job, run_id=124, conclusion='failure')
        result = self.evaluate(runs=[pending, self.run], jobs={124: [failed]})
        self.assertTrue(result['run'])
        self.assertFalse(result['reuse'])

    def test_completed_lane_can_supply_evidence_before_workflow_finishes(self):
        self.run.update(status='in_progress', conclusion=None)
        self.assertFalse(self.evaluate(consume=True)['run'])

        def rerun():
            self.run['run_attempt'] = 2
        with self.assertRaises(ValueError):
            self.evaluate(consume=True, before_consume=rerun)

    def test_skipped_pr_without_regression_steps_does_not_block_valid_evidence(self):
        draft = {**self.run, 'id':124, 'run_number':2, 'event':'pull_request',
                 'conclusion':'skipped'}
        job = {**self.job, 'run_id':124, 'conclusion':'skipped', 'steps':[]}
        result = self.evaluate(runs=[self.run, draft], jobs={124:[job]}, consume=True)
        self.assertFalse(result['run'])
        self.assertEqual({proof['runId'] for proof in result['reuse'].values()}, {123})
        for change in ({'steps':self.job['steps']}, {'run_attempt':2}):
            result = self.evaluate(runs=[self.run, draft], jobs={124:[{**job, **change}]})
            self.assertTrue(result['run'])
            self.assertFalse(result['reuse'])

    def test_disjoint_push_skips_run_status_request(self):
        changed = dict(self.run, id=124, run_number=2, head_sha='d'*40,
                       conclusion='failure')

        def digest(sha, lane, policy, unit=None):
            return 'changed' if sha == changed['head_sha'] else 'same-inputs'

        result = self.evaluate(fingerprint=digest, runs=[changed, self.run],
                               expire_endpoint='actions/runs/124', consume=True)
        self.assertFalse(result['run'])
        self.assertEqual(result['runId'], self.run['id'])

    def test_failed_main_blocks_only_matching_units(self):
        for policy in (self.contract, self.original_contract):
            policy['steps']['image-storage']['after'] = []
        failed = {**self.run, 'id':124, 'run_number':2, 'head_sha':'d'*40,
                  'conclusion':'failure'}
        def digest(sha, lane, policy, unit=None):
            return 'other-inputs' if sha == failed['head_sha'] and unit != 'image-storage' else 'same-inputs'
        failed_job = {**self.job, 'run_id': failed['id'], 'conclusion': 'failure'}
        result = self.evaluate(fingerprint=digest, runs=[self.run, failed], jobs={124: [failed_job]}, consume=True)
        self.assertEqual(result['execute'], ['image-storage'])
        self.assertEqual(set(result['reuse']), {'image-install','image-policy','image-preflight'})
        self.assertEqual(result['evidenceBlockers'], [{
            'runId':124, 'attempt':1, 'event':'push', 'headSha':'d'*40,
            'runStatus':'completed', 'runConclusion':'failure', 'jobId':failed_job['id'],
            'jobStatus':'completed', 'jobConclusion':'failure', 'units':['image-storage'],
        }])

    def test_older_failed_pr_does_not_invalidate_newer_verified_coverage(self):
        for policy in (self.contract, self.original_contract):
            policy['steps']['image-storage']['after'] = []
        self.run['run_number'] = 2
        failed = {**self.run, 'id':122, 'run_number':1, 'event':'pull_request',
                  'conclusion':'failure'}
        def digest(sha, lane, policy, unit=None):
            return 'changed' if sha == SHA and unit == 'image-storage' else 'same-inputs'
        failed_job = {**self.job, 'run_id': failed['id'], 'conclusion': 'failure'}
        result = self.evaluate(fingerprint=digest, runs=[failed, self.run], jobs={122: [failed_job]}, consume=True)
        self.assertEqual(result['execute'], ['image-storage'])
        self.assertEqual(set(result['reuse']), {'image-install','image-policy','image-preflight'})

    def test_artifact_api_binding_digest_deletion_and_payload(self):
        self.missing=True;self.assertTrue(self.evaluate()['run']);self.missing=False
        self.corrupt=True;self.assertTrue(self.evaluate()['run']);self.corrupt=False
        self.artifact['expired']=True;self.assertTrue(self.evaluate()['run']);self.artifact['expired']=False
        for field in ['id','repository_id','head_repository_id','head_sha']:
            old=self.artifact['workflow_run'][field];self.artifact['workflow_run'][field]='foreign'
            self.assertTrue(self.evaluate()['run']);self.artifact['workflow_run'][field]=old
        self.receipt['execution']['repositoryId']=99
        self.assertTrue(self.evaluate()['run'])

    def test_receipt_cannot_chain_or_forge_workflow_toolchain_inventory_checkout(self):
        for field,value in [('state','reused'),('schemaVersion',0),('definition','old'),
                            ('jobId',99),('attempt',2),('tree','head-tree'),('inventory',[]),
                            ('toolchain',{}),('inputSha256','other'),('event','other')]:
            with self.subTest(field=field):
                old=self.receipt['execution'][field];self.receipt['execution'][field]=value
                self.assertTrue(self.evaluate()['run']);self.receipt['execution'][field]=old
        for field,value in [('complete',False),('dirty',True),('inputsUnchanged',False),('units',{})]:
            old=self.receipt[field];self.receipt[field]=value
            self.assertTrue(self.evaluate()['run']);self.receipt[field]=old
        self.assertTrue(self.evaluate(definition=lambda sha:'changed' if sha==SHA else 'trusted')['run'])
        self.assertTrue(self.evaluate(definition=lambda sha:'changed' if sha==BASE else 'trusted')['run'])

    def test_job_api_requires_final_success_and_real_execution(self):
        for field,value in [('run_id',99),('run_attempt',2),('status','in_progress'),
                            ('conclusion','failure'),('steps',[])]:
            old=self.job[field];self.job[field]=value
            self.assertTrue(self.evaluate()['run']);self.job[field]=old

    def test_api_unavailability_runs_tests(self):
        for error in [OSError('offline'),ValueError('bad JSON'),KeyError('missing'),
                      subprocess.CalledProcessError(1,['gh','api'])]:
            with patch.object(selection,'reusable',side_effect=error):
                self.assertTrue(selection.decide('backend-policy','push','refs/heads/main',SHA,
                                                'fixture/repo',CONTRACT,CONTRACT)['run'])

    def test_mixed_coverage_consumes_only_direct_unit_proofs(self):
        # Simulate one changed late unit; its preparation/dependency closure
        # reruns while unchanged independent units retain direct provenance.
        self.contract['steps']['image-storage']['after']=[]
        def digest(sha,lane,policy,unit=None):
            return 'changed' if sha==SHA and unit=='image-storage' else 'same-inputs'
        result=self.evaluate(fingerprint=digest,consume=True)
        self.assertEqual(result['execute'],['image-storage'])
        self.assertEqual(set(result['reuse']),set(self.contract['jobs']['backend-policy']['steps'])-{'image-storage'})

    def test_check_order_is_not_an_unnecessary_runtime_dependency(self):
        import copy
        step=self.contract['steps']['image-storage']
        step['after']=['image-policy']
        step['requires']=['image-install']
        self.original_contract=copy.deepcopy(self.contract)
        baseline=self.evaluate()
        def digest(sha,lane,policy,unit=None):
            return 'changed' if sha==SHA and unit=='image-storage' else 'same-inputs'
        result=self.evaluate(fingerprint=digest,consume=True)
        self.assertEqual(set(result['execute']),{'image-storage','image-install'})
        self.assertEqual(result['repeatSetup'], ['image-install'])
        self.assertIn('image-policy',result['reuse'])
        result['execute'].remove('image-install')
        result['reuse']['image-install']=baseline['reuse']['image-install']
        with patch.object(selection,'definition',return_value='trusted'):
            with self.assertRaisesRegex(ValueError,'Missing execution dependency'):
                selection.verify_plan(result,'backend-policy',SHA,'fixture/repo',self.contract)

    def test_budget_expiry_keeps_verified_units_and_executes_changed_remainder(self):
        self.contract['steps']['image-storage']['after']=[]
        self.original_contract['steps']['image-storage']['after']=[]
        self.run['run_number']=2
        older={**self.run,'id':122,'run_number':1,'event':'pull_request'}
        def digest(sha,lane,policy,unit=None):
            return 'changed' if sha==SHA and unit=='image-storage' else 'same-inputs'
        result=self.evaluate(fingerprint=digest,runs=[older,self.run],
                             expire_endpoint='actions/runs/122',consume=True)
        self.assertEqual(result['execute'],['image-storage'])
        self.assertEqual(set(result['reuse']),{'image-install','image-policy','image-preflight'})
        self.assertIn('budget',result['reason'])
        self.assertEqual({p['source'] for p in result['reuse'].values()},{BASE})

    def test_budget_never_admits_a_unit_whose_verification_did_not_finish(self):
        for policy in (self.contract,self.original_contract):
            for unit in policy['jobs']['backend-policy']['steps']:policy['steps'][unit]['after']=[]
        result=self.evaluate(expire_unit='image-policy',consume=True)
        self.assertEqual(set(result['reuse']),{'image-install'})
        self.assertEqual(set(result['execute']),{'image-policy','image-preflight','image-storage'})
        result=self.evaluate(expire_endpoint='actions/runs/123',consume=True)
        self.assertFalse(result['reuse'])
        self.assertEqual(set(result['execute']),set(self.contract['jobs']['backend-policy']['steps']))

    def test_mixed_receipt_cannot_refresh_a_reused_units_origin(self):
        self.receipt['units']['image-storage']['state']='reused'
        result=self.evaluate()
        self.assertTrue(result['run'])
        self.assertNotIn('image-storage',result.get('reuse',{}))
        self.receipt['execution']['schemaVersion']=1
        self.assertTrue(self.evaluate()['run'])

    def test_incomplete_new_inventory_and_failed_unit_are_not_coverage(self):
        for mutation in ['missing','new','failed','old-toolchain']:
            import copy
            original=copy.deepcopy(self.receipt)
            if mutation=='missing':del self.receipt['units']['image-policy']
            if mutation=='new':self.receipt['units']['new']={'status':'PASS','state':'executed'}
            if mutation=='failed':self.receipt['units']['image-policy']['status']='FAIL'
            if mutation=='old-toolchain':self.receipt['execution']['toolchain']={}
            self.assertTrue(self.evaluate()['run'],mutation)
            self.receipt=original

    def test_reuse_only_job_is_ignored_before_artifact_download(self):
        self.job['steps']=[dict(name='Lane coverage verified',conclusion='success')]
        with patch.object(selection,'read_artifact') as read:
            self.assertTrue(self.evaluate()['run'])
            read.assert_not_called()

    def test_grouped_reuse_does_not_hide_older_direct_execution(self):
        run = dict(self.run, id=124, run_number=2)
        lane = dict(self.job, run_id=124, id=457, conclusion='skipped', steps=[])
        group = dict(self.job, run_id=124, id=458,
                     name=selection.grouped.check_name('image-upload-regressions.yml'),
                     steps=[{'name':selection.grouped.MARKER, 'conclusion':'success'}])
        result = self.evaluate(runs=[run, self.run], jobs={124:[group, lane]}, consume=True)
        self.assertFalse(result['run'])
        self.assertEqual(result['runId'], self.run['id'])
        self.assertTrue(self.evaluate(runs=[run, self.run], jobs={124:[{**group,'steps':[]}, lane]})['run'])

    def test_one_candidate_does_not_repeat_api_or_archive_per_unit(self):
        result=self.evaluate(consume=True)
        self.assertFalse(result['run'])
        self.assertEqual(result['metrics']['candidates'],1)
        # All four units share one immutable origin archive.
        self.assertGreater(result['metrics']['downloadedBytes'],0)

    def test_candidate_refresh_overlaps_requests_and_discards_jobs_from_stale_attempt(self):
        for attempt in (1, 2):
            with self.subTest(attempt=attempt), selection.lookup() as lookup:
                requests_started = Barrier(2)

                def api(repository, endpoint):
                    self.assertIs(selection.LOOKUP.get(), lookup)
                    requests_started.wait(timeout=2)
                    if endpoint == 'actions/runs/123':
                        return dict(self.run, run_attempt=attempt)
                    self.assertEqual(endpoint, 'actions/runs/123/attempts/1/jobs?per_page=100')
                    if attempt != 1:
                        raise ValueError('Old attempt disappeared')
                    return {'jobs': [self.job]}

                with patch.object(selection, 'api', side_effect=api):
                    run, jobs = selection.refresh_candidate('fixture/repo', self.run, 7)
                self.assertEqual(run['run_attempt'], attempt)
                self.assertEqual(jobs, [self.job] if attempt == 1 else None)

    def test_origin_recheck_reads_two_origins_under_one_deadline(self):
        requests_started = Barrier(6)
        second_run = dict(self.run, id=124)
        second_job = dict(self.job, id=457, run_id=124)
        second_artifact = dict(self.artifact, id=100)
        responses = {
            'actions/runs/123': self.run,
            'actions/runs/124': second_run,
            'actions/runs/123/attempts/1/jobs?per_page=100': {'jobs': [self.job]},
            'actions/runs/124/attempts/1/jobs?per_page=100': {'jobs': [second_job]},
            'actions/artifacts/99': self.artifact,
            'actions/artifacts/100': second_artifact,
        }
        with selection.lookup() as lookup:
            def api(repository, endpoint):
                self.assertIs(selection.LOOKUP.get(), lookup)
                requests_started.wait(timeout=2)
                return responses[endpoint]

            with patch.object(selection, 'api', side_effect=api), \
                 patch.object(selection, 'read_execution_archive', return_value=(self.receipt, 'proof')):
                origins = selection.read_latest_origins(
                    'fixture/repo', 'backend-policy', [(123, 1, 99), (124, 1, 100)], 7,
                    'image-upload-regressions.yml', *selection.evidence_window(self.contract))
        self.assertEqual(origins[(123, 1, 99)], (self.run, self.job, self.receipt, 'proof'))
        self.assertEqual(origins[(124, 1, 100)], (second_run, second_job, self.receipt, 'proof'))

    def test_origin_recheck_rejects_artifact_deleted_after_selection(self):
        def delete_artifact():
            self.missing = True
        with self.assertRaises(selection.EvidenceArtifactMissing):
            self.evaluate(consume=True, before_consume=delete_artifact)

    def test_plan_requires_complete_disjoint_coverage_and_dependency_closure(self):
        units=self.contract['jobs']['backend-policy']['steps']
        plan=dict(schemaVersion=2,sha=SHA,lane='backend-policy',definition='trusted',execute=units,reuse={})
        import copy
        with patch.object(selection,'definition',return_value='trusted'):
            selection.verify_plan(plan,'backend-policy',SHA,'fixture/repo',self.contract)
            for field,value in [('execute',[]),('execute',[units[-1]]),('sha',BASE),('schemaVersion',1),('lane','other')]:
                changed=copy.deepcopy(plan);changed[field]=value
                with self.assertRaises(ValueError):selection.verify_plan(changed,'backend-policy',SHA,'fixture/repo',self.contract)

    def test_manual_dispatch_merge_queue_and_rerun_execute(self):
        with patch.object(selection,'reusable') as reuse:
            for event,ref in [('workflow_dispatch','refs/heads/main'),
                              ('merge_group','refs/heads/queue')]:
                self.assertTrue(selection.decide('backend-policy',event,ref,SHA,
                                                'fixture/repo',CONTRACT,CONTRACT)['run'])
            self.assertTrue(selection.decide('backend-policy','push','refs/heads/main',SHA,
                                            'fixture/repo',CONTRACT,CONTRACT,attempt=2)['run'])
            reuse.assert_not_called()


class SelectorBudgetTest(unittest.TestCase):
    def test_unverifiable_reuse_provisions_and_runs_all_lane_units(self):
        lane = 'database-service-regressions'
        units = CONTRACT['jobs'][lane]['steps']
        result = {'run': False, 'execute': [], 'reuse': {unit: {} for unit in units},
                  'metrics': {'apiCalls': 5}}
        for error, outcome in ((selection.BudgetExpired(), 'timeout'), (ValueError('Artifact expired'), 'unavailable')):
            with self.subTest(error=type(error).__name__), \
                 patch.object(selection,'definition',return_value='trusted'), \
                 patch.object(selection,'verify_plan',side_effect=error):
                plan = selection.prepare_plan(result,lane,SHA,'fixture/repo',CONTRACT)
                self.assertTrue(plan['run'])
                self.assertEqual(plan['execute'],units)
                self.assertEqual(plan['reuse'],{})
                self.assertEqual(plan['metrics']['apiCalls'],5)
                self.assertEqual(plan['metrics']['revalidation']['outcome'],outcome)
                self.assertTrue(selection.provisioning_flags(plan['execute'],CONTRACT)['sql'])

    def test_runner_accepts_exact_prepared_plan_without_network(self):
        lane = 'database-service-regressions'
        units = CONTRACT['jobs'][lane]['steps']
        result = {'run': False, 'execute': [], 'reuse': {unit: {} for unit in units}}
        with tempfile.TemporaryDirectory() as directory, \
             patch.object(selection,'definition',return_value='trusted'), \
             patch.object(selection,'verify_plan',side_effect=lambda plan,*_:plan), \
             patch.object(selection,'api') as api:
            plan = selection.prepare_plan(result,lane,SHA,'fixture/repo',CONTRACT)
            self.assertEqual(plan['metrics']['revalidation']['outcome'],'verified')
            payload = json.dumps(plan).encode()
            digest = hashlib.sha256(payload).hexdigest()
            path = Path(directory)/'selection.json'
            path.write_bytes(payload)
            self.assertEqual(selection.read_verified_plan(path,digest,lane,SHA,CONTRACT),plan)
            with self.assertRaisesRegex(ValueError,'foreign unit selection'):
                selection.read_verified_plan(path,digest,lane,BASE,CONTRACT)
            path.write_bytes(payload+b'\n')
            with self.assertRaisesRegex(ValueError,'changed after provisioning'):
                selection.read_verified_plan(path,digest,lane,SHA,CONTRACT)
            api.assert_not_called()

    def test_timeout_kills_network_process_and_its_child(self):
        import time
        with tempfile.TemporaryDirectory() as directory:
            marker=Path(directory)/'escaped'
            child="import time,pathlib; time.sleep(.4); pathlib.Path("+repr(str(marker))+").touch()"
            parent="import subprocess,sys,time; subprocess.Popen([sys.executable,'-c',"+repr(child)+"]); time.sleep(10)"
            started=time.monotonic()
            with selection.lookup(seconds=.15):
                with self.assertRaises(selection.BudgetExpired):selection.command([sys.executable,'-c',parent])
            self.assertLess(time.monotonic()-started,1)
            time.sleep(.5)
            self.assertFalse(marker.exists())
        with patch.object(selection,'reusable',side_effect=selection.BudgetExpired()):
            result=selection.decide('server-policy','push','refs/heads/main',SHA,'fixture/repo',CONTRACT,CONTRACT)
            self.assertTrue(result['run']);self.assertIn('budget',result['reason'])

    def test_tree_cache_is_scoped_to_one_lookup(self):
        with patch.object(selection,'git',return_value=b'') as git:
            with selection.lookup():
                for unit in CONTRACT['jobs']['server-policy']['steps']:
                    selection.fingerprint(SHA,'server-policy',CONTRACT,unit)
            self.assertEqual(git.call_count,1)
            with selection.lookup():selection.fingerprint(SHA,'server-policy',CONTRACT)
            self.assertEqual(git.call_count,2)


if __name__ == '__main__':
    unittest.main()
