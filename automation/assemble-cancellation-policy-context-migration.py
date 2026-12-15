#!/usr/bin/env python3
"""Assemble/check the cancellation policy context forward."""
from migration_forward_owners import migration_cli

if __name__ == '__main__':
    migration_cli('20261215150000_cancellation_policy_context.sql')
