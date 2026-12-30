#!/usr/bin/python3
"""Root-owned helper for the dedicated denial relay. Never forwards raw logs."""
import datetime
import os
import re
import selectors
import subprocess
import sys
import time

STAMP = re.compile(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z")
ENVELOPE = re.compile(rb"\bLOG:\s+festapp_security_export_denied_v1 [a-f0-9]{64} \{[^\r\n]+\}$")
MAX_BYTES = 4_000_000


def main(args):
    if os.geteuid() != 0 or len(args) != 6 or args[:2] != ["logs", "--since"] or args[3] != "--until" or args[5] != "supabase-db":
        return 2
    since, until = args[2], args[4]
    if not STAMP.fullmatch(since) or not STAMP.fullmatch(until):
        return 2
    try:
        start, stop = (datetime.datetime.fromisoformat(value[:-1] + "+00:00") for value in (since, until))
    except ValueError:
        return 2
    if not datetime.timedelta() < stop - start <= datetime.timedelta(seconds=75):
        return 2
    if stop > datetime.datetime.now(datetime.timezone.utc):
        return 2

    data = bytearray()
    with subprocess.Popen(["/usr/bin/docker", *args], stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL) as docker:
        with selectors.DefaultSelector() as selector:
            selector.register(docker.stdout, selectors.EVENT_READ)
            deadline = time.monotonic() + 8
            complete = False
            while time.monotonic() < deadline and selector.select(max(0, deadline - time.monotonic())):
                chunk = os.read(docker.stdout.fileno(), 64 * 1024)
                if not chunk:
                    complete = True
                    break
                data.extend(chunk)
                if len(data) > MAX_BYTES:
                    docker.kill()
                    return 75
            if not complete:
                if docker.poll() is None:
                    docker.kill()
                return 1
            try:
                if docker.wait(timeout=max(0.01, deadline - time.monotonic())) != 0:
                    return 1
            except subprocess.TimeoutExpired:
                docker.kill()
                return 1
    for line in data.splitlines():
        match = ENVELOPE.search(line)
        if match:
            sys.stdout.buffer.write(match.group() + b"\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
