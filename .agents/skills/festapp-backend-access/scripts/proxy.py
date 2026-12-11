#!/usr/bin/env python3
"""SSH ProxyCommand: Keychain service credential stays out of argv and logs."""
import ctypes
import datetime
import json
import os
import re
import sys

SERVICE = 'festapp-backend-ssh'
ACCOUNT = 'festapp-workstation'


def read_keychain_password():
    security = ctypes.CDLL('/System/Library/Frameworks/Security.framework/Security')
    set_interaction = security.SecKeychainSetUserInteractionAllowed
    set_interaction.argtypes = [ctypes.c_ubyte]
    set_interaction.restype = ctypes.c_int32
    if set_interaction(0) != 0:
        raise OSError('Could not disable Keychain interaction')

    get_interaction = security.SecKeychainGetUserInteractionAllowed
    get_interaction.argtypes = [ctypes.POINTER(ctypes.c_ubyte)]
    get_interaction.restype = ctypes.c_int32
    interaction_allowed = ctypes.c_ubyte()
    if get_interaction(ctypes.byref(interaction_allowed)) != 0 or interaction_allowed.value:
        raise OSError('Keychain interaction is enabled')

    find = security.SecKeychainFindGenericPassword
    find.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_char_p,
                     ctypes.c_uint32, ctypes.c_char_p, ctypes.POINTER(ctypes.c_uint32),
                     ctypes.POINTER(ctypes.c_void_p), ctypes.c_void_p]
    find.restype = ctypes.c_int32
    service, account = SERVICE.encode(), ACCOUNT.encode()
    length, data = ctypes.c_uint32(), ctypes.c_void_p()
    status = find(None, len(service), service, len(account), account,
                  ctypes.byref(length), ctypes.byref(data), None)
    if status != 0:
        raise OSError('Non-interactive Keychain lookup failed')

    free_content = security.SecKeychainItemFreeContent
    free_content.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
    free_content.restype = ctypes.c_int32
    try:
        if not data.value or not length.value:
            raise OSError('Empty Keychain credential')
        return ctypes.string_at(data, length.value)
    finally:
        free_content(None, data)


def load_credentials():
    config = json.loads(read_keychain_password())
    if not re.fullmatch(r'[a-z0-9-]+\.festapp\.net', config['hostname']):
        raise ValueError('Invalid target')
    if not isinstance(config['client_id'], str) or not config['client_id'].endswith('.access'):
        raise ValueError('Invalid service identity')
    if not isinstance(config['client_secret'], str) or not config['client_secret']:
        raise ValueError('Missing credential')
    expires_at = config['expires_at']
    if not isinstance(expires_at, str):
        raise ValueError('Invalid credential expiry')
    expiry = datetime.datetime.fromisoformat(expires_at.replace('Z', '+00:00'))
    if expiry <= datetime.datetime.now(datetime.timezone.utc):
        raise ValueError('Expired credential')
    return config


def main():
    try:
        config = load_credentials()
        env = dict(os.environ)
        env['TUNNEL_SERVICE_TOKEN_ID'] = config['client_id']
        env['TUNNEL_SERVICE_TOKEN_SECRET'] = config['client_secret']
        os.execvpe('cloudflared', ['cloudflared', 'access', 'ssh', '--hostname', config['hostname']], env)
    except (OSError, ValueError, KeyError, TypeError):
        sys.stderr.write('Festapp SSH credential unavailable, invalid or expired.\n')
        raise SystemExit(1)


if __name__ == '__main__':
    main()
