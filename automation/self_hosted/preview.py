#!/usr/bin/env python3
"""Start a disposable, loopback-only Festapp backend using Docker Compose."""

import argparse
import base64
import hashlib
import hmac
import fcntl
import json
import os
import re
from pathlib import Path
import secrets
import subprocess
import sys
import time
from urllib.error import HTTPError
from urllib.request import ProxyHandler, Request, build_opener
from uuid import NAMESPACE_URL, uuid5

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(ROOT / 'automation'))

# Reuse the canonical local provider snapshot and guarded baseline replay.
os.environ['FESTAPP_TEST_PG_MAJOR'] = '17'
os.environ['FESTAPP_TEST_DATA_PROFILE'] = 'reference'
from local_db.runtime import CONFIG, Runtime
from local_db.images import references, resolve
import snapshots

EMAIL = 'organizer@preview.invalid'
EVENT = 'park-concert'
FORM = 'park-concert-registration'
HTTP = build_opener(ProxyHandler({}))


class PreviewDatabase(Runtime):
    def __init__(self, state):
        super().__init__(project=state['project'], port=state['dbPort'],
                         postgres_password=state['dbPassword'])
        self.password = state['dbPassword']

    def url(self, user='postgres', database='postgres'):
        return f'postgresql://{user}:{self.password}@127.0.0.1:{self.port}/{database}?sslmode=disable'


def compose(state, *args, data=None):
    images = {
        'AUTH': 'supabase/gotrue:v2.197.0@sha256:1736a63078f5922b198c4cbe50f80ab9a2d3b54fe8b7b6cfb2e9dc5dbbc12c6b',
        'REST': 'postgrest/postgrest:v14.18@sha256:c7cd7e265a85b05248abf53f4473fcec7e327c282d0bd0cf60f1551996d09fcf',
        'GATEWAY': 'caddy:2.11.4@sha256:0c994536bddb66445885237f1a5dcc1916bccea922661c76b4e9fc24061f9b52',
        'DB': state['dbImage'],
    }
    files = ['-f', str(HERE / 'compose.yml')]
    if state.get('profile') == 'standalone':
        files += ['-f', str(HERE / 'compose.web.yml')]
    edge = {}
    if state.get('edgeImage'):
        files += ['-f', str(HERE / 'compose.edge.yml')]
        edge = {
            'PREVIEW_EDGE_IMAGE': state['edgeImage'],
            'PREVIEW_EDGE_ANON': create_token(state['jwtSecret'], 'anon'),
            'PREVIEW_EDGE_SERVICE_ROLE': create_token(state['jwtSecret'], 'service_role'),
        }
    env = {
        **os.environ,
        **edge,
        'PREVIEW_PUBLIC_DIR': state.get('publicDir', ''),
        'PREVIEW_WEB_IMAGE': state.get('webImage', ''),
        **{f'PREVIEW_{name}_IMAGE': image for name, image in images.items()},
        'PREVIEW_PROJECT': state['project'],
        'PREVIEW_SITE_URL': state['siteUrl'],
        'PREVIEW_HTTP_PORT': str(state['httpPort']),
        'PREVIEW_DB_PORT': str(state['dbPort']),
        'PREVIEW_DB_PASSWORD': state['dbPassword'],
        'PREVIEW_AUTH_DB_PASSWORD': state['authDbPassword'],
        'PREVIEW_REST_DB_PASSWORD': state['restDbPassword'],
        'PREVIEW_JWT_SECRET': state['jwtSecret'],
        'PREVIEW_DB_LIBRARIES': CONFIG['settings']['shared_preload_libraries'],
    }
    subprocess.run(
        ['docker', 'compose', '--env-file', '/dev/null', *files,
         '--project-name', state['project'], *args],
        cwd=HERE, env=env, input=data, check=True,
    )


def origin(state):
    return f"http://127.0.0.1:{state['httpPort']}"


