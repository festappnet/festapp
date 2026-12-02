#!/usr/bin/env python3
"""Check the frozen group-default removal and its effective SQL owners."""
from migration_forward_owners import migration_cli


if __name__ == '__main__':
    migration_cli('20261112200000_blueprint_group_default_removal.sql')
