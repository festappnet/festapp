#!/usr/bin/env python3
"""Assemble/check event-owned webhook storage and routing forwards."""
from migration_forward_owners import migration_cli
if __name__ == '__main__':
    migration_cli('20261228090000_event_webhook_storage.sql', '20261228090100_event_webhooks.sql')
