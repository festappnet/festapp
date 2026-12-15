#!/usr/bin/env python3
"""Assemble/check the cancellation rendered email preview forward."""
from migration_forward_owners import migration_cli

if __name__ == '__main__':
    migration_cli('20261215230000_cancellation_rendered_preview.sql')