def save(path, state):
    temporary = path.with_suffix('.tmp')
    temporary.unlink(missing_ok=True)
    with temporary.open('x') as out:
        json.dump(state, out, indent=2)
        out.write('\n')
    temporary.replace(path)


def wait_until(check, description):
    deadline = time.monotonic() + 90
    while time.monotonic() < deadline:
        try:
            if check():
                return
        except (OSError, subprocess.CalledProcessError, RuntimeError):
            pass
        time.sleep(1)
    raise RuntimeError(f'Timed out waiting for {description}')


def sql_text(value):
    return f"convert_from(decode('{value.encode().hex()}','hex'),'UTF8')"


def wait_for_postgres(db):
    def postgres_ready():
        # The provider's temporary init server accepts connections before PID 1
        # becomes the final server. Wait for the process that owns the volume.
        path = subprocess.check_output(
            ['docker', 'exec', db.container, 'cat', '/proc/1/cmdline'], stderr=subprocess.DEVNULL,
        ).split(b'\0')[0]
        return path.endswith(b'postgres') and db.sql('SELECT 1', database='template1', capture=True)

    wait_until(postgres_ready, 'PostgreSQL')


def install(state, password):
    db = PreviewDatabase(state)
    wait_for_postgres(db)
    db.sql('CREATE DATABASE festapp_network_sink TEMPLATE template0;', database='template1')
    db.sql('CREATE SCHEMA extensions; CREATE EXTENSION pg_net WITH SCHEMA extensions;',
           database='festapp_network_sink')
    standalone = state.get('profile') == 'standalone'
    db.replay(reference_tenants=not standalone)
    db.sql(file=ROOT / 'automation/local_db/align_owners.sql')
    db.validate_base()
    if standalone and db.sql('SELECT count(*) FROM public.organizations;', capture=True).strip() != b'0':
        raise RuntimeError('Unexpected organization rows after installing the clean baseline')
    email = sql_text(state['adminEmail'])
    organization = sql_text(state['organization'])
    password_sql = sql_text(password)
    sample_sql = f"""
      INSERT INTO public.occasions
        (organization, unit, title, link, start_time, end_time, is_hidden, is_open, is_promoted,
         is_order_synchronization_enabled, features)
      SELECT org_id, unit_id, 'Concert in the Park', '{EVENT}', now() + interval '7 days',
             now() + interval '7 days 2 hours', false, true, true, true,
             '[{{"code":"form","is_enabled":true}},{{"code":"ticket","is_enabled":true}}]'
      FROM preview_owner;
      INSERT INTO public.occasion_users
        ("user", occasion, is_editor, is_editor_view, is_editor_order, is_editor_order_view)
      SELECT owner.admin_uid, o.id, true, true, true, true
        FROM preview_owner owner JOIN public.occasions o ON o.unit = owner.unit_id
        WHERE o.link = '{EVENT}';
      INSERT INTO public.forms (occasion, link, title, header, is_open)
        SELECT id, '{FORM}', 'Concert Registration', '<h2>Concert Registration</h2>', true
        FROM public.occasions WHERE link = '{EVENT}';
      DO $$ BEGIN
        PERFORM public.reserve_public_link_internal('occasion', id, '{EVENT}', true)
          FROM public.occasions WHERE link = '{EVENT}';
        PERFORM public.reserve_public_link_internal('form', id, '{FORM}', true)
          FROM public.forms WHERE link = '{FORM}';
      END $$;
      INSERT INTO public.form_fields (form, type, title, is_required, is_hidden)
        SELECT id, 'email', 'Email address', true, false
        FROM public.forms WHERE link = '{FORM}';
      WITH product_type AS (
        INSERT INTO eshop.product_types (title, type, occasion)
          SELECT 'Admission', 'spot', id FROM public.occasions WHERE link = '{EVENT}'
          RETURNING id, occasion
      ), product AS (
        INSERT INTO eshop.products (title, product_type, occasion, price, currency_code, is_hidden)
          SELECT 'General Admission', id, occasion, 0, 'CZK', false FROM product_type
          RETURNING product_type
      )
      INSERT INTO public.form_fields (form, type, product_type, is_ticket_field, is_hidden)
        SELECT forms.id, 'product_type', product.product_type, true, false
        FROM public.forms CROSS JOIN product WHERE forms.link = '{FORM}';
    """ if state['demo'] else ''
    sql = f"""
      BEGIN;
      SET LOCAL request.jwt.claim.role = 'service_role';
      DO $$ BEGIN
        PERFORM public.seed_org_with_admin({email}, {password_sql});
      END $$;
      CREATE TEMP TABLE preview_owner AS
        SELECT o.id AS org_id, u.id AS unit_id, p.id AS admin_uid
        FROM public.user_info p
        JOIN public.organizations o ON o.id = p.organization
        JOIN public.units u ON u.organization = o.id
        WHERE p.email_readonly = {email};
      UPDATE public.organizations SET title = {organization},
        data = coalesce(data, '{{}}') || jsonb_build_object(
          'IS_REGISTRATION_ENABLED', 'false', 'DEFAULT_URL', {sql_text(state['siteUrl'])})
        WHERE id = (SELECT org_id FROM preview_owner);
      UPDATE public.units SET title = {organization}
        WHERE id = (SELECT unit_id FROM preview_owner);
      {sample_sql}
      ALTER ROLE supabase_auth_admin PASSWORD '{state['authDbPassword']}';
      ALTER ROLE authenticator PASSWORD '{state['restDbPassword']}';
      ALTER ROLE postgres PASSWORD '{state['dbPassword']}';
      SELECT row_to_json(preview_owner) FROM preview_owner;
      COMMIT;
    """
    try:
        state['identity'] = json.loads(db.sql(sql, capture=True))
    except RuntimeError as error:
        message = str(error)
        for secret in (password, password.encode().hex(), state['authDbPassword'],
                       state['restDbPassword'], state['dbPassword']):
            message = message.replace(secret, '[redacted]')
        raise RuntimeError(message) from None
    state['phase'] = 'installed'


