#!/usr/bin/env python3
"""Build the forward buyer notice migration from canonical SQL."""
from migration_forward_owners import migration_cli

if __name__ == '__main__':
    migration_cli('20261202140000_buyer_email.sql')
