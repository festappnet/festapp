#!/usr/bin/env python3
"""Check the frozen seat-swap lifecycle and its effective SQL owners."""
from migration_forward_owners import migration_cli


if __name__ == '__main__':
    migration_cli('20261112190000_seat_swap_lifecycle.sql')
