#!/usr/bin/env python3
"""Add the exact newsletter and organizer SES configuration to canonical Functions."""
import argparse
import importlib.util
from pathlib import Path
import re

spec = importlib.util.spec_from_file_location('configure_functions', Path(__file__).with_name('configure-apple-wallet.py'))
runtime = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runtime)


def planned_files(env, overlay, credentials, *, tracking=None):
    required = {'accessKeyId', 'secretAccessKey'}
    runtime.guard.require(
        isinstance(credentials, dict) and required <= credentials.keys()
        and credentials.keys() <= required | {'sessionToken'}, 'Unexpected SES credential fields.')
    access_key = credentials['accessKeyId']
    secret_key = credentials['secretAccessKey']
    session_token = credentials.get('sessionToken', '')
    runtime.guard.require(
        isinstance(access_key, str) and re.fullmatch(r'(?:AKIA|ASIA)[A-Z0-9]{16}', access_key)
        and isinstance(secret_key, str) and re.fullmatch(r'[A-Za-z0-9/+=]{40}', secret_key)
        and isinstance(session_token, str) and re.fullmatch(r'[A-Za-z0-9/+=]{0,4096}', session_token)
        and (access_key.startswith('ASIA') == bool(session_token)), 'Invalid protected SES credential.')
    values = {
        'EMAIL_SES_PROVISIONER_ACCESS_KEY_ID': access_key,
        'EMAIL_SES_PROVISIONER_SECRET_ACCESS_KEY': secret_key,
        'EMAIL_SES_PROVISIONER_SESSION_TOKEN': session_token,
        'EMAIL_SES_ORGANIZER_ORDER_SET': 'festapp-organizer-transactional',
        'EMAIL_SES_NEWSLETTER_SET': 'festapp-marketing',
        'EMAIL_SES_NEWSLETTER_FROM': 'newsletter@news.vstupenky.online',
        'NEWSLETTER_UNSUBSCRIBE_URL': 'https://api.festapp.net/functions/v1/newsletter-unsubscribe',
    }
    if tracking:
        values['EMAIL_SES_NEWSLETTER_OPEN_SET'] = 'festapp-marketing-open'
        if tracking == 'engagement':
            values['EMAIL_SES_NEWSLETTER_ENGAGEMENT_SET'] = 'festapp-marketing-engagement'
    marker = '      EMAIL_PAYLOAD_KEY:'
    for key, value in values.items():
        pattern = re.compile(r'^' + key + r'=.*$', re.MULTILINE)
        matches = pattern.findall(env)
        record = f"{key}='{value}'"
        runtime.guard.require(not matches or matches == [record], 'Existing newsletter configuration requires review.')
        if not matches:
            env = env.rstrip('\n') + '\n' + record + '\n'
        declaration = f'      {key}: ${{{key}:-}}'
        occurrences = re.findall(r'^\s*' + key + r':.*$', overlay, re.MULTILINE)
        if not occurrences:
            runtime.guard.require(overlay.count(marker) == 1, 'Email overlay anchor drift.')
            overlay = overlay.replace(marker, declaration + '\n' + marker, 1)
        else:
            runtime.guard.require(occurrences == [declaration], 'Newsletter overlay contract drift.')
    return env, overlay, values


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--credentials', type=Path, required=True)
    parser.add_argument('--activity-tracking', choices=('open', 'engagement'))
    parser.add_argument('--apply', action='store_true')
    options = parser.parse_args()
    try:
        runtime.run(options.credentials, options.apply, planner=lambda env, overlay, credentials: planned_files(env, overlay, credentials, tracking=options.activity_tracking),
                    operation='newsletter-email', organization=8)
    except RuntimeError as error:
        raise SystemExit(str(error)) from None
    except Exception:
        raise SystemExit('Newsletter configuration refused; private inputs withheld.') from None
