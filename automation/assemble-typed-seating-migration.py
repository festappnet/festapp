#!/usr/bin/env python3
"""Check the frozen typed seating migration and its effective SQL owners."""
import argparse
import hashlib
from pathlib import Path

from generate_canonical_source_contract import render as source_contract
from migration_inputs import read_bytes

ROOT = Path(__file__).resolve().parents[1]
TARGET = ROOT / 'supabase/migrations/20261124163000_typed_seating_labels.sql'
SOURCES = (
    'eshop/seating_labels.sql',
    'eshop/order_seating.sql',
    'eshop/get_tickets_with_details.sql',
    'eshop/get_ticket_details_for_generating.sql',
    'eshop_orders/get_order_change_summary_v1.sql',
    'eshop_waitlist/order_overview.sql',
    'scanning/projection.sql',
)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--check', action='store_true')
    if not parser.parse_args().check:
        raise SystemExit('Installed typed seating migration is immutable; author a new forward migration')
    if hashlib.sha256(read_bytes(TARGET)).hexdigest() != 'cd13184ee7b0dcb248bdb39deed59c696a032c52208a153bab72acb3393a65d7':
        raise SystemExit('Immutable typed seating migration changed')
    source_contract(ROOT, additional_sources=SOURCES)
    print('Immutable typed seating history and effective owners match')
