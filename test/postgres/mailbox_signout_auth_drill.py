#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Exercise Mailbox admission with native local GoTrue and PostgreSQL."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import subprocess
from threading import Thread
import time
import uuid

from cloud_ssh_authenticated_deletion_test import create_account, expect, live, login
from supabase_auth_migration_fixture import SupabaseAuthMigrationFixture, _require
from sync_reset_finish_format_test import RACE_BARRIER, hold_race_barrier


def logout(db, token, scope):
    return db.request("auth", "POST", "/logout?scope=" + scope, token)


def await_lock(db, role):
    stop = time.monotonic() + 4
    while time.monotonic() < stop:
        value, _ = db.run(
            "SELECT EXISTS(SELECT 1 FROM pg_stat_activity "
            f"WHERE usename='{role}' AND cardinality(pg_blocking_pids(pid)) > 0);"
        )
        if value == "t":
            return
        time.sleep(0.025)
    raise AssertionError(f"request did not reach transaction boundary for {role}")


def verify_ordering(db, service):
    db.run(f"""
      CREATE FUNCTION private.hold_fixture_mailbox() RETURNS trigger
      LANGUAGE plpgsql AS $$ BEGIN
        PERFORM pg_advisory_xact_lock({RACE_BARRIER}); RETURN NULL;
      END $$;
    """)
    for operation in ("register", "issue"):
        for auth_first in (False, True):
            account, email = create_account(db, service)
            token, actor = login(db, email)
            peer, _ = login(db, email)
            live(db, peer, account)
            session = str(uuid.UUID(actor["session_id"]))
            binding = "gw-" + uuid.uuid4().hex
            endpoint, signer = uuid.uuid4().hex, uuid.uuid4().hex * 2
            register = ("SELECT public.register_mailbox_account_admission("
                        f"'{binding}','{endpoint}','{signer}','{signer}',true,"
                        f"'{account}','{session}');")
            issue = ("SELECT public.check_mailbox_auth_admission("
                     f"'{binding}',ARRAY['{endpoint}'],NULL,NULL);")
            if operation == "issue":
                _require(db.run(register)[0] == "t", "issuance_pin_failed")
            if auth_first:
                db.run("CREATE TRIGGER zz_hold_fixture_auth AFTER DELETE ON auth.sessions "
                       f"FOR EACH ROW WHEN (OLD.id = '{session}') "
                       "EXECUTE FUNCTION private.hold_fixture_mailbox();")
            sql = register if operation == "register" else issue
            if not auth_first:
                # Take the advisory barrier only after production admission
                # has locked and checked its real Auth evidence.
                sql = ("BEGIN; " + sql +
                       f" DO $$ BEGIN PERFORM pg_advisory_xact_lock({RACE_BARRIER}); END $$; COMMIT;")
            try:
                with ThreadPoolExecutor(max_workers=2) as pool:
                    with hold_race_barrier(db):
                        if auth_first:
                            departure = pool.submit(logout, db, token, "global")
                            await_lock(db, "supabase_auth_admin")
                            admission = pool.submit(db.run, sql)
                            await_lock(db, "synthetic_owner")
                        else:
                            admission = pool.submit(db.run, sql)
                            await_lock(db, "synthetic_owner")
                            departure = pool.submit(logout, db, token, "global")
                            await_lock(db, "supabase_auth_admin")
                    _require(admission.result()[0] == ("f" if auth_first else "t"),
                             "wrong_admission_commit_order")
                    expect(departure.result(), {200, 204})
                expect(logout(db, token, "local"), {200, 204, 401, 403})
                _require(db.run(register)[0] == "f" and db.run(issue)[0] == "f",
                         "departed_session_kept_admission")
            finally:
                if auth_first:
                    db.run("DROP TRIGGER zz_hold_fixture_auth ON auth.sessions;")