def response_bytes(state, route, payload=None, token=None, *, timeout=5):
    headers = {'Content-Type': 'application/json'}
    if token:
        headers['Authorization'] = f'Bearer {token}'
    body = json.dumps(payload).encode() if payload is not None else None
    with HTTP.open(Request(origin(state) + route, data=body, headers=headers), timeout=timeout) as response:
        return response.read()


def request(state, route, payload=None, token=None):
    return json.loads(response_bytes(state, route, payload, token))


def create_token(secret, role):
    def b64(value):
        return base64.urlsafe_b64encode(value).rstrip(b'=')

    now = int(time.time())
    header = b64(b'{"alg":"HS256","typ":"JWT"}')
    payload = b64(json.dumps({'role': role, 'iat': now, 'exp': now + 86400 * 365}).encode())
    signing_input = header + b'.' + payload
    signature = hmac.new(secret.encode(), signing_input, hashlib.sha256).digest()
    return (signing_input + b'.' + b64(signature)).decode()


def write_web_config(state):
    directory = Path(state['publicDir'])
    directory.mkdir(mode=0o700, exist_ok=True)
    public = {
        'organization': state['identity']['org_id'],
        'anonKey': create_token(state['jwtSecret'], 'anon'),
        'organizerApp': state.get('organizerApp', False),
    }
    path = directory / 'instance.js'
    content = 'globalThis.__festappInstance = Object.freeze(' + json.dumps(public) + ');\n'
    temporary = path.with_suffix('.tmp')
    temporary.unlink(missing_ok=True)
    with temporary.open('x') as out:
        out.write(content)
    # The state directory provides privacy; only explicitly public data is mounted.
    temporary.chmod(0o644)
    temporary.replace(path)
    if state.get('edgeImage'):
        (directory / 'ticket-functions.caddy').write_text((HERE / 'ticket-functions.caddy').read_text())


