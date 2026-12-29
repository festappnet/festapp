#!/usr/bin/env python3
from migration_forward_owners import migration_cli

if __name__ == '__main__':
    migration_cli('20261222151000_limit_claim_expiry_sweep.sql')
