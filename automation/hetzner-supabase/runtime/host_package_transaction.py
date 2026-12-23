"""Install a sealed ARM64 Docker package set inside the runtime write fence."""

import hashlib
import os
from pathlib import Path
import re
import subprocess


PACKAGE_NAMES = {
    "containerd.io", "docker-ce", "docker-ce-cli", "docker-ce-rootless-extras",
    "docker-buildx-plugin", "docker-compose-plugin",
}
UNITS = ("docker.socket", "docker.service", "containerd.service")


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def package_pins(archives, digests):
    """Check all six offline archives and return APT's exact package pins."""
    pins = {}
    for filename, expected in digests.items():
        name, separator, suffix = filename.partition("_")
        require(separator and name in PACKAGE_NAMES and name not in pins,
                "Unexpected or duplicate Docker archive.")
        require(re.fullmatch(r"[a-zA-Z0-9.+~:%-]+_arm64\.deb", suffix)
                and re.fullmatch(r"[a-f0-9]{64}", expected), "Invalid ARM64 archive metadata.")
        path = archives / filename
        require(path.is_file() and not path.is_symlink(),
                "Docker archive missing from the offline cache.")
        with path.open("rb") as stream:
            require(hashlib.file_digest(stream, "sha256").hexdigest() == expected,
                    "Docker archive digest mismatch.")
        version = suffix.removesuffix("_arm64.deb").replace("%3a", ":")
        pins[name] = version
    require(set(pins) == PACKAGE_NAMES, "Incomplete Docker package set.")
    return pins


def apt_command(archives, pins):
    return ["apt-get", "-o", f"Dir::Cache::archives={archives}", "--no-install-recommends",
            "--allow-downgrades", "install", *(f"{name}={version}" for name, version in pins.items())]


def validate_simulation(output, pins):
    changed = set()
    for line in output.splitlines():
        if line.startswith(("Remv ", "Purg ")):
            raise RuntimeError("Docker package transaction removes an installed package.")
        if line.startswith("Inst "):
            parts = re.match(r"^Inst (\S+)(?: \[[^]]+\])? \((\S+)", line)
            require(parts is not None, "Unrecognized APT simulation output.")
            name, version = parts.groups()
            name = name.removesuffix(":arm64")
            require(pins.get(name) == version and name not in changed,
                    "Unexpected package or version in Docker transaction.")
            changed.add(name)
    return changed


def simulate(run, archives, pins):
    output = run(["env", "LC_ALL=C", *apt_command(archives, pins), "--simulate"], capture=True)
    changed = validate_simulation(output, pins)
    before = installed_versions(run)
    require(changed == {name for name, version in pins.items() if before.get(name) != version},
            "APT did not select all required package changes.")


def installed_versions(run):
    output = run(["dpkg-query", "-W", "-f=${Package}\t${Version}\n", *sorted(PACKAGE_NAMES)],
                 capture=True)
    return dict(line.split("\t", 1) for line in output.splitlines())


def policy_bytes(run_id):
    require(re.fullmatch(r"[a-z0-9-]+", run_id), "Invalid package transaction identity.")
    return (f"#!/bin/sh\n# Festapp package transaction {run_id}\n"
            'case "$1" in\n'
            '  docker|docker.service|docker.socket|containerd|containerd.service) exit 101 ;;\n'
            'esac\nexit 0\n').encode()


def install_offline(run, archives, pins, run_id, policy=Path("/usr/sbin/policy-rc.d")):
    """Replace packages with the daemons stopped and leave startup to the caller."""
    for unit in UNITS:
        state = run(["systemctl", "show", "-p", "ActiveState", "--value", unit], capture=True)
        require(state == "inactive", "Docker daemon or socket was not stopped.")
    simulate(run, archives, pins)
    contents = policy_bytes(run_id)
    try:
        fd = os.open(policy, os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW, 0o700)
    except FileExistsError:
        require(policy.is_file() and not policy.is_symlink() and policy.read_bytes() == contents,
                "Another installation policy is present.")
    else:
        with os.fdopen(fd, "wb") as stream:
            stream.write(contents)
            stream.flush()
            os.fsync(stream.fileno())
    try:
        run(["env", "LC_ALL=C", "DEBIAN_FRONTEND=noninteractive", "NEEDRESTART_MODE=l",
             *apt_command(archives, pins), "--yes", "--no-download"], timeout=180)
        require(installed_versions(run) == pins, "Installed Docker package set did not match.")
        for unit in UNITS:
            state = run(["systemctl", "show", "-p", "ActiveState", "--value", unit], capture=True)
            require(state == "inactive", "Package installation unexpectedly started a daemon or socket.")
    finally:
        require(not policy.is_symlink() and policy.read_bytes() == contents,
                "Service start policy changed during the transaction.")
        policy.unlink()
