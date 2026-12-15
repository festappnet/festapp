#!/usr/bin/env python3
"""Assemble/check the cancellation existing-bookings forward."""
from migration_forward_owners import migration_cli

if __name__ == '__main__':
    migration_cli('20261215190000_cancellation_existing_bookings.sql')
