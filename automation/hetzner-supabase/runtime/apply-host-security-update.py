#!/usr/bin/env python3
"""Run the rehearsed, image-only Caddy/Meta and offline Docker update."""

import argparse
from contextlib import ExitStack
from datetime import datetime
import fcntl
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import time
import urllib.request

from host_package_transaction import (
    UNITS, install_offline, installed_versions, package_pins, require, simulate,
)

HERE = Path(__file__).resolve().parent
ROOT = Path("/opt/festapp-supabase/docker")
STATE_ROOT = Path("/var/lib/festapp-host-security-update")
ARCHIVES = Path("/var/cache/apt/archives")
POLICY = Path("/usr/sbin/policy-rc.d")
TARGET = "api.festapp.net"
HOST = "festapp-supabase-rehearsal-01"
DATABASE = "festapp_rehearsal_20260909220601"
CHANGED = {"caddy": "festapp-caddy", "meta": "supabase-meta"}
QUIET_TIMERS = (
    "apt-daily.timer", "apt-daily-upgrade.timer", "festapp-runtime-log-upload.timer",
    "festapp-build-cache-cleanup.timer", "festapp-supabase-backup.timer",
    "festapp-pgbackrest-backup.timer", "festapp-host-retention.timer",
    "festapp-database-retention.timer",
)
CONTAINERS = {
    "supabase-db", "supabase-auth", "supabase-rest", "supabase-edge-functions",
    "supabase-envoy", "supabase-meta", "supabase-pooler", "supabase-studio",
    "festapp-caddy", "festapp-supabase-admin-tunnel", "festapp-mcp-mcp-1",
    "festapp-mcp-global-mcp-1",
}