def edge_ready(fetch):
    try:
        fetch('/functions/v1/download-ticket', {})
    except HTTPError as error:
        return error.code == 401 and error.headers.get('sb-error-code') == 'UNAUTHORIZED_NO_AUTH_HEADER'
    return False


def place_demo_order(state, form, token, fetch):
    admission = next(field['product_type_data']['products'][0]['id']
                     for field in form['data']['fields'] if field['type'] == 'product_type')
    command = uuid5(NAMESPACE_URL, state['identity']['admin_uid'] + '/demo-order')
    client = uuid5(NAMESPACE_URL, state['identity']['admin_uid'] + '/demo-client')
    reply = json.loads(fetch('/rest/v1/rpc/create_ticket_order_client_sync_v1', {
        'p_order': {
            'form': form['data']['key'], 'form_revision': form['data']['form_revision'],
            'email': 'guest@preview.invalid', 'lang': 'en',
            'ticket': [{'fields': [{'product_type': admission}]}],
        },
        'p_command_id': str(command), 'p_client_id': str(client),
    }))
    if reply.get('status') != 'applied':
        raise RuntimeError(f"Demo checkout returned {reply.get('code')}.")
    order_id = int(reply['data']['order']['id'])
    tickets = PreviewDatabase(state).sql(
        'SELECT DISTINCT t.id FROM eshop.tickets t JOIN eshop.order_product_ticket opt ON opt.ticket=t.id '
        f"""WHERE opt."order"={order_id} AND t.state='paid'""",
        capture=True,
    ).splitlines()
    if len(tickets) != 1:
        raise RuntimeError('Expected one issued admission on the free demo order.')
    if state.get('edgeImage'):
        result = json.loads(fetch('/functions/v1/download-ticket', {'ticketId': int(tickets[0])},
                                  token, timeout=70))
        if not base64.b64decode(result['file']).startswith(b'%PDF'):
            raise RuntimeError('Ticket document did not contain a PDF.')
        print('Organizer PDF download verified.')
    print('Free demo checkout and admission verified.')


