#!/usr/bin/env python3
"""Assemble/check the cancellation payment message forward."""
from migration_forward_owners import migration_cli

if __name__ == '__main__':
    migration_cli('20261215210000_cancellation_payment_message.sql')
