#!/usr/bin/env python3
"""Assemble/check the cancellation settlement forward."""
from migration_forward_owners import migration_cli

if __name__ == '__main__':
    migration_cli('20261215120000_cancellation_settlement.sql')
