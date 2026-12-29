#!/usr/bin/env python3
"""Assemble the forward migration for mailbox export."""
from migration_forward_owners import migration_cli

if __name__ == '__main__':
    migration_cli('20261222130000_webmail_export.sql')
