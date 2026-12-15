#!/usr/bin/env python3
"""Assemble/check the cancellation manual exchange rate forward."""
from migration_forward_owners import migration_cli

if __name__ == '__main__':
    migration_cli('20261215220000_cancellation_manual_fx.sql')
