# SPDX-License-Identifier: MIT
"""Real, owned GoTrue/PostgREST fixture; Auth is never a JWT/table shim.

The prerequisite manifest is produced separately from reviewed official immutable
artifacts. Every executable, native library and bootstrap SQL must be pinned.
Passwords/JWT signing material arrive through runtime secret injection. Only
loopback services and a fresh private PostgreSQL socket are allowed. This is
synthetic local integration proof, never a physical-device or hosted-saga proof.
"""
import base64
import hashlib
import hmac
import http.client
import json
import os
import re
import socket
import subprocess
import sys
import time
import urllib.parse
from pathlib import Path

from postgres_migration_fixture import PostgresMigrationFixture


class FixtureFailure(RuntimeError):
    """Categorical failure deliberately excludes bodies, tokens and secrets."""


def _require(condition, category):
    if not condition:
        raise FixtureFailure(category)


def _birth(pid):
    try:
        return Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()[19]
    except FileNotFoundError:
        return None


def _port():
    with socket.socket() as candidate:
        candidate.bind(("127.0.0.1", 0))
        return candidate.getsockname()[1]


def _b64(value):
    return base64.urlsafe_b64encode(value).rstrip(b"=").decode("ascii")


class SupabaseAuthMigrationFixture(PostgresMigrationFixture):
    def __init__(self, pg_bin, psql, prerequisite_manifest, keep=False):
        super().__init__(pg_bin, psql, keep)
        self.manifest_path = Path(prerequisite_manifest).resolve(strict=True)
        self.manifest = json.loads(self.manifest_path.read_text())
        self.children = []
        self._close_started = False
        self._close_error = None
        self.auth_port, self.rest_port = _port(), _port()
        while self.rest_port == self.auth_port:
            self.rest_port = _port()
        self.secrets = {}
        self._artifact_hashes = {}
        self._artifact_layout = None

    def _layout(self):
        root = Path(self.manifest["artifactRoot"]).resolve(strict=True)
        actual = {}
        for path in root.rglob("*"):
            relative = str(path.relative_to(root))
            if path.is_symlink():
                actual[relative] = hashlib.sha256(
                    b"symlink\0" + os.readlink(path).encode()).hexdigest()
                _require(path.resolve().is_relative_to(root), "native_symlink_leaves_artifact_root")
            elif path.is_file():
                actual[relative] = hashlib.sha256(path.read_bytes()).hexdigest()
        _require(len(actual) <= 256, "native_layout_entry_limit")
        return actual

    def _verify_prerequisites(self):
        _require(self.manifest.get("mode") == "OFFICIAL_IMMUTABLE_LOCAL_AUTH",
                 "unreviewed_prerequisite_manifest")
        for name in ("gotrue", "postgrest"):
            image = self.manifest["images"][name]
            _require(re.fullmatch(r"sha256:[0-9a-f]{64}", image["manifestDigest"]),
                     "missing_immutable_image_digest")
            _require(image["platform"] == "linux/amd64", "foreign_image_platform")
        self._artifact_layout = self._layout()
        _require(self._artifact_layout == self.manifest["layout"],
                 "native_artifact_complete_layout_changed")
        artifacts = self.manifest["artifacts"]
        _require(0 < len(artifacts) <= 128, "native_artifact_graph_limit")
        for item in artifacts:
            path = Path(item["path"]).resolve(strict=True)
            _require(path.is_file(), "missing_native_artifact")
            _require(path.is_relative_to(Path(self.manifest["artifactRoot"]).resolve()),
                     "native_artifact_leaves_owned_root")
            digest = hashlib.sha256(path.read_bytes()).hexdigest()
            _require(digest == item["sha256"], "native_artifact_digest_changed")
            _require(str(path) not in self._artifact_hashes, "duplicate_native_artifact")
            self._artifact_hashes[str(path)] = digest
        for key in ("gotrueExecutable", "postgrestExecutable"):
            _require(str(Path(self.manifest[key]).resolve()) in self._artifact_hashes,
                     "unpinned_native_executable")
        loader = self.manifest.get("loaderExecutable")
        if loader is not None:
            _require(str(Path(loader).resolve()) in self._artifact_hashes,
                     "unpinned_native_loader")
        for sql in self.manifest["bootstrapSql"]:
            _require(str(Path(sql).resolve()) in self._artifact_hashes,
                     "unpinned_official_auth_bootstrap")
        _require(0 < len(self.manifest["bootstrapSql"]) <= 8, "official_auth_bootstrap_limit")
        migration_root = Path(self.manifest["gotrueMigrationsDirectory"]).resolve(strict=True)
        _require(migration_root.is_dir() and migration_root.is_relative_to(
                 Path(self.manifest["artifactRoot"]).resolve()), "foreign_auth_migration_directory")
        declared_migrations = self.manifest["authMigrationFiles"]
        _require(0 < len(declared_migrations) <= 128, "auth_migration_inventory_limit")
        actual_migrations = sorted(str(p.resolve()) for p in migration_root.iterdir()
                                   if p.is_file() and p.name.endswith(".up.sql"))
        _require(actual_migrations == sorted(declared_migrations),
                 "original_auth_migration_inventory_changed")
        _require(all(path in self._artifact_hashes for path in actual_migrations),
                 "unpinned_original_auth_migration")
        # Provisioning/injection is an orchestrator prerequisite, never printed.
        for name in ("JWT_SECRET", "DB_PASSWORD", "USER_PASSWORD"):
            value = os.environ.get("CLOUD_AUTH_FIXTURE_" + name, "")
            _require(len(value) >= 32, "missing_runtime_fixture_secret")
            self.secrets[name] = value

    def _service_token(self):
        # Infrastructure-only service credential for the isolated local namespace.
        # All authenticated user/session tokens are issued by genuine GoTrue.
        now = int(time.time())
        header = _b64(b'{"alg":"HS256","typ":"JWT"}')
        payload = _b64(json.dumps({"role": "service_role", "iss": "supabase",
                                  "iat": now, "exp": now + 900},
                                 separators=(",", ":")).encode())
        body = (header + "." + payload).encode()
        return body.decode() + "." + _b64(hmac.new(
            self.secrets["JWT_SECRET"].encode(), body, hashlib.sha256).digest())

    def _database_url(self, role):
        password = urllib.parse.quote(self.secrets["DB_PASSWORD"], safe="")
        query = urllib.parse.urlencode({"host": str(self.socket)})
        return f"postgresql://{role}:{password}@/postgres?{query}"

    def _start(self, executable_key, env, label):
        executable = str(Path(self.manifest[executable_key]).resolve())
        # Logs can contain native configuration diagnostics: protected fixture-only
        # files, never streamed to stdout or copied into value-free receipts.
        log_path = self.root / (label + ".log")
        descriptor = os.open(log_path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
        with os.fdopen(descriptor, "wb") as log:
            command = [executable]
            if self.manifest.get("loaderExecutable"):
                command.insert(0, str(Path(self.manifest["loaderExecutable"]).resolve()))
            child = subprocess.Popen(command, env=env, stdout=log,
                                     stderr=subprocess.STDOUT, cwd=self.root)
            # Record ownership before a birth read or log close can fail.
            owner = {"process": child, "birth": None, "label": label}
            self.children.append(owner)
            owner["birth"] = _birth(child.pid)
        _require(owner["birth"] is not None, "native_child_birth_not_captured")

    def request(self, service, method, route, bearer=None, body=None):
        _require(not self._close_started, "fixture_admission_closed")
        _require(route.startswith("/") and not route.startswith("//")
                 and "\r" not in route and "\n" not in route,
                 "foreign_http_route")
        port = self.auth_port if service == "auth" else self.rest_port
        _require(service in ("auth", "rest"), "unknown_http_service")
        connection = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
        headers = {"Content-Type": "application/json"}
        if bearer is not None:
            headers["Authorization"] = "Bearer " + bearer
        if service == "rest":
            headers["Prefer"] = "return=representation"
        try:
            connection.request(method, route, json.dumps(body) if body is not None else None,
                               headers)
            response = connection.getresponse()
            raw = response.read(65537)
            _require(len(raw) <= 65536, "http_response_byte_limit")
            _require(not 300 <= response.status < 400, "unexpected_http_redirect")
            try:
                value = json.loads(raw) if raw else None
            except (ValueError, UnicodeError):
                raise FixtureFailure("malformed_local_http_response") from None
            return response.status, value
        finally:
            # Join the local response and close its original socket. No claim about
            # remote FIN; every server process is separately stopped/waited below.
            connection.close()

    def _wait_ready(self, service):
        end = time.monotonic() + 15
        while time.monotonic() < end:
            for owner in self.children:
                _require(owner["process"].poll() is None, "native_service_exited")
            try:
                # The OpenAPI root grows with the cumulative schema and is not
                # a bounded readiness response. Exercise an actual zero-row
                # table query using the fixture's infrastructure credential.
                route = ("/health" if service == "auth" else
                         "/user_ssh_authority?select=user_id&limit=0")
                bearer = None if service == "auth" else self._service_token()
                status, _ = self.request(service, "GET", route, bearer)
                if status == 200:
                    return
            except (OSError, http.client.HTTPException):
                pass
            time.sleep(0.05)
        raise FixtureFailure("native_service_readiness_timeout")

    def _bootstrap_platform(self):
        self._verify_prerequisites()
        # The official container entrypoint creates these database principals
        # before its SQL init scripts. Our socket-only initdb uses its existing
        # synthetic_owner; recreate only the two prerequisite principals here.
        self.run("CREATE ROLE postgres LOGIN SUPERUSER CREATEDB CREATEROLE REPLICATION;"
                 "CREATE ROLE supabase_admin LOGIN SUPERUSER CREATEDB CREATEROLE REPLICATION;")
        # These are exact official source postimages, not authored Auth shims.
        for index, path in enumerate(self.manifest["bootstrapSql"]):
            self._command(self.args + ["-f", str(Path(path).resolve())],
                          f"official-platform-{index}.log")
        # The official PostgreSQL bootstrap already records historical Auth
        # migrations. GoTrue adds its embedded migrations to that namespace;
        # the complete expected inventory includes both original sets.
        bootstrap_versions, _ = self.run(
            "SELECT version FROM auth.schema_migrations ORDER BY version;")
        original_versions = bootstrap_versions.splitlines()
        _require(0 < len(original_versions) <= 128
                 and len(set(original_versions)) == len(original_versions)
                 and all(re.fullmatch(r"[0-9]+", value)
                         for value in original_versions),
                 "invalid_original_auth_bootstrap_versions")
        expected_versions = set(original_versions)
        for path in self.manifest["authMigrationFiles"]:
            match = re.fullmatch(r"([0-9]+)_[^.]+(?:\.postgres)?\.up\.sql",
                                 Path(path).name)
            _require(match is not None, "unsupported_original_auth_migration_name")
            expected_versions.add(match.group(1))
        password = self.secrets["DB_PASSWORD"]
        # psql input is not an argv/log payload. The password is parameter-escaped;
        # an error is categorical and native diagnostic files remain private.
        escaped = password.replace("'", "''")
        setup = (f"ALTER ROLE supabase_auth_admin LOGIN PASSWORD '{escaped}';"
                 f"ALTER ROLE authenticator LOGIN PASSWORD '{escaped}';"
                 "ALTER ROLE service_role BYPASSRLS;"
                 "GRANT anon,authenticated,service_role TO authenticator;")
        result = subprocess.run(self.args, input=setup, text=True,
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                timeout=8)
        _require(result.returncode == 0, "official_role_configuration_failed")
        repo = Path(__file__).resolve().parents[2]
        fixture = (repo / "supabase/functions/_shared/audit_cloud_admission_test.ts").read_text()
        base = re.search(r"const PLATFORM = `(.*?)`;", fixture, re.S).group(1)
        helper = (repo / "supabase/functions/_shared/pglite_migration_test_helper.ts").read_text()
        extension = re.search(r"const PGLITE_PLATFORM_EXTENSION_SHIM = `(.*?)`;",
                              helper, re.S).group(1)
        # Only storage/cron/net remain explicitly synthetic. No Auth table,
        # function, column or session inputs are taken from PLATFORM shims.
        remaining = ("CREATE SCHEMA IF NOT EXISTS extensions;"
                     "CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA extensions;"
                     "CREATE SCHEMA storage; CREATE SCHEMA IF NOT EXISTS graphql_public;"
                     "GRANT USAGE ON SCHEMA storage TO authenticated;"
                     "ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT,INSERT,"
                     "UPDATE,DELETE ON TABLES TO authenticated;" +
                     base[base.index("  CREATE TABLE storage.objects"):] +
                     extension[extension.index("  CREATE TABLE storage.migrations"):])
        platform = self.root / "non-auth-platform.sql"
        platform.write_text(remaining)
        self._command(self.args + ["-f", str(platform)], "non-auth-platform.log")
        env = self._native_env()
        env.update({"GOTRUE_API_HOST": "127.0.0.1", "GOTRUE_API_PORT": str(self.auth_port),
                    "GOTRUE_DB_DRIVER": "postgres", "GOTRUE_DB_DATABASE_URL":
                    self._database_url("supabase_auth_admin"),
                    "GOTRUE_DB_NAMESPACE": "auth", "GOTRUE_SITE_URL":
                    f"http://127.0.0.1:{self.auth_port}", "API_EXTERNAL_URL":
                    f"http://127.0.0.1:{self.auth_port}",
                    "GOTRUE_JWT_SECRET": self.secrets["JWT_SECRET"],
                    "GOTRUE_JWT_AUD": "authenticated", "GOTRUE_JWT_EXP": "3600",
                    "GOTRUE_JWT_DEFAULT_GROUP_NAME": "authenticated",
                    "GOTRUE_DISABLE_SIGNUP": "true", "GOTRUE_EXTERNAL_EMAIL_ENABLED": "true"})
        self._start("gotrueExecutable", env, "gotrue")
        self._wait_ready("auth")
        actual, _ = self.run(
            "SELECT version FROM auth.schema_migrations ORDER BY version;")
        rows = actual.splitlines()
        _require(len(rows) == len(set(rows)) and set(rows) == expected_versions,
                 "auth_original_migration_inventory_mismatch")
        counts, _ = self.run(
            "SELECT count(*) FROM auth.users; SELECT count(*) FROM auth.sessions;")
        _require(counts.splitlines() == ["0", "0"],
                 "auth_not_genuine_fresh_migrated_namespace")

    def _native_env(self):
        # Avoid inherited proxy/provider/production credentials and loader paths.
        env = {"PATH": "/usr/bin:/bin", "HOME": str(self.root), "LANG": "C.UTF-8"}
        libraries = self.manifest.get("libraryDirectories", [])
        for directory in libraries:
            _require(any(str(Path(p).parent) == str(Path(directory).resolve())
                         for p in self._artifact_hashes), "unpinned_native_library_directory")
        if libraries:
            env["LD_LIBRARY_PATH"] = ":".join(libraries)
        return env

    def _apply_migrations(self):
        super()._apply_migrations()
        self.run("GRANT USAGE ON SCHEMA public TO anon,authenticated,service_role;"
                 "GRANT SELECT,INSERT,UPDATE,DELETE ON public.user_ssh_authority TO service_role;")
        env = self._native_env()
        env.update({"PGRST_DB_URI": self._database_url("authenticator"),
                    "PGRST_DB_SCHEMAS": "public", "PGRST_DB_ANON_ROLE": "anon",
                    "PGRST_JWT_SECRET": self.secrets["JWT_SECRET"],
                    "PGRST_SERVER_HOST": "127.0.0.1", "PGRST_SERVER_PORT": str(self.rest_port),
                    "PGRST_DB_PRE_REQUEST": "public.require_live_auth_session",
                    "PGRST_DB_POOL": "4"})
        self._start("postgrestExecutable", env, "postgrest")
        self._wait_ready("rest")

    def close(self):
        if self._close_started:
            if self._close_error is not None:
                raise self._close_error
            return
        self._close_started = True
        errors = []
        for owner in reversed(self.children):
            child = owner["process"]
            try:
                if child.poll() is None:
                    child.terminate()
                child.wait(timeout=5)
                _require(_birth(child.pid) != owner["birth"], "original_native_child_not_retired")
            except BaseException as error:
                errors.append(error)
        # Even a native stop failure must attempt the original DB close. The
        # outer scoped resource controller retains/kills/joins unknown children.
        original_keep = self.keep
        if errors:
            self.keep = True  # Never unlink private logs/state while a native owner is unknown.
        try:
            super().close()
        except BaseException as error:
            errors.append(error)
        finally:
            self.keep = original_keep
        for path, digest in self._artifact_hashes.items():
            try:
                _require(hashlib.sha256(Path(path).read_bytes()).hexdigest() == digest,
                         "native_prerequisite_changed_after_run")
            except BaseException as error:
                errors.append(error)
        if self._artifact_layout is not None:
            try:
                _require(self._layout() == self._artifact_layout,
                         "native_artifact_complete_layout_changed_after_run")
            except BaseException as error:
                errors.append(error)
        self.secrets.clear()
        if errors:
            self._close_error = FixtureFailure("native_fixture_close_or_pin_failure")
            primary = sys.exception()
            if primary is not None and primary not in errors:
                errors.insert(0, primary)
            raise self._close_error from BaseExceptionGroup("retained_native_cleanup_errors", errors)
