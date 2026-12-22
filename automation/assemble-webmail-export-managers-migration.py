#!/usr/bin/env python3
"""Assemble the forward migration for role-based mailbox export."""
from migration_forward_owners import migration_cli

if __name__ == '__main__':
    migration_cli('20261222144500_webmail_export_managers.sql')
