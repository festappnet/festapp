#!/usr/bin/env python3
"""Stage and verify one newsletter-only SES identity, with public DNS evidence."""
import argparse
import json
import re
import shutil
import subprocess
import sys
import uuid

PLATFORM_DOMAIN = 'news.vstupenky.online'
WORKER_SET = 'festapp-marketing'
SUPPORTED_REGION = 'eu-central-1'
EXPECTED_ACCOUNT = '274371802740'
DOMAIN = re.compile(r'(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\Z')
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
    platform = args.domain == PLATFORM_DOMAIN and args.challenge is None
    if not DOMAIN.fullmatch(args.domain) or len(args.domain) > 253:
        raise SystemExit('Supply a lowercase DNS domain without a trailing dot.')
    expected_topic = f'arn:aws:sns:{SUPPORTED_REGION}:{EXPECTED_ACCOUNT}:'
    if args.feedback_topic and not re.fullmatch(re.escape(expected_topic) + r'[A-Za-z0-9_-]+', args.feedback_topic):
        raise SystemExit('Use the canonical feedback topic in the Festapp account and region.')
    if not platform:
        if not args.challenge or not re.fullmatch(r'[0-9a-f]{48}', args.challenge) or not args.sender_id:
            raise SystemExit('Supply the sender ID and TXT challenge from the Festapp sender request.')
        if ['"' + args.challenge + '"'] != [line for line in dns('TXT', '_festapp-newsletter.' + args.domain)
                                               if line == '"' + args.challenge + '"']:
            raise SystemExit('The exact sender ownership TXT is missing from public DNS.')
    call = lambda service, *params, **kwargs: aws(args.profile, service, *params, **kwargs)
    if call('sts', 'get-caller-identity')['Account'] != EXPECTED_ACCOUNT:
        raise SystemExit('AWS profile belongs to a different account.')
    identity = call('sesv2', 'get-email-identity', '--email-identity', args.domain, missing=True)
    if identity is None:
        if not args.apply:
            raise SystemExit('SES identity is absent. Use --apply to create exactly this identity.')
        identity = call('sesv2', 'create-email-identity', '--email-identity', args.domain)
    if identity.get('IdentityType') != 'DOMAIN':
        raise SystemExit('SES identity is a different type.')
    details = identity.get('DkimAttributes') or {}
    tokens = details.get('Tokens') or []
    hosted_zone = details.get('SigningHostedZone') or 'dkim.amazonses.com'
    if len(set(tokens)) != 3 or not all(re.fullmatch(r'[a-z0-9]{20,64}', item) for item in tokens):
        raise SystemExit('Easy DKIM did not return three tokens for the selected identity.')
    if not re.fullmatch(r'(?:[a-z0-9-]+\.)*dkim\.amazonses\.com', hosted_zone):
        raise SystemExit('Unrecognized SES DKIM hosted zone.')
    records = [{'name': f'{token}._domainkey.{args.domain}', 'value': f'{token}.{hosted_zone}'} for token in tokens]
    for record in records:
        print(f'CNAME {record["name"]} {record["value"]}')
    dkim_ready = all(record['value'] in dns('CNAME', record['name']) for record in records)
    if platform:
        mail_from = 'bounce.' + PLATFORM_DOMAIN
        mail_from_attrs = identity.get('MailFromAttributes') or {}
        current = mail_from_attrs.get('MailFromDomain')
        if current and (current != mail_from or mail_from_attrs.get('BehaviorOnMxFailure') != 'REJECT_MESSAGE'):
            raise SystemExit('The existing platform MAIL FROM differs. Review before changing it.')
        if not current and args.apply:
            call('sesv2', 'put-email-identity-mail-from-attributes', '--email-identity', args.domain,
                 '--mail-from-domain', mail_from, '--behavior-on-mx-failure', 'REJECT_MESSAGE')
        print(f'MX {mail_from} 10 feedback-smtp.{SUPPORTED_REGION}.amazonses.com')
        print(f'TXT {mail_from} "v=spf1 include:amazonses.com ~all"')
        print('MAIL FROM:', mail_from_attrs.get('MailFromDomainStatus', 'PENDING'))
    configuration_set = 'festapp-organizer-transactional' if args.organizer_orders else WORKER_SET
    if args.feedback_topic:
        config = call('sesv2', 'get-configuration-set', '--configuration-set-name', configuration_set, missing=True)
        if config is None and args.apply:
            call('sesv2', 'create-configuration-set', '--configuration-set-name', configuration_set)
            config = {'ConfigurationSetName': configuration_set}
        if config is not None:
            current_events = call('sesv2', 'get-configuration-set-event-destinations', '--configuration-set-name', configuration_set)
            actual = [d for d in current_events['EventDestinations'] if d.get('Enabled')]
            if not actual and args.apply:
                call('sesv2', 'create-configuration-set-event-destination',
                     '--configuration-set-name', configuration_set, '--event-destination-name', 'canonical-newsletter-feedback',
                     '--event-destination', json.dumps({'Enabled': True, 'MatchingEventTypes': EVENTS,
                                                         'SnsDestination': {'TopicArn': args.feedback_topic}}))
            elif actual and (len(actual) != 1 or actual[0].get('SnsDestination', {}).get('TopicArn') != args.feedback_topic
                             or set(actual[0].get('MatchingEventTypes', [])) != set(EVENTS)):
                raise SystemExit('Existing newsletter feedback configuration differs. Review before changing it.')
    ready = bool(identity.get('VerifiedForSendingStatus') and details.get('Status') == 'SUCCESS' and
                 details.get('SigningEnabled') and dkim_ready)
    if platform:
        ready = ready and mail_from_attrs.get('MailFromDomainStatus') == 'SUCCESS'
    print('Identity:', 'VERIFIED' if ready else 'PENDING')
    if not platform:
        # All interpolated values were parsed as UUID, hex or canonical DNS data.
        payload = json.dumps(records, separators=(',', ':'))
        print(f"SELECT public.stage_organizer_email_sender_dkim('{args.sender_id}','{args.challenge}','{payload}'::jsonb);")
        if ready:
            print(f"SELECT public.verify_organizer_email_sender('{args.sender_id}','{args.challenge}');")
    print(f'IAM SES identity ARN: arn:aws:ses:{SUPPORTED_REGION}:{EXPECTED_ACCOUNT}:identity/{args.domain}')
    if args.require_verified and not ready:
        raise SystemExit('SES or public DKIM validation is still pending.')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--domain', default=PLATFORM_DOMAIN)
    parser.add_argument('--sender-id', type=uuid.UUID)
    parser.add_argument('--challenge')
    parser.add_argument('--profile')
    parser.add_argument('--feedback-topic')
    parser.add_argument('--organizer-orders', action='store_true', help='Provision the separate order-email configuration set.')
    parser.add_argument('--apply', action='store_true', help='Create missing additive SES resources.')
    parser.add_argument('--require-verified', action='store_true')
    setup(parser.parse_args())
