"""Assemble the forward-only email maintenance migration from canonical SQL."""
import argparse
import subprocess
from pathlib import Path

root = Path(__file__).resolve().parents[2]
sources = root / 'database/functions'
base = '8e8dc54187d9be8097a8b0bc59adb9e80f6751aa'
target = root / 'supabase/migrations/20261228223000_email_queue_maintenance.sql'


def section(file, start=None, end=None, revision=None):
    if revision:
        text = subprocess.check_output(
            ['git', 'show', f'{revision}:database/functions/{file}'], cwd=root, text=True)
    else:
        text = (sources / file).read_text()
    if start:
        text = text[text.index(start):]
    if end:
        text = text[:text.index(end)]
    return f'\n-- Source: database/functions/{file}\n{text.rstrip()}\n'


parser = argparse.ArgumentParser(description=__doc__)
mode = parser.add_mutually_exclusive_group()
mode.add_argument('--check', action='store_true')
mode.add_argument('--rollback', action='store_true', help='Print the reviewed baseline orchestration SQL')
args = parser.parse_args()
sql = (
    '-- Forward-only email queue maintenance. Register jobs in the cron control database separately.\n'
    'BEGIN;\nSET LOCAL lock_timeout = \'2s\';\n'
    + section('emails/email_queue.sql', 'CREATE OR REPLACE FUNCTION public.recover_email_delivery()',
              'CREATE OR REPLACE FUNCTION public.reconcile_unknown_email')
    + section('webmail/unread_digest.sql', 'CREATE OR REPLACE FUNCTION public.enqueue_webmail_digests_internal(')
    + section('buyer_email/maintenance.sql', end='CREATE OR REPLACE FUNCTION public.delete_buyer_email_occasion_internal')
    + section('emails/maintenance.sql')
    + section('seed/crons.sql')
    + "\nNOTIFY pgrst,'reload schema';\nCOMMIT;\n"
)
if args.rollback:
    print(
        "-- Restore baseline email functions after both cron jobs drain.\nBEGIN;\nSET LOCAL lock_timeout = '2s';\n"
        + section('emails/email_queue.sql', 'CREATE OR REPLACE FUNCTION public.recover_email_delivery()',
                  'CREATE OR REPLACE FUNCTION public.reconcile_unknown_email', revision=base)
        + section('webmail/unread_digest.sql', 'CREATE OR REPLACE FUNCTION public.enqueue_webmail_digests_internal(',
                  revision=base)
        + section('buyer_email/maintenance.sql', end='CREATE OR REPLACE FUNCTION public.delete_buyer_email_occasion_internal',
                  revision=base)
        + section('seed/crons.sql', revision=base)
        + "\nNOTIFY pgrst,'reload schema';\nCOMMIT;"
    )
elif args.check:
    if target.read_text() != sql:
        parser.exit(1, 'Email queue maintenance migration differs from canonical SQL.\n')
else:
    target.write_text(sql)
