#!/usr/bin/env python3
"""Assemble the forward for verified cancellation payment requests."""
from migration_forward_owners import migration_cli

if __name__ == '__main__':
    migration_cli('20261216113000_cancellation_fakturoid_collection.sql')
