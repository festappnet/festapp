#!/usr/bin/env python3
"""Assemble/check the additive money-movement webhook forward."""
from migration_forward_owners import migration_cli
if __name__ == '__main__':
    migration_cli('20261201145000_payment_webhook_pairing_lookup.sql', '20261201150000_payment_received_webhook.sql')
