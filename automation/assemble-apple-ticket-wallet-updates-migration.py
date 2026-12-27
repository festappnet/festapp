#!/usr/bin/env python3
import sys
from migration_forward_owners import migration_cli
if __name__ == '__main__':
    if '--check' not in sys.argv:
        migration_cli('20261227090000_apple_wallet_change_scheduling.sql')
    else:
        migration_cli('20261113190000_apple_ticket_wallet_updates.sql', '20261227090000_apple_wallet_change_scheduling.sql')
