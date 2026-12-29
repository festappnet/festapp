#!/usr/bin/env python3
from migration_forward_owners import migration_cli


if __name__ == '__main__':
    migration_cli('20261229120000_event_webhook_catalog.sql')
