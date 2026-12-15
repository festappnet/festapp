#!/usr/bin/env python3
"""Assemble/check the cancellation policy editor forward."""
from migration_forward_owners import migration_cli

if __name__ == '__main__':
    migration_cli('20261215130000_cancellation_policy_editor.sql')
