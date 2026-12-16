#!/usr/bin/env python3
"""Assemble the forward for cancellation invoice email attachments."""
from migration_forward_owners import migration_cli

if __name__ == '__main__':
    migration_cli('20261216133000_cancellation_invoice_email_attachment.sql')
