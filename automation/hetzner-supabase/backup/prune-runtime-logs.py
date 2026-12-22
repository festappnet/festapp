#!/usr/bin/env python3
"""Limit rclone's modification-time checks to potentially expired log runs."""
import argparse
import datetime as dt
import json
import os
import re
import socket
import subprocess

HOST = 'festapp-supabase-rehearsal-01'
REMOTE = f'r2:festapp-supabase-backups/logs/{HOST}'
ARCHIVES = ('runtime-logs.txt.age', 'runtime-logs.txt.gz.age')


def candidate_runs(objects, cutoff):
    runs = set()
    for obj in objects:
        parts = obj['Path'].split('/')
        if len(parts) != 3 or parts[2] not in ARCHIVES:
            continue
        day, stamp, _ = parts
        if day != stamp[:8] or not re.fullmatch(r'[0-9]{8}T[0-9]{6}Z', stamp):
            continue
        try:
            started = dt.datetime.strptime(stamp, '%Y%m%dT%H%M%SZ').replace(tzinfo=dt.timezone.utc)
        except ValueError:
            continue
        # The uploader creates the archive after assigning its UTC run ID.
        if started <= cutoff:
            runs.add(f'{day}/{stamp}')
    return sorted(runs)


def prune(config, days, *, apply=False):
    if days < 30:
        raise ValueError('Runtime log retention must be at least 30 days')
    rclone = ['rclone', '--config', config]
    listing = subprocess.check_output([
        *rclone, 'lsjson', REMOTE, '--files-only', '--recursive', '--fast-list',
        '--no-modtime', '--no-mimetype',
    ])
    cutoff = dt.datetime.now(dt.timezone.utc) - dt.timedelta(days=days)
    for run in candidate_runs(json.loads(listing), cutoff):
        # Keep the original mtime check, including for delayed or retried uploads.
        cmd = [*rclone, 'delete', f'{REMOTE}/{run}', '--min-age', f'{days}d', '--max-depth', '1']
        for name in ARCHIVES:
            cmd.extend(['--include', '/' + name])
        if not apply:
            cmd.append('--dry-run')
        subprocess.run(cmd, check=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--config', required=True)
    parser.add_argument('--days', type=int, default=30)
    parser.add_argument('--apply', action='store_true')
    args = parser.parse_args()
    if args.apply and (os.geteuid() != 0 or socket.gethostname().split('.')[0] != HOST):
        parser.error('apply requires root on the approved Festapp host')
    prune(args.config, args.days, apply=args.apply)
