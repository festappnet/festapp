#!/usr/bin/env python3
"""Render or verify the explicit forward for catalog configuration and purchased units."""
from migration_forward_owners import migration_cli

if __name__ == '__main__':
    migration_cli('20261204150000_product_buyer_fields.sql')