def smoke(state, password=None, *, test_order=False, fetch=None, public_origin=None):
    if fetch is None:
        from functools import partial
        fetch = partial(response_bytes, state)
    public_origin = public_origin or origin(state)

    def api(route, payload=None, token=None):
        return json.loads(fetch(route, payload, token))

    identity = state['identity']
    org, unit = identity['org_id'], identity['unit_id']
    wait_until(lambda: api('/auth/v1/health'), 'Auth')
    catalog_route = '/rest/v1/rpc/get_available_occasions'
    catalog_args = {'p_organization_id': org, 'p_unit_id': unit}
    wait_until(lambda: api(catalog_route, catalog_args), 'public catalogue RPC')
    catalog = api(catalog_route, catalog_args)
    if catalog.get('organization') != org:
        raise RuntimeError('Public catalogue did not resolve to the installed organization')
    if state['demo']:
        events = [entry for entry in catalog['occasions'] if entry['link'] == EVENT]
        if len(events) != 1 or events[0]['title'] != 'Concert in the Park':
            raise RuntimeError('Expected exactly one public preview event')
        form = api('/rest/v1/rpc/get_form_by_link', {
            'input_data': {'form_link': FORM, 'client_capabilities': ['form_pages_v1']},
        })
        if form.get('code') != 200 or not any(
            field['title'] == 'Email address' for field in (form['data'].get('fields') or [])
        ):
            raise RuntimeError('Expected the public registration form and its email field')
    if state.get('profile') == 'standalone':
        for route, expected in (('/', b'/instance.js'), ('/instance.js', b'__festappInstance')):
            if expected not in fetch(route):
                raise RuntimeError(f'Unexpected Docker web response for {route}')
    if state.get('edgeImage'):
        wait_until(lambda: edge_ready(fetch), 'the ticket Functions authentication boundary')
    if test_order and (not state['demo'] or password is None):
        raise ValueError('Test checkout requires an explicit demo instance and its organizer password.')
    if password is None:
        print(f'{public_origin} - public site and backend verified')
        return
    email = f"{org}+{state['adminEmail']}"
    session = api('/auth/v1/token?grant_type=password', {
        'email': email, 'password': password,
    })
    if session['user']['id'] != identity['admin_uid'] or session['user']['email'] != email:
        raise RuntimeError('Auth returned an unexpected organizer')
    context_route = '/rest/v1/rpc/get_app_config_v219'
    context_args = {'data_in': {
        'organization': org, 'unit_id': unit, 'platform': {'platform': 'web'},
    }}
    context = api(context_route, context_args, session['access_token'])
    anonymous = api(context_route, context_args)
    if (context.get('code') != 200 or anonymous.get('code') != 200
            or not context.get('unit_dashboard') or anonymous.get('unit_dashboard')):
        raise RuntimeError('Unit dashboard access did not match the caller')
    print(f'{public_origin} - public catalogue, Auth and organizer access verified')
    if test_order:
        place_demo_order(state, form, session['access_token'], fetch)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('command', choices=('up', 'smoke', 'down', 'purge', 'backup', 'restore', 'upgrade'))
    parser.add_argument('--state-dir', type=Path, default=Path.home() / '.local/state/festapp/preview')
    parser.add_argument('--http-port', type=int)
    parser.add_argument('--db-port', type=int)
    parser.add_argument('--profile', choices=('preview', 'standalone'))
    parser.add_argument('--demo', action='store_true', help='Install synthetic event and form data')
    parser.add_argument('--organization')
    parser.add_argument('--admin-email')
    parser.add_argument('--admin-password-file', type=Path)
    parser.add_argument('--web-image', help='Use a prebuilt standalone web image')
    parser.add_argument('--organizer-app', action='store_true', help='The supplied image contains Flutter web')
    parser.add_argument('--edge-image', help='Optional image for PDF ticket and preview functions')
    parser.add_argument('--site-url', help='Public HTTPS site behind the operator’s reverse proxy')
    parser.add_argument('--archive', type=Path, help='Backup file encrypted with age')
    parser.add_argument('--age-recipient')
    parser.add_argument('--age-identity', type=Path)
    parser.add_argument('--test-order', action='store_true', help='Exercise checkout using only a demo instance')
    args = parser.parse_args()
    if args.test_order and args.command != 'smoke':
        parser.error('--test-order can only be used with smoke.')
    password = None
    if args.admin_password_file:
        if args.admin_password_file.stat().st_mode & 0o077:
            parser.error('The admin password file must be private (mode 0600).')
        password = args.admin_password_file.read_text().rstrip('\r\n')
        if not 14 <= len(password.encode()) <= 72:
            parser.error('The admin password must be 14 to 72 bytes.')
    new_settings = (args.profile, args.demo, args.organization, args.admin_email, args.web_image, args.site_url, args.organizer_app, args.edge_image)
    if args.command != 'up' and any(new_settings):
        parser.error('Instance settings apply only to the initial up.')
    ports = (args.http_port, args.db_port)
    if any(port is not None and not 1024 <= port <= 65535 for port in ports):
        parser.error('Ports must be between 1024 and 65535.')
    if args.command not in ('up', 'restore') and any(port is not None for port in ports):
        parser.error('Port options apply only to up and restore.')
    if args.command in ('backup', 'upgrade') and not (args.archive and args.age_recipient):
        parser.error('Backup and upgrade require --archive and --age-recipient.')
    if args.command == 'restore' and not (args.archive and args.age_identity and all(ports)):
        parser.error('Restore requires --archive, --age-identity and two ports for the new target.')
    if args.command in ('backup', 'restore', 'upgrade'):
        subprocess.run(['age', '--version'], check=True, stdout=subprocess.DEVNULL)

    os.umask(0o077)
    directory = args.state_dir.expanduser()
    if args.command in ('up', 'restore'):
        directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    if not directory.is_dir() or directory.stat().st_mode & 0o077:
        raise ValueError('Use a private state directory (mode 0700).')
    path = directory / 'instance.json'
    with (directory / 'instance.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        daemon = subprocess.check_output(['docker', 'info', '--format', '{{.ID}}'], text=True).strip()
        if args.command == 'restore':
            if path.exists() or args.http_port == args.db_port:
                raise ValueError('Restore needs an unused state directory and distinct ports.')
            state = snapshots.read_instance(args.archive, args.age_identity)
            if (state.get('profile') != 'standalone' or state.get('phase') != 'installed'
                    or state.get('dbImage') not in references(CONFIG['image'])):
                raise ValueError('Restore requires an installed standalone backup with the matching database image.')
            state.update(project='festapp-preview-' + secrets.token_hex(8), phase='restoring',
                         daemon=daemon, dbPort=args.db_port, httpPort=args.http_port,
                         publicDir=str(directory.resolve() / 'public'))
            save(path, state)
            compose(state, 'create', 'db')
            snapshots.restore(state, args.archive, args.age_identity)
            state['phase'] = 'installed'
            save(path, state)
            print('Backup restored into new volumes. Run up to start the restored instance.')
            return

        if path.exists():
            state = json.loads(path.read_text())
            if state['daemon'] != daemon:
                raise ValueError('This preview belongs to a different Docker daemon.')
            if any(new_settings):
                raise ValueError('Instance settings apply only to the initial up.')
        elif args.command != 'up':
            raise ValueError('No preview exists in that state directory.')
        else:
            http, db = args.http_port or 56480, args.db_port or 56482
            if http == db:
                raise ValueError('HTTP and database ports must differ.')
            standalone = args.profile == 'standalone'
            demo = not standalone or args.demo
            email = (args.admin_email or (EMAIL if demo else '')).strip().lower()
            organization = (args.organization or ('Park Concerts' if demo else '')).strip()
            if not organization or not re.fullmatch(r'[^@\s]+@[^@\s]+\.[^@\s]+', email):
                raise ValueError('Supply --organization and a valid --admin-email.')
            if not demo and password is None:
                raise ValueError('Supply a private --admin-password-file for the first organizer.')
            if args.organizer_app and not args.web_image:
                raise ValueError('Supply a web image built with the organizer app.')
            if not standalone and any((args.web_image, args.site_url, args.edge_image)):
                raise ValueError('Web image and site URL require the standalone profile.')
            if args.site_url and not re.fullmatch(r'https://[a-zA-Z0-9][a-zA-Z0-9.-]+', args.site_url):
                raise ValueError('Specify an HTTPS site URL with a hostname and no path or port.')
            manifest = json.loads((ROOT / CONFIG['providerManifest']).read_text())
            cli_version = subprocess.check_output(['supabase', '--version'], text=True).strip()
            if cli_version != manifest['supabaseCli']:
                raise ValueError(f"Install Supabase CLI {manifest['supabaseCli']}.")
            subprocess.run(['psql', '--version'], check=True, stdout=subprocess.DEVNULL)
            state = {
                'project': 'festapp-preview-' + secrets.token_hex(8),
                'phase': 'new',
                'profile': args.profile or 'preview',
                'demo': demo,
                'adminEmail': email,
                'organization': organization,
                'siteUrl': args.site_url or f'http://127.0.0.1:{http}',
                'providedImage': bool(args.web_image),
                'organizerApp': args.organizer_app,
                'edgeImage': args.edge_image,
                'webImage': args.web_image or 'festapp/standalone-web:local',
                'publicDir': str(directory.resolve() / 'public'),
                'demoPassword': secrets.token_hex(32) if demo and password is None else None,
                'daemon': daemon,
                'dbImage': resolve(CONFIG['image'])[0],
                'httpPort': http, 'dbPort': db,
                **{name: secrets.token_hex(32) for name in (
                    'dbPassword', 'authDbPassword', 'restDbPassword', 'jwtSecret',
                )},
            }
            save(path, state)

        password = password or state.get('demoPassword')
        if args.command in ('backup', 'upgrade'):
            if state['profile'] != 'standalone' or state['phase'] != 'installed':
                raise ValueError('Only installed standalone instances can be backed up.')
            if args.archive.exists():
                raise ValueError('Choose an unused path for the encrypted backup.')
            running = subprocess.check_output(
                ['docker', 'ps', '-q', '--filter', f"label=com.docker.compose.project={state['project']}"],
                text=True,
            ).strip()
            if running:
                raise ValueError('Stop the instance with down before taking a cold backup.')
            snapshots.backup(state, path, args.archive, args.age_recipient)
            print('Encrypted database and instance backup created.')
            if args.command == 'upgrade':
                if state['dbImage'] not in references(CONFIG['image']):
                    raise ValueError('Database image changes require a separate provider upgrade.')
                state['phase'] = 'upgrading'
                save(path, state)
                compose(state, 'up', '--detach', 'db')
                db = PreviewDatabase(state)
                wait_for_postgres(db)
                db.apply_forward_migrations()
                db.sql(file=ROOT / 'automation/local_db/align_owners.sql')
                db.validate_base()
                state['phase'] = 'installed'
                save(path, state)
                print('Forward migrations verified. Run up to restart the web and API.')
        elif args.command == 'purge':
            compose(state, 'down', '--volumes')
            path.unlink()
            if state.get('profile') == 'standalone':
                directory = Path(state['publicDir'])
                for filename in ('instance.js', 'ticket-functions.caddy'):
                    (directory / filename).unlink(missing_ok=True)
        elif args.command == 'down':
            compose(state, 'down')
        elif args.command == 'smoke':
            smoke(state, password, test_order=args.test_order)
        else:
            if args.http_port not in (None, state['httpPort']) or args.db_port not in (None, state['dbPort']):
                raise ValueError('Choose a new state directory to change ports.')
            if state['phase'] in ('installing', 'restoring', 'upgrading'):
                raise ValueError('An instance operation was interrupted. Restore to a new target or purge this disposable instance.')
            fresh = state['phase'] == 'new'
            if fresh:
                if password is None:
                    raise ValueError('Supply the original --admin-password-file to finish initial installation.')
                state['phase'] = 'installing'
                save(path, state)
                compose(state, 'run', '--rm', '--no-deps', '-T', '--entrypoint', 'sh', 'db', '-ec',
                        'umask 077; key=/etc/postgresql-custom/pgsodium_root.key; '
                        'cat > "$key"; chown postgres:postgres "$key"; chmod 0400 "$key"',
                        data=secrets.token_hex(32).encode())
            compose(state, 'up', '--detach', 'db')
            if fresh:
                install(state, password)
                save(path, state)
            if state.get('profile') == 'standalone':
                write_web_config(state)
                if not state['providedImage']:
                    compose(state, 'build', 'gateway')
            services = ['auth', 'rest', 'gateway']
            if state.get('edgeImage'):
                services.append('functions')
            compose(state, 'up', '--detach', *services)
            smoke(state, password)


if __name__ == '__main__':
    try:
        main()
    except subprocess.CalledProcessError:
        sys.exit('A runtime command failed. Check Compose output or the owned database upgrade.log.')
    except (ValueError, KeyError, RuntimeError, OSError) as exc:
        sys.exit(str(exc))
