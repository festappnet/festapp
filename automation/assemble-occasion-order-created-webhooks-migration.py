#!/usr/bin/env python3
from migration_forward_owners import migration_cli


if __name__ == '__main__':
    migration_cli('20261229090000_occasion_order_created_webhooks.sql')
