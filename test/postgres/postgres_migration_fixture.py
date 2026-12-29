# SPDX-License-Identifier: MIT
"""Owned socket-only PostgreSQL fixture for cumulative source migrations.

Only hosted auth/storage/cron/net interfaces are shimmed. PostgreSQL itself
owns every row lock, transaction and application routine. No network listener,
credentials or external provider is used.
"""
import hashlib
import re
import subprocess
import sys
import tempfile
from pathlib import Path


# Explicit script entry and Supabase callers load this fixture outside tool/ci.
_ci = str(Path(__file__).resolve().parents[2] / "tool" / "ci")
if _ci not in sys.path:
    sys.path.insert(0, _ci)
from pg_stage1_owner import FixtureRecord, Postgres


IDENTITY_ENDPOINT = "20261204063000_sync_identity_expected_owner.sql"
IDENTITY_CUTOFF = "20261204063100_sync_identity_legacy_cutoff.sql"
IDENTITY_RPC = "initialize_own_sync_encryption_v3"


def current_identity_contract(fixture):
    """Select the declared fixture stage without masking missing SQL or grants."""
    cutoff = getattr(fixture, "cutoff", None)
    return (
        (not cutoff or IDENTITY_ENDPOINT < cutoff)
        and IDENTITY_ENDPOINT not in fixture.exclude_migrations
    )


class PostgresMigrationFixture:
    def __init__(self, pg_bin, psql, keep=False, exclude_migrations=()):
        self.pg_bin = Path(pg_bin)
        self.psql = psql
        self.keep = keep
        self.exclude_migrations = frozenset(exclude_migrations)
        self.record = FixtureRecord()
        self.postgres = Postgres(self.record)
        self.root = Path(tempfile.mkdtemp(prefix="unboundchat-cloud-admission-test-"))
        self.data = self.root / "data"
        self.socket = self.root / "socket"
        self.socket.mkdir(mode=0o700)
        self.args = [psql, "-h", str(self.socket), "-U", "synthetic_owner",
                     "-d", "postgres", "-X", "-q", "-A", "-t", "-v",
                     "ON_ERROR_STOP=1", "-v", "VERBOSITY=verbose"]

    def _command(self, args, log):
        with (self.root / log).open("w") as output:
            subprocess.run(args, stdout=output, stderr=subprocess.STDOUT,
                           timeout=self.postgres.command_timeout(20), check=True)

    def __enter__(self):
        try:
            self.record.bind(self.root, self.data)
            self._command([str(self.pg_bin / "initdb"), "-D", str(self.data),
                           "-U", "synthetic_owner", "--auth=trust", "--no-locale"],
                          "init.log")
            self.postgres.start(self.pg_bin, self.root, self.data, self.socket)
            self._bootstrap_platform()
            self._apply_migrations()
            return self
        except BaseException:
            self.close()
            raise

    def _bootstrap_platform(self):
        repo = Path(__file__).resolve().parents[2]
        fixture = (repo / "supabase/functions/_shared/audit_cloud_admission_test.ts").read_text()
        base = re.search(r"const PLATFORM = `(.*?)`;", fixture, re.S).group(1)
        helper = (repo / "supabase/functions/_shared/pglite_migration_test_helper.ts").read_text()
        extension = re.search(r"const PGLITE_PLATFORM_EXTENSION_SHIM = `(.*?)`;", helper, re.S).group(1)
        platform = self.root / "platform.sql"
        platform.write_text("CREATE SCHEMA extensions; CREATE EXTENSION pgcrypto WITH SCHEMA extensions;\n" + base + extension)
        self._command(self.args + ["-f", str(platform)], "platform.log")

    def _apply_migrations(self):
        repo = Path(__file__).resolve().parents[2]
        files = sorted((repo / "supabase/migrations").glob("*.sql"))
        assert files, "empty migration chain"
        applied = 0
        for migration in files:
            if migration.name in self.exclude_migrations:
                print("UNFIXED CONTROL EXCLUDES", migration.name)
                continue
            source = migration.read_text()
            snapshot = self.root / migration.name
            snapshot.write_text(source.replace("CREATE EXTENSION IF NOT EXISTS pg_cron;", "-- platform shim")
                               .replace("CREATE EXTENSION IF NOT EXISTS pg_net;", "-- platform shim"))
            self._command(self.args + ["-f", str(snapshot)], migration.name + ".log")
            applied += 1
            print("APPLY", migration.name, hashlib.sha256(source.encode()).hexdigest())
        print("PASS cumulative actual PostgreSQL migrations", applied)

    def run(self, sql, expected=0):
        result = subprocess.run(self.args, input=sql, text=True, capture_output=True,
                                timeout=self.postgres.command_timeout(8))
        assert result.returncode == expected, (result.stdout, result.stderr)
        return result.stdout.strip(), result.stderr

    def close(self):
        self.postgres.close(self.root, self.data, self.keep)

    def __exit__(self, *_):
        self.close()