def load_neighbor(name):
    locator = importlib.util.spec_from_file_location(name, HERE / (name + ".py"))
    module = importlib.util.module_from_spec(locator)
    locator.loader.exec_module(module)
    return module


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def write_state(path, value):
    pending = path.with_suffix(".new")
    with pending.open("w") as stream:
        json.dump(value, stream, indent=2)
        stream.flush()
        os.fsync(stream.fileno())
    pending.replace(path)
    fd = os.open(path.parent, os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def replace_images(overlay, original, images):
    for service, image in images.items():
        current = original["services"][service]["image"]
        require(isinstance(current, str) and current, "Missing current Compose image.")
        expression = r"(?m)^(  " + re.escape(service) + r":\n    image: )" + re.escape(current) + r"$"
        overlay, count = re.subn(expression, lambda match: match[1] + image, overlay)
        require(count == 1, "The installed image declaration changed.")
    return overlay


def maintenance_config(source):
    """Fence all observed public sites and keep the administrator listener local."""
    sites = {
        "{$FESTAPP_SUPABASE_SITE_ADDRESSES}",
        "api.vstupenky.online",
        "http://{$FESTAPP_SUPABASE_ADMIN_HOSTNAME:supabase.festapp.net}:8999",
        "mcp.vstupenky.online",
        "mcp.festapp.net",
    }
    block = re.compile(r"(?m)^(?P<site>[^\s#{][^\n]*|\{\$FESTAPP_SUPABASE_SITE_ADDRESSES\}) \{\n"
                       r"(?P<body>(?:[^\n]*\n)*?)^\}\s*$")
    seen = set()

    def render(match):
        site = match["site"]
        if site.startswith("(") and site.endswith(")"):
            return match[0]
        require(site in sites and site not in seen, "Unexpected Caddy site layout.")
        seen.add(site)
        body = match["body"]
        binds = re.findall(r"(?m)^\s*bind (.+)$", body)
        admin = site.startswith("http://")
        require(binds == (["127.0.0.1"] if admin else []), "Unexpected Caddy listener binding.")
        require(not re.search(r"(?m)^\s*(?:tls|protocols)\s", body),
                "Caddy site-specific transport requires separate review.")
        lines = [site + " {"]
        if admin:
            lines.append("\tbind 127.0.0.1")
        lines.extend(('\theader Retry-After "60"', '\theader Cache-Control "no-store"',
                      '\trespond "Backend maintenance" 503', '}'))
        return "\n".join(lines)

    fenced = block.sub(render, source)
    require(seen == sites, "The complete live Caddy site set must be fenced.")
    return fenced


def verify_model(original, candidate, images):
    for service, image in images.items():
        require(candidate["services"][service]["image"] == image, "Wrong rendered candidate image.")
        candidate["services"][service]["image"] = original["services"][service]["image"]
    require(candidate == original, "The candidate changes more than the two selected images.")


class Update:
    def __init__(self, args, folder, spec, log):
        self.args = args
        self.folder = folder
        self.spec = spec
        self.log = log
        self.env = os.environ.copy()
        self.state_path = folder / "state.json"
        self.overlay = ROOT / "docker-compose.festapp.yml"
        self.caddyfile = ROOT / "caddy/Caddyfile"
        self.helpers = load_neighbor("restart-production-functions")
        files, self.env = self.helpers.compose_inputs((ROOT / ".env").read_text(), self.env)
        self.compose = ["docker", "compose", "--project-directory", str(ROOT),
                        "--env-file", str(ROOT / ".env")]
        for file in files:
            self.compose.extend(("-f", str(ROOT / file)))
        self.images = {key: value["image"] for key, value in
                       spec["compose_candidate"]["candidate"]["services"].items()}
        require(set(self.images) == set(CHANGED), "Unexpected service set.")

    def run(self, args, capture=False, timeout=30, data=None):
        completed = subprocess.run(args, cwd=ROOT, env=self.env, stdout=subprocess.PIPE if capture else self.log,
                                   stderr=self.log, input=data, text=True, timeout=timeout)
        require(completed.returncode == 0, "A runtime command failed; see protected log.")
        return completed.stdout.strip() if capture else None

    def sql(self, query, database=DATABASE, readonly=True):
        statement = f"BEGIN READ ONLY; {query}; COMMIT;" if readonly else query
        argv = ["docker", "exec", "-i", "supabase-db", "psql", "-XAtq", "-v", "ON_ERROR_STOP=1",
                "-U", "supabase_admin", "-d", database]
        return self.run(argv, capture=True, data=statement + "\n")

    def info(self, container):
        return json.loads(self.run(["docker", "inspect", container], True))[0]

    def render(self, extra=None):
        args = self.compose.copy()
        if extra is not None:
            args += ["-f", "-"]
        return json.loads(self.run(args + ["config", "--format", "json"], True, data=extra))

    def identity(self):
        require(self.info("supabase-db")["Image"] == self.spec["postgres_image"],
                "Unexpected PostgreSQL image ID.")
        require(self.sql("SELECT current_setting('server_version_num')='170012' "
                         "AND NOT pg_is_in_recovery() AND EXISTS (SELECT FROM public.organizations "
                         "WHERE id=3 AND data->>'DEFAULT_URL'='https://vstupenky.online')") == "t",
                "Canonical database/version/organization mismatch.")

    def preflight(self):
        require(self.run(["uname", "-r"], True) == self.spec["kernel"], "Kernel changed.")
        require(shutil.disk_usage(ROOT).free >= self.spec["minimum_free_bytes"],
                "Insufficient recovery space.")
        available = re.search(r"^MemAvailable:\s+(\d+) kB$", Path("/proc/meminfo").read_text(), re.M)
        require(available and int(available[1]) >= 512 * 1024, "Insufficient available memory.")
        require(not POLICY.exists() and not POLICY.is_symlink(), "A service start policy is already present.")
        require(not self.state_path.exists(), "Use the existing update state for recovery.")
        self.identity()
        require(set(self.run(["docker", "ps", "--format", "{{.Names}}"], True).splitlines()) == CONTAINERS,
                "Running container set changed.")
        require(self.sql("SELECT current_setting('archive_mode')='on' AND "
                         "last_archived_time > clock_timestamp()-interval '10 minutes' AND "
                         "coalesce(last_failed_time < last_archived_time, true) AND NOT EXISTS "
                         "(SELECT FROM pg_ls_archive_statusdir() WHERE name LIKE '%.ready' "
                         "AND modification < clock_timestamp()-interval '10 minutes') "
                         "FROM pg_stat_archiver") == "t", "WAL archive is not current.")
        backup = json.loads(Path("/var/lib/festapp-pgbackrest/last-backup.json").read_text())
        require(backup["archive_check_passed"] and time.time() - backup["backup_stop"] < 26 * 3600,
                "Current physical backup confirmation required.")
        for file, sha in self.spec["compose_candidate"]["baseline_sources"].items():
            require("/" not in file and digest(ROOT / file) == sha, "Compose inputs changed.")
        stat = self.caddyfile.stat()
        container_stat = self.run(["docker", "exec", "festapp-caddy", "stat", "-Lc", "%d:%i",
                                   "/etc/caddy/Caddyfile"], True)
        require(container_stat == f"{stat.st_dev}:{stat.st_ino}", "Caddy bind is stale.")
        require(digest(self.caddyfile) == self.spec["caddy_sha256"], "Installed Caddyfile changed.")
        fenced = maintenance_config(self.caddyfile.read_text())
        self.run(["docker", "exec", "-i", "festapp-caddy", "caddy", "validate",
                  "--config", "/dev/stdin", "--adapter", "caddyfile"], data=fenced)
        old = self.render()
        require("realtime" not in old["services"], "Retired Realtime is enabled.")
        self.helpers.validate_configuration(old, self.info("supabase-edge-functions"))
        patched = replace_images(self.overlay.read_text(), old, self.images)
        candidate = self.spec["compose_candidate"]["candidate"]
        verify_model(old, self.render(json.dumps(candidate)), self.images)
        for service, image in self.images.items():
            previous = self.info(CHANGED[service])["Image"]
            require(self.info(old["services"][service]["image"])["Id"] == previous,
                    "Old rendered image differs from the running container.")
            require(self.info(image)["Architecture"] == "arm64", "Candidate image is not staged for ARM64.")
        pins = {side: package_pins(ARCHIVES, self.spec["package_sha256"][side])
                for side in ("before", "after")}
        require(installed_versions(self.run) == pins["before"], "Installed Docker package versions drifted.")
        simulate(self.run, ARCHIVES, pins["after"])
        return old, patched, pins

    def checkpoint(self, phase):
        self.state["phase"] = phase
        write_state(self.state_path, self.state)

    def within_window(self):
        require(time.time() + self.spec["return_reserve_seconds"] < self.args.window_end,
                "The rehearsed return can no longer fit in the maintenance window.")

    def step(self, phase, fn):
        self.within_window()
        self.checkpoint(phase)
        fn()

    def caddy(self, content):
        self.caddyfile.write_text(content)
        command = ["docker", "exec", "festapp-caddy", "caddy"]
        config = ["--config", "/etc/caddy/Caddyfile", "--adapter", "caddyfile"]
        self.run(command + ["validate"] + config)
        self.run(command + ["reload"] + config)

    def pause(self):
        active = [unit for unit, was_active in self.state["timers"].items() if was_active]
        if active:
            self.run(["systemctl", "stop", *active])
        for unit in self.state["timers"]:
            service = unit.removesuffix(".timer") + ".service"
            phase = self.run(["systemctl", "show", "-p", "ActiveState", "--value", service], True)
            require(phase not in ("active", "activating"), "A background writer is still running.")
        self.sql("UPDATE public.email_capacity SET paused=true", readonly=False)
        self.sql("UPDATE cron.job SET active=false WHERE active", "postgres", False)
        for _ in range(self.spec["email_drain_seconds"]):
            if self.sql("SELECT NOT EXISTS (SELECT FROM public.email_messages "
                        "WHERE workflow_state IN ('preparing','sending'))") == "t":
                return
            self.within_window()
            time.sleep(1)
        raise RuntimeError("Email queue did not drain before the stop point.")

    def stop_clients(self):
        started = time.time()
        self.caddy(maintenance_config((self.folder / "caddy.original").read_text()))
        self.check_caddy_fence()
        self.drain_and_archive(started)

    def check_caddy_fence(self):
        admin_host = self.render()["services"]["caddy"]["environment"]["FESTAPP_SUPABASE_ADMIN_HOSTNAME"]
        require(re.fullmatch(r"[a-z0-9.-]+", admin_host), "Unexpected admin hostname.")
        probes = (
            [f"https://{TARGET}/rest/v1/"],
            ["-H", f"Host: {admin_host}", "http://127.0.0.1:8999/rest/v1/"],
        )
        for request in probes:
            response = self.run(["curl", "--max-time", "8", "--silent", "--show-error", "-i",
                                 *request], True).lower()
            require(re.search(r"http/[^\s]+ 503", response) and "retry-after: 60" in response
                    and "cache-control: no-store" in response, "Admission fence did not pass.")

    def drain_and_archive(self, started):
        for _ in range(self.spec["function_drain_seconds"]):
            lines = self.run(["docker", "logs", "--since", str(int(started)), "--tail", "100",
                              "supabase-edge-functions"], True)
            metrics = [json.loads(line.split("festapp_runtime_resource_metrics ", 1)[1])
                       for line in lines.splitlines() if "festapp_runtime_resource_metrics {" in line]
            if any(row.get("at", 0) >= started * 1000 and row["receivedRequestsCount"]
                   == row["handledRequestsCount"] for row in metrics):
                break
            self.within_window()
            time.sleep(1)
        else:
            raise RuntimeError("Functions did not drain before the stop point.")
        for containers in (("festapp-mcp-mcp-1", "festapp-mcp-global-mcp-1"),
                           ("supabase-edge-functions", "supabase-auth", "supabase-rest",
                            "supabase-meta", "supabase-pooler", "supabase-studio", "supabase-envoy")):
            self.run(["docker", "stop", "--time", "15", *containers], timeout=25)
        require(self.sql("SELECT count(*)=0 FROM pg_stat_activity WHERE backend_type='client backend' "
                         "AND pid<>pg_backend_pid()") == "t", "Database still has an unfenced client.")
        self.state["fencing_lsn"] = self.sql("SELECT pg_current_wal_lsn()")
        self.state["fencing_segment"] = self.sql("SELECT pg_walfile_name(pg_switch_wal())", readonly=False)
        self.checkpoint("archiving_fence")
        for _ in range(self.spec["wal_wait_seconds"]):
            segment = self.state["fencing_segment"]
            require(re.fullmatch(r"[A-F0-9]{24}", segment), "Invalid fencing WAL segment.")
            if self.sql(f"SELECT last_archived_wal >= '{segment}' FROM pg_stat_archiver") == "t":
                return
            self.within_window()
            time.sleep(1)
        raise RuntimeError("Fenced WAL did not reach the off-host archive.")

    def stop_daemons(self):
        if self.run(["systemctl", "show", "-p", "ActiveState", "--value", "docker.service"],
                    True) == "active":
            running = set(self.run(["docker", "ps", "--format", "{{.Names}}"], True).splitlines())
            require(running <= CONTAINERS, "An unexpected container appeared.")
            # Keep the database until all clients have stopped.
            clients = sorted(running - {"supabase-db"})
            if clients:
                self.run(["docker", "stop", "--time", "15", *clients], timeout=25)
            if "supabase-db" in running:
                self.run(["docker", "stop", "--time", "30", "supabase-db"], timeout=40)
        self.run(["systemctl", "stop", *UNITS], timeout=30)

    def boot(self, overlay, return_to_original):
        self.overlay.write_text(overlay)
        self.run(["systemctl", "start", "containerd.service", "docker.service"])
        running = set(self.run(["docker", "ps", "--format", "{{.Names}}"], True).splitlines())
        require(not running, "A container started before the controlled startup.")
        self.run(["docker", "start", self.state["containers"]["supabase-db"]["id"]])
        for _ in range(30):
            # Do not recreate the database. Verify its stored container and mount identity.
            try:
                self.identity()
                break
            except RuntimeError:
                time.sleep(1)
        else:
            raise RuntimeError("Original PostgreSQL container did not become ready.")
        require(sorted(self.info("supabase-db")["Mounts"], key=lambda item: item["Destination"])
                == self.state["db_mounts"], "Original PostgreSQL mounts changed.")
        for group in (("supabase-auth", "supabase-rest", "supabase-pooler"),
                      ("supabase-edge-functions", "supabase-studio", "supabase-envoy",
                       "festapp-supabase-admin-tunnel")):
            self.run(["docker", "start", *(self.state["containers"][name]["id"] for name in group)])
        self.run(self.compose + ["up", "-d", "--no-deps", "--pull", "never", "--wait",
                                "--wait-timeout", "45", *CHANGED], timeout=60)
        model = self.render()
        for name in CONTAINERS - set(CHANGED.values()) - {
                "festapp-mcp-mcp-1", "festapp-mcp-global-mcp-1"}:
            require(self.info(name)["Id"] == self.state["containers"][name]["id"],
                    "An unchanged service was recreated.")
        for service, name in CHANGED.items():
            expected = (self.state["containers"][name]["image"] if return_to_original else
                        self.info(self.images[service])["Id"])
            require(self.info(name)["Image"] == expected, "Pinned image did not start.")
        self.require_healthy(CONTAINERS - {"festapp-mcp-mcp-1", "festapp-mcp-global-mcp-1"})
        self.helpers.validate_configuration(model, self.info("supabase-edge-functions"))
        self.check_caddy_fence()
        self.helpers.probe(self.info("supabase-edge-functions"))
        env = model["services"]["functions"]["environment"]
        for path, key in (("/auth/v1/health", env["SUPABASE_ANON_KEY"]),
                          ("/rest/v1/organizations?select=id&id=eq.3", env["SUPABASE_SERVICE_ROLE_KEY"])):
            request = urllib.request.Request("http://127.0.0.1:8000" + path,
                                             headers={"apikey": key, "Authorization": "Bearer " + key})
            with urllib.request.urlopen(request, timeout=8) as response:
                require(response.status == 200, "Canonical read probe failed.")

    def require_healthy(self, names):
        deadline = time.monotonic() + 40
        while True:
            states = [self.info(name)["State"] for name in names]
            if all(state["Running"] and state.get("Health", {}).get("Status", "healthy") == "healthy"
                   for state in states):
                return
            require(time.monotonic() < deadline, "A required service did not reach healthy state.")
            time.sleep(1)

    def reopen(self):
        # Record the point after which automatic binary rollback is forbidden.
        self.checkpoint("opening")
        for job in self.state["cron"]:
            value = "true" if job["active"] else "false"
            self.sql(f"UPDATE cron.job SET active={value} WHERE jobid={int(job['id'])}", "postgres", False)
        value = "true" if self.state["email_paused"] else "false"
        self.sql(f"UPDATE public.email_capacity SET paused={value}", readonly=False)
        self.run(["docker", "start", *[self.state["containers"][name]["id"]
                                      for name in ("festapp-mcp-mcp-1", "festapp-mcp-global-mcp-1")]])
        self.caddy((self.folder / "caddy.original").read_text())
        active = [unit for unit, was_active in self.state["timers"].items() if was_active]
        if active:
            self.run(["systemctl", "start", *active])

    def apply(self):
        _, patched, pins = self.preflight()
        (self.folder / "caddy.original").write_bytes(self.caddyfile.read_bytes())
        (self.folder / "compose.original").write_bytes(self.overlay.read_bytes())
        self.state = {
            "source_sha": self.args.source_sha, "boot_id": boot_id(),
            "spec_sha256": digest(self.args.spec),
            "timers": {unit: self.run(["systemctl", "show", "-p", "ActiveState",
                                       "--value", unit], True) == "active"
                       for unit in QUIET_TIMERS},
            "containers": {name: {"id": info["Id"], "image": info["Image"]}
                           for name in sorted(CONTAINERS) for info in (self.info(name),)},
            "email_paused": self.sql("SELECT paused FROM public.email_capacity") == "t",
            "cron": json.loads(self.sql("SELECT coalesce(json_agg(json_build_object("
                                        "'id',jobid,'active',active)),'[]') FROM cron.job", "postgres")),
            "db_mounts": sorted(self.info("supabase-db")["Mounts"], key=lambda item: item["Destination"]),
            "original_overlay_sha": digest(self.folder / "compose.original"),
            "original_caddy_sha": digest(self.folder / "caddy.original"),
        }
        self.step("pausing", self.pause)
        self.step("fencing", self.stop_clients)
        self.step("stopping_engine", self.stop_daemons)
        self.step("installing_packages", lambda: install_offline(self.run, ARCHIVES, pins["after"], self.args.run_id))
        self.step("starting_candidate", lambda: self.boot(patched, False))
        self.within_window()
        self.reopen()
        self.checkpoint("applied")

    def return_to_original(self):
        self.state = json.loads(self.state_path.read_text())
        require(self.state["source_sha"] == self.args.source_sha and self.state["boot_id"] == boot_id()
                and self.state["spec_sha256"] == digest(self.args.spec),
                "The journal does not match the boot or approved inputs.")
        require(self.state["phase"] not in ("opening", "applied", "returned"),
                "Admission may already be open; binary return requires review.")
        require(digest(self.folder / "compose.original") == self.state["original_overlay_sha"]
                and digest(self.folder / "caddy.original") == self.state["original_caddy_sha"],
                "Original configuration snapshot changed.")
        if self.state["phase"] != "pausing":
            self.checkpoint("return_stopping_engine")
            # A prior failure can leave Caddy's on-disk input partially written.
            # The next controlled start must still be fenced.
            self.caddyfile.write_text(maintenance_config((self.folder / "caddy.original").read_text()))
            self.stop_daemons()
            self.checkpoint("returning_packages")
            pins = package_pins(ARCHIVES, self.spec["package_sha256"]["before"])
            install_offline(self.run, ARCHIVES, pins, self.args.run_id)
            self.checkpoint("starting_original")
            self.boot((self.folder / "compose.original").read_text(), True)
        self.reopen()
        self.checkpoint("returned")


def boot_id():
    return Path("/proc/sys/kernel/random/boot_id").read_text().strip()


def window_timestamp(value):
    point = datetime.fromisoformat(value)
    if point.utcoffset() is None:
        raise argparse.ArgumentTypeError("Maintenance time requires an explicit timezone.")
    return point.timestamp()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--spec", type=Path, required=True)
    parser.add_argument("--source-sha", required=True)
    parser.add_argument("--spec-sha256", required=True)
    parser.add_argument("--target", required=True)
    parser.add_argument("--run-id", required=True)
    parser.add_argument("--window-start", type=window_timestamp)
    parser.add_argument("--window-end", type=window_timestamp)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--dry-run", action="store_true")
    mode.add_argument("--apply", action="store_true")
    mode.add_argument("--return-to-original", action="store_true")
    args = parser.parse_args()
    require(os.geteuid() == 0 and os.uname().nodename.split(".")[0] == HOST and args.target == TARGET,
            "Run only as root on the canonical target.")
    require(re.fullmatch(r"host-security-[a-z0-9-]+", args.run_id), "Invalid update run identity.")
    require(args.spec.is_file() and not args.spec.is_symlink() and args.spec.stat().st_uid == 0
            and args.spec.stat().st_mode & 0o077 == 0 and digest(args.spec) == args.spec_sha256,
            "Expected a private sealed specification.")
    spec = json.loads(args.spec.read_text())
    require(spec["source_sha"] == args.source_sha and re.fullmatch(r"[a-f0-9]{40}", args.source_sha),
            "Unexpected authoritative source revision.")
    require(spec["rehearsal"]["status"] == "pass" and
            spec["rehearsal"]["return_seconds"] <= spec["return_reserve_seconds"],
            "A complete measured rehearsal and return are required.")
    require(args.dry_run or args.return_to_original or
            args.window_start and args.window_end and args.window_start <= time.time() < args.window_end,
            "The authorized service window must still be open.")
    os.umask(0o077)
    folder = STATE_ROOT / args.run_id
    folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    require(not folder.is_symlink() and folder.stat().st_uid == 0 and folder.stat().st_mode & 0o077 == 0,
            "State directory must be private and root-owned.")
    with ExitStack() as stack:
        for path in (ROOT / ".festapp-runtime-upgrade.lock", Path("/var/backups/festapp-supabase/.lock"),
                     Path("/var/lib/festapp-pgbackrest/backup.lock")):
            lock = stack.enter_context(path.open("a"))
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        log = stack.enter_context((folder / "commands.log").open("a"))
        update = Update(args, folder, spec, log)
        if args.dry_run:
            update.preflight()
            print("Host security dry-run passed.")
        elif args.return_to_original:
            update.return_to_original()
            print("Original host packages and services restored; live verification required.")
        else:
            update.apply()
            print("Host and selected services updated; live verification required.")


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        print(str(error) if isinstance(error, RuntimeError) else
              "Host security update failed; check the protected update journal.")
        raise SystemExit(1) from None
