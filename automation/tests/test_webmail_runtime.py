import copy
import importlib.util
import json
import subprocess
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
RUNTIME = ROOT / 'automation/hetzner-supabase/runtime'
spec = importlib.util.spec_from_file_location('webmail', RUNTIME / 'configure-webmail.py')
webmail = importlib.util.module_from_spec(spec)
spec.loader.exec_module(webmail)
VALUES = dict(zip(webmail.KEYS, ('ab' * 32, '8', 'https://mail.festapp.net', 'cd' * 32)))
OVERLAY = (RUNTIME / 'docker-compose.email.yml').read_text()
BASE = ''.join(line for line in OVERLAY.splitlines(True) if 'WEBMAIL_' not in line)


@patch.dict('os.environ', {}, clear=True)
class WebmailRuntimeTest(unittest.TestCase):
    def test_exact_overlay_and_bounded_model(self):
        env, overlay, values = webmail.planned_files('KEEP=value', BASE, VALUES)
        self.assertEqual(overlay, OVERLAY)
        self.assertEqual(env.splitlines(), ['KEEP=value'] + [f"{k}='{v}'" for k, v in VALUES.items()])
        before = {'services': {'functions': {'environment': {'KEEP': 'value'}}, 'auth': {'image': 'pinned'}}}
        after = copy.deepcopy(before)
        after['services']['functions']['environment'].update(VALUES)
        webmail.migration.assert_bounded_model(before, after, values)
        after['services']['auth']['image'] = 'other'
        with self.assertRaises(RuntimeError):
            webmail.migration.assert_bounded_model(before, after, values)

    def test_refuses_scope_changes_unsafe_tokens_and_existing_inputs(self):
        for key, value in [('WEBMAIL_WORKSPACE_ORGANIZATION', '3'), ('WEBMAIL_STORAGE_URL', 'https://mail.festapp.net.evil'),
                           ('WEBMAIL_STORAGE_TOKEN', 'ab' * 32), ('WEBMAIL_TRANSPORT_TOKEN', 'a' * 63 + '\n'),
                           ('WEBMAIL_TRANSPORT_TOKEN', 'ab' * 31), ('EXTRA', 'key')]:
            with self.assertRaises(RuntimeError):
                webmail.planned_files('', BASE, {**VALUES, key: value})
        for env, overlay in [('', OVERLAY), ('export WEBMAIL_STORAGE_TOKEN=present', BASE), ('', '')]:
            with self.assertRaises(RuntimeError):
                webmail.planned_files(env, overlay, VALUES)
        with patch.dict('os.environ', {'WEBMAIL_STORAGE_TOKEN': 'override'}), self.assertRaises(RuntimeError):
            webmail.planned_files('', BASE, VALUES)

    def test_archive_scope_changes_only_the_canonical_scope_and_can_be_reversed(self):
        baseline = "\n".join(f"{key}='{value}'" for key, value in VALUES.items()) + "\n"
        request = {'from': 8, 'to': 1}
        env, overlay, values = webmail.planned_archive_scope(baseline, OVERLAY, request, 1)
        self.assertEqual(env, baseline.replace("WEBMAIL_WORKSPACE_ORGANIZATION='8'", "WEBMAIL_WORKSPACE_ORGANIZATION='1'"))
        self.assertEqual(overlay, OVERLAY)
        self.assertEqual(values, {'WEBMAIL_WORKSPACE_ORGANIZATION': '1'})
        self.assertEqual(webmail.planned_archive_scope(env, OVERLAY, {'from': 1, 'to': 8}, 8)[0], baseline)
        for invalid_env in (env, baseline + 'WEBMAIL_WORKSPACE_ORGANIZATION=8\n', ''):
            with self.assertRaises(RuntimeError):
                webmail.planned_archive_scope(invalid_env, OVERLAY, request, 1)
        for invalid_request in ({'from': 3, 'to': 1}, {**request, 'token': 'unexpected'}):
            with self.assertRaises(RuntimeError):
                webmail.planned_archive_scope(baseline, OVERLAY, invalid_request, 1)
        with patch.dict('os.environ', {'WEBMAIL_WORKSPACE_ORGANIZATION': '8'}), self.assertRaises(RuntimeError):
            webmail.planned_archive_scope(baseline, OVERLAY, request, 1)

    def test_requires_proof_route_and_reviewed_filter(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / 'main').mkdir()
            (root / 'webmail-transport').mkdir()
            (root / 'webmail-transport/index.ts').touch()
            (root / '_shared').mkdir()
            worker_filter = root / '_shared/emailWorkerEnvironment.ts'
            worker_filter.write_bytes((ROOT / 'supabase/functions/_shared/emailWorkerEnvironment.ts').read_bytes())
            router = (RUNTIME / 'functions-main/index.ts').read_text()
            (root / 'main/index.ts').write_text(router)
            webmail.verify_bundle(root)
            (root / 'main/index.ts').write_text(router.replace('"webmail-transport"', '"other"'))
            with self.assertRaises(RuntimeError):
                webmail.verify_bundle(root)
            (root / 'main/index.ts').write_text(router)
            worker_filter.write_text('old filter')
            with self.assertRaises(RuntimeError):
                webmail.verify_bundle(root)

    def test_failed_worker_probe_restores_env_and_overlay_with_email_paused(self):
        guard = webmail.guard
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            env = root / '.env'
            overlay = root / 'docker-compose.email.yml'
            env.write_text('KEEP=value')
            overlay.write_text(BASE)
            private = SimpleNamespace(st_mode=0o100600, st_uid=0, st_gid=0)
            credentials = SimpleNamespace(is_absolute=lambda: True, lstat=lambda: private,
                                          read_text=lambda: json.dumps(VALUES))
            before = {'services': {'functions': {'environment': {'KEEP': 'value'}}}}
            desired = copy.deepcopy(before)
            desired['services']['functions']['environment'].update(VALUES)
            container = {'Id': 'original', 'Config': {'Labels': {'com.docker.compose.config-hash': 'baseline'}}}
            commands = []

            def command(args, environment=None):
                commands.append(args)
                if '--hash' in args:
                    return 'functions baseline'
                if 'config' in args:
                    return json.dumps(desired if overlay.read_text() == OVERLAY else before)
                if 'inspect' in args:
                    return json.dumps([dict(container, Id='changed') if overlay.read_text() == OVERLAY else container])

            with (patch.object(guard, 'ROOT', root), patch.object(guard, 'command', command),
                  patch.object(guard, 'sql', side_effect=['t', 't']) as sql,
                  patch.object(guard, 'validate_configuration'), patch.object(webmail, 'verify_bundle'),
                  patch.object(guard, 'compose_inputs', return_value=(['docker-compose.email.yml'], {})),
                  patch.object(guard, 'probe', side_effect=[RuntimeError('probe'), None]) as probe,
                  patch('os.geteuid', return_value=0), patch('os.chown'),
                  patch('os.uname', return_value=SimpleNamespace(nodename=guard.HOST)),
                  patch.object(Path, 'stat', return_value=private)):
                with self.assertRaisesRegex(RuntimeError, 'previous runtime was restored'):
                    webmail.run(credentials, True)
            self.assertEqual(env.read_text(), 'KEEP=value')
            self.assertEqual(overlay.read_text(), BASE)
            self.assertEqual(probe.call_count, 2)
            self.assertEqual(sql.call_count, 2)
            self.assertIn('paused AND NOT EXISTS', sql.call_args.args[0])
            self.assertEqual([args[-3:] for args in commands if 'up' in args], [['--pull', 'never', 'functions']] * 2)

    def test_credential_mode_and_organization(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(webmail.migration, 'run') as migrate:
            path = Path(tmp) / 'credentials'
            path.write_text(json.dumps(VALUES))
            path.chmod(0o400)
            with self.assertRaises(RuntimeError):
                webmail.run(path)
            migrate.assert_not_called()
            path.chmod(0o600)
            webmail.run(path)
            self.assertEqual(migrate.call_args.kwargs['organization'], 8)
            webmail.run(path, archive_scope=1)
            self.assertEqual(migrate.call_args.kwargs['organization'], 1)


class WebmailPlatformTest(unittest.TestCase):
    def test_shared_mail_host_uses_exact_tenant_and_keeps_other_platforms(self):
        subprocess.run(["node", "--input-type=module", "-e", """
            import assert from 'node:assert/strict';
            import { resolveWebmailPlatform } from './automation/email-delivery/webmail-platform.mjs';
            const shared = 'https://mail.festapp.net';
            const festapp = { id: 1, appOrigin: 'https://live.festapp.net' };
            const tickets = { id: 3, appOrigin: 'https://vstupenky.online', mailOrigin: shared, newsletterOnly: true };
            const festival = { id: 8, appOrigin: 'https://example.org', mailOrigin: 'https://mail.example.org' };
            const platforms = [tickets, festival, festapp];
            const request = { ...festapp, mailOrigin: shared };
            assert.equal(resolveWebmailPlatform(platforms, request), festapp);
            assert.equal(resolveWebmailPlatform(platforms, tickets), tickets);
            assert.equal(resolveWebmailPlatform(platforms, festival), festival);
            assert.equal(resolveWebmailPlatform(platforms, { ...request, appOrigin: tickets.appOrigin }), undefined);
            assert.equal(resolveWebmailPlatform(platforms, { ...request, mailOrigin: festival.mailOrigin }), undefined);
            assert.equal(resolveWebmailPlatform(platforms, { ...festival, mailOrigin: shared }), undefined);
            assert.equal(resolveWebmailPlatform([...platforms, { ...festival, id: 2 }], festival), undefined);
            assert.equal(resolveWebmailPlatform([...platforms, { ...festapp }], request), undefined);
        """], cwd=ROOT, check=True)


class WebmailDomainTest(unittest.TestCase):
    def test_literal_cloudflare_routing_contract(self):
        subprocess.run(["node", "--input-type=module", "-e", '''
            import assert from 'node:assert/strict';
            import { checkAddressRoute } from './automation/email-delivery/webmail-domain.mjs';
            const ruleId = 'a'.repeat(32);
            const args = { domain: 'example.org', address: 'test@pilot.example.org', ruleId };
            const path = '/email/routing/rules/' + ruleId;
            const literal = [{ type: 'literal', field: 'to', value: args.address }];
            const stored = { id: ruleId, enabled: false, name: 'pilot', priority: 2, source: 'api',
              matchers: literal, actions: [{ type: 'worker', value: ['festapp-webmail'] }] };
            let settings = { enabled: false, status: 'unconfigured' };
            let rule = structuredClone(stored);
            const writes = [];
            async function api(endpoint, body) {
              if (endpoint === '/email/routing') return settings;
              assert.equal(endpoint, path);
              if (body) { writes.push(body); rule = { ...rule, ...body }; }
              return rule;
            }
            const cloudflareMx = { exchange: 'route1.mx.cloudflare.net.' };
            const googleMx = { exchange: 'smtp.google.com.' };
            async function mx(domain) {
              assert.equal(domain, 'pilot.example.org');
              return [cloudflareMx];
            }
            const readOnly = await checkAddressRoute(args, api, mx);
            assert.equal(readOnly.ruleEnabled, false);
            assert.equal(readOnly.routingVerified, false);
            const enable = { ...args, enable: true };
            await assert.rejects(checkAddressRoute(enable, api, mx), /ready Cloudflare/);
            settings = { enabled: true, status: 'ready', subdomains: [
              { name: 'other.example.org', enabled: true, status: 'ready' },
              { name: 'pilot.example.org', enabled: false, status: 'ready' },
            ] };
            await assert.rejects(checkAddressRoute(enable, api, mx), /ready Cloudflare/);
            settings.status = 'unconfigured';
            settings.subdomains[1].enabled = true;
            await assert.rejects(checkAddressRoute(enable, api, async () => [cloudflareMx, googleMx]), /Cloudflare-only MX/);
            await assert.rejects(checkAddressRoute({ ...enable, address: 'test@example.org.invalid' }, api, mx), /selected zone/);
            rule.matchers = [{ type: 'all' }];
            await assert.rejects(checkAddressRoute(enable, api, mx), /does not match/);
            rule = { ...stored, source: 'wrangler' };
            await assert.rejects(checkAddressRoute(enable, api, mx), /Wrangler-managed/);
            assert.equal(writes.length, 0);
            rule = structuredClone(stored);
            assert.equal((await checkAddressRoute(enable, api, mx)).routingVerified, true);
            assert.deepEqual(writes, [{ name: 'pilot', enabled: true, priority: 2,
              matchers: literal, actions: stored.actions }]);
            await checkAddressRoute(enable, api, mx);
            assert.equal(writes.length, 1);
        '''], cwd=ROOT, check=True)


if __name__ == '__main__':
    unittest.main()
