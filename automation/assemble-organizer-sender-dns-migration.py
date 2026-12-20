#!/usr/bin/env python3
"""Build the forward migration for automatic organizer sender verification."""
from migration_forward_owners import migration_cli

migration_cli("20261221001000_organizer_sender_dns_recovery.sql")