class AuthBridge:
    """Loopback fixture adapter for service-role and native Auth requests."""
    def __init__(self, db, service):
        self.db = db
        self.service = service
        self.run = None
        self.tokens = []
        self.dropped = None
        self.retried = False

    def request(self, method, path, authorization, body):
        token = authorization[7:] if authorization.startswith("Bearer ") else None
        if path in {"/control/begin-global", "/control/begin-root"}:
            account, email = create_account(self.db, self.service)
            root, root_actor = login(self.db, email)
            peer, peer_actor = login(self.db, email)
            _require(root_actor["session_id"] != peer_actor["session_id"], "expected_distinct_sessions")
            for name, bearer in (("root", root), ("peer", peer)):
                live(self.db, bearer, account)
                expect(self.db.request("rest", "POST", "/rpc/register_own_device_session", bearer,
                                       {"p_device_id": "mailbox-drill-" + name,
                                        "p_device_name": "Synthetic", "p_platform": "unknown"}), {200, 204})
            self.run = {"account": account, "root": {"token": root, "session": root_actor["session_id"]},
                        "peer": {"token": peer, "session": peer_actor["session_id"]}}
            self.tokens.extend((root, peer))
            self.dropped = None
            self.retried = False
            return 200, self.run
        if path == "/control/global-then-local":
            _require(self.retried, "registration_retry_not_observed")
            root = self.run["root"]["token"]
            expect(logout(self.db, root, "global"), {200, 204})
            expect(logout(self.db, root, "local"), {200, 204, 401, 403})
            return 200, True
        if path == "/control/revoke-root":
            _require(self.retried, "registration_retry_not_observed")
            _require(expect(self.db.request("rest", "POST", "/rpc/sign_out_own_device",
                                            self.run["peer"]["token"],
                                            {"p_device_id": "mailbox-drill-root"}), {200}) is True,
                     "native_device_revoke_failed")
            return 200, True
        if path == "/auth/v1/user":
            return self.db.request("auth", method, "/user", token)
        if path == "/rest/v1/rpc/is_own_auth_session_live":
            return self.db.request("rest", method, "/rpc/is_own_auth_session_live", token, body)
        if path == "/rest/v1/rpc/check_mailbox_auth_admission":
            return self.db.request("rest", method, "/rpc/check_mailbox_auth_admission", self.service, body)
        if path == "/rest/v1/rpc/register_mailbox_account_admission":
            result = self.db.request("rest", method, "/rpc/register_mailbox_account_admission", self.service, body)
            if not body["p_is_root"] and result == (200, True):
                if self.dropped is None:
                    self.dropped = body
                    return 503, None
                _require(body == self.dropped, "changed_registration_retry_tuple")
                self.retried = True
            return result
        return 404, None


def verify_relay(db, service):
    bridge = AuthBridge(db, service)

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass  # The case only emits categorical process status.

        def do_GET(self):
            self.serve()

        def do_POST(self):
            self.serve()

        def serve(self):
            try:
                size = int(self.headers.get("Content-Length", "0"))
                _require(0 <= size <= 8192, "bridge_body_limit")
                body = json.loads(self.rfile.read(size)) if size else None
                status, result = bridge.request(self.command, self.path,
                                                self.headers.get("Authorization", ""), body)
            except Exception:
                status, result = 500, None
            payload = json.dumps(result).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)

    relay = Path(__file__).resolve().parents[2] / "relay"
    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        worker = Thread(target=server.serve_forever)
        worker.start()
        try:
            env = dict(os.environ, UNBOUND_MAILBOX_AUTH_FIXTURE_PORT=str(server.server_port),
                       UNBOUND_RELAY_VITE_CACHE=str(db.root / "vite-cache"))
            # The worker process only needs the loopback binding. Keep native
            # fixture credentials out of subprocess environment and arguments.
            for name in ("JWT_SECRET", "DB_PASSWORD", "USER_PASSWORD"):
                env.pop("CLOUD_AUTH_FIXTURE_" + name, None)
            entry = relay / "node_modules/vitest/vitest.mjs"
            _require(entry.is_file(), "missing_local_relay_vitest")
            result = subprocess.run(
                ["node", str(entry), "run", "--config", "vitest.mailbox-auth.config.ts"],
                cwd=relay, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                timeout=70, check=False,
            )
            _require(not any(secret.encode() in result.stdout for secret in bridge.tokens),
                     "bearer_found_in_relay_drill_output")
            _require(result.returncode == 0, "relay_native_auth_drill_failed")
        finally:
            server.shutdown()
            worker.join()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pg-bin", type=Path, required=True)
    parser.add_argument("--psql", default="psql")
    parser.add_argument("--prerequisite-manifest", type=Path, required=True)
    args = parser.parse_args()
    with SupabaseAuthMigrationFixture(args.pg_bin, args.psql, args.prerequisite_manifest) as db:
        service = db._service_token()
        verify_relay(db, service)
        verify_ordering(db, service)
    print("PASS native Mailbox sign-out, root-only revoke and admission ordering")
