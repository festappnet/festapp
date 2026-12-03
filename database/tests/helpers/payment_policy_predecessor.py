"""Reconstruct the exact pre-policy function owners inside an isolated upgrade clone."""
import json
import re
import sys
from pathlib import Path
ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / 'automation'))
from generate_canonical_source_contract import definitions, statements
from historical_inputs import read_source
from migration_inputs import migration_paths, read_text
manifest = json.loads((ROOT / 'automation/payment-method-policy-migration.json').read_text())
baseline = read_source(
    'fa2a59354906cde2262b3a77cdeb8a91c00e5c63',
    'supabase/baseline/20261107170000_schema.sql',
).decode()
prior = {}
for sql in (baseline, *(read_text(path) for path in migration_paths()
                        if '20261107170000' < path.name[:14] < '20261112160000')):
    for statement in statements(sql):
        for signature, body in definitions(statement):
            if body is None:
                prior.pop(signature, None)
            elif not isinstance(body, tuple):
                prior[signature] = statement
changed = set()
policy_sources=set(manifest['sources'])
# The current form-page checkout and waitlist entrypoints take the policy fence
# before locking form rows. Restore their exact predecessors with the policy.
policy_sources.update({
    'eshop_orders/create_ticket_order_client_sync_v1.sql',
    'eshop_waitlist/commands.sql',
})
for extra in ['payment-policy-refinement-migration.json','payment-policy-release-integration-migration.json']:
    extra_path=ROOT/'automation'/extra
    if extra_path.exists(): policy_sources.update(json.loads(extra_path.read_text())['sources'])
for source in sorted(policy_sources):
    changed.update(sig for sig, body in definitions((ROOT / 'database/functions' / source).read_text()))
print('''CREATE TABLE eshop.stripe_unit_features (
 unit_id bigint PRIMARY KEY REFERENCES public.units(id) ON DELETE CASCADE,
 enabled boolean NOT NULL DEFAULT false,updated_at timestamptz NOT NULL DEFAULT now(),updated_by uuid);
ALTER TABLE eshop.stripe_unit_features ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON eshop.stripe_unit_features FROM PUBLIC,anon,authenticated,service_role;
''')
print('DROP TRIGGER IF EXISTS payment_template_policy_fence ON public.email_templates; DROP TRIGGER IF EXISTS payment_template_policy_fence ON public.email_wrappers;')
for signature in sorted(changed - prior.keys()):
    print('DROP FUNCTION IF EXISTS ' + signature + ' RESTRICT;')
for signature in sorted(changed & prior.keys()):
    # The current management RPC adds an OUT column. Recreate the old
    # descriptor explicitly before replaying the historical policy forwards.
    if signature == 'public.get_bank_accounts_for_unit_management(bigint)':
        print('DROP FUNCTION IF EXISTS ' + signature + ' RESTRICT;')
    print(re.sub(r'\bCREATE\s+FUNCTION\b', 'CREATE OR REPLACE FUNCTION', prior[signature], count=1, flags=re.I))
# These are solely new policy configuration/audit records, never a money ledger.
print('''DROP TABLE eshop.payment_template_epochs,eshop.payment_template_reviews,eshop.payment_method_policy_commands,
 eshop.payment_method_policy_unit_preferences,eshop.unit_payment_method_policies,
 eshop.organization_payment_method_policies,eshop.payment_method_policy_scopes RESTRICT;
ALTER TABLE eshop.payment_providers DROP COLUMN refund_write_supported,
 DROP COLUMN partial_refund_supported,DROP COLUMN refund_observation_supported;
''')
