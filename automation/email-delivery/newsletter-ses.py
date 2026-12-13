#!/usr/bin/env python3
"""Stage and verify one newsletter-only SES identity, with public DNS evidence."""
import argparse
import json
import re
import shutil
import subprocess
import sys

PLATFORM_DOMAIN = 'news.vstupenky.online'
WORKER_SET = 'festapp-marketing'
SUPPORTED_REGION = 'eu-central-1'
EXPECTED_ACCOUNT = '274371802740'
EVENTS = ['SEND', 'REJECT', 'BOUNCE', 'COMPLAINT', 'DELIVERY', 'DELIVERY_DELAY', 'RENDERING_FAILURE']


def aws(profile, service, *args, missing=False):
    cmd = ['aws', '--no-cli-pager', '--region', SUPPORTED_REGION, '--output', 'json']
    if profile:
        cmd += ['--profile', profile]
    response = subprocess.run([*cmd, service, *args], capture_output=True, text=True, timeout=30)
    if response.returncode:
        if missing and re.search(r'\bNotFound(Exception)?\b', response.stderr):
            return None
        operation = ' '.join((service, args[0]))
        raise SystemExit(f'AWS {operation} failed. Verify the AWS profile, session and permissions.')
    return json.loads(response.stdout) if response.stdout.strip() else {}


def dns(record_type, name):
    result = subprocess.run(['dig', '+short', '+time=3', '+tries=1', record_type, name],
                            capture_output=True, text=True, check=True, timeout=12)
    return [line.rstrip('.') for line in result.stdout.splitlines() if line]


