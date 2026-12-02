#!/usr/bin/env python3
"""Emit the catalog migration's read-only audit query for operator preflight."""
from pathlib import Path

from migration_forward_owners import historical_text

root = Path(__file__).resolve().parents[1]
sql = historical_text(root, '20261121101000_order_catalog_counts.sql')

start = ' -- BEGIN FORM CATALOG PREFLIGHT\n'
end = '\n -- END FORM CATALOG PREFLIGHT'
if sql.count(start) != 1 or sql.count(end) != 1:
    raise SystemExit('Missing or ambiguous form catalog preflight query')
query = sql.split(start, 1)[1].split(end, 1)[0].strip()
print(query + ';')
