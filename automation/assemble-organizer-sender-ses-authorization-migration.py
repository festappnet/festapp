#!/usr/bin/env python3
"""Build the forward migration for SES authorization of custom senders."""
from migration_forward_owners import migration_cli

migration_cli("20261221002700_organizer_sender_ses_authorization.sql")