def setup(args):
    if not shutil.which('aws') or not shutil.which('dig'):
        raise SystemExit('Install AWS CLI v2 and dig on the authorized provisioning workstation.')
    expected_topic = f'arn:aws:sns:{SUPPORTED_REGION}:{EXPECTED_ACCOUNT}:'
    if args.activity_tracking and not args.feedback_topic:
        raise SystemExit('Activity tracking requires the canonical SNS feedback topic.')
    if args.feedback_topic and not re.fullmatch(re.escape(expected_topic) + r'[A-Za-z0-9_-]+', args.feedback_topic):
        raise SystemExit('Use the canonical feedback topic in the Festapp account and region.')
    call = lambda service, *params, **kwargs: aws(args.profile, service, *params, **kwargs)
    if call('sts', 'get-caller-identity')['Account'] != EXPECTED_ACCOUNT:
        raise SystemExit('AWS profile belongs to a different account.')
    identity = call('sesv2', 'get-email-identity', '--email-identity', PLATFORM_DOMAIN, missing=True)
    if identity is None:
        if not args.apply:
            raise SystemExit('SES identity is absent. Use --apply to create exactly this identity.')
        identity = call('sesv2', 'create-email-identity', '--email-identity', PLATFORM_DOMAIN)
    if identity.get('IdentityType') != 'DOMAIN':
        raise SystemExit('SES identity is a different type.')
    details = identity.get('DkimAttributes') or {}
    tokens = details.get('Tokens') or []
    hosted_zone = details.get('SigningHostedZone') or 'dkim.amazonses.com'
    if len(set(tokens)) != 3 or not all(re.fullmatch(r'[a-z0-9]{20,64}', item) for item in tokens):
        raise SystemExit('Easy DKIM did not return three tokens for the selected identity.')
    if not re.fullmatch(r'(?:[a-z0-9-]+\.)*dkim\.amazonses\.com', hosted_zone):
        raise SystemExit('Unrecognized SES DKIM hosted zone.')
    records = [{'name': f'{token}._domainkey.{PLATFORM_DOMAIN}', 'value': f'{token}.{hosted_zone}'} for token in tokens]
    for record in records:
        print(f'CNAME {record["name"]} {record["value"]}')
    dkim_ready = all(record['value'] in dns('CNAME', record['name']) for record in records)
    mail_from = 'bounce.' + PLATFORM_DOMAIN
    mail_from_attrs = identity.get('MailFromAttributes') or {}
    current = mail_from_attrs.get('MailFromDomain')
    if current and (current != mail_from or mail_from_attrs.get('BehaviorOnMxFailure') != 'REJECT_MESSAGE'):
        raise SystemExit('The existing platform MAIL FROM differs. Review before changing it.')
    if not current and args.apply:
        call('sesv2', 'put-email-identity-mail-from-attributes', '--email-identity', PLATFORM_DOMAIN,
             '--mail-from-domain', mail_from, '--behavior-on-mx-failure', 'REJECT_MESSAGE')
    print(f'MX {mail_from} 10 feedback-smtp.{SUPPORTED_REGION}.amazonses.com')
    print(f'TXT {mail_from} "v=spf1 include:amazonses.com ~all"')
    print('MAIL FROM:', mail_from_attrs.get('MailFromDomainStatus', 'PENDING'))
    configuration_set = 'festapp-organizer-transactional' if args.organizer_orders else WORKER_SET
    event_types = list(EVENTS)
    if args.activity_tracking:
        configuration_set = f'festapp-marketing-{args.activity_tracking}'
        event_types.append('OPEN')
        if args.activity_tracking == 'engagement':
            event_types.append('CLICK')
    if args.feedback_topic:
        config = call('sesv2', 'get-configuration-set', '--configuration-set-name', configuration_set, missing=True)
        if config is None and args.apply:
            call('sesv2', 'create-configuration-set', '--configuration-set-name', configuration_set)
            config = {'ConfigurationSetName': configuration_set}
        if config is None and args.require_verified:
            raise SystemExit('SES configuration set is absent.')
        if config is not None:
            def active_destinations():
                response = call('sesv2', 'get-configuration-set-event-destinations',
                                '--configuration-set-name', configuration_set)
                return [d for d in response['EventDestinations'] if d.get('Enabled')]
            actual = active_destinations()
            if not actual and args.apply:
                call('sesv2', 'create-configuration-set-event-destination',
                     '--configuration-set-name', configuration_set, '--event-destination-name', 'canonical-newsletter-feedback',
                     '--event-destination', json.dumps({'Enabled': True, 'MatchingEventTypes': event_types,
                                                         'SnsDestination': {'TopicArn': args.feedback_topic}}))
                actual = active_destinations()
            if (actual or args.require_verified or args.apply) and (
                len(actual) != 1 or actual[0].get('SnsDestination', {}).get('TopicArn') != args.feedback_topic
                or set(actual[0].get('MatchingEventTypes', [])) != set(event_types)
            ):
                raise SystemExit('Newsletter feedback destination is missing or differs from the requested policy.')
    ready = bool(identity.get('VerifiedForSendingStatus') and details.get('Status') == 'SUCCESS' and
                 details.get('SigningEnabled') and dkim_ready)
    ready = ready and mail_from_attrs.get('MailFromDomainStatus') == 'SUCCESS'
    print('Identity:', 'VERIFIED' if ready else 'PENDING')
    print(f'IAM SES identity ARN: arn:aws:ses:{SUPPORTED_REGION}:{EXPECTED_ACCOUNT}:identity/{PLATFORM_DOMAIN}')
    if args.require_verified and not ready:
        raise SystemExit('SES or public DKIM validation is still pending.')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--profile')
    parser.add_argument('--feedback-topic')
    selector = parser.add_mutually_exclusive_group()
    selector.add_argument('--activity-tracking', choices=('open', 'engagement'), help='Provision the separate newsletter tracking configuration set.')
    selector.add_argument('--organizer-orders', action='store_true', help='Provision the separate order-email configuration set.')
    parser.add_argument('--apply', action='store_true', help='Create missing additive SES resources.')
    parser.add_argument('--require-verified', action='store_true')
    setup(parser.parse_args())
