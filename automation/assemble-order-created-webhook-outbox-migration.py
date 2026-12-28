#!/usr/bin/env python3
from migration_forward_owners import migration_cli


if __name__ == '__main__':
    migration_cli('20261228220000_order_created_webhook_outbox.sql')
