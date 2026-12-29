# SPDX-License-Identifier: MIT
"""PG16 dispatcher credential-header regression, using the bounded gate runner.

Run: PYTHONDONTWRITEBYTECODE=1 python3 supabase/tests/sync_blob_cleanup_keys_postgres_test.py
No hosted migration is applied. All secrets and network interfaces are synthetic.
"""
import argparse
import contextlib
import io
import os
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test/postgres"))
sys.path.insert(0, str(ROOT / "tool/ci"))
from postgres_migration_fixture import PostgresMigrationFixture
from run_postgres_tests import pg16_tools, run_suite

MIGRATION = "20261115203014_sync_blob_cleanup_api_key.sql"


def qualify(fixture):
    def run(sql, expected=0):
        return fixture.run(sql, expected)[0]

    run("""CREATE SCHEMA IF NOT EXISTS vault;
      CREATE TABLE vault.decrypted_secrets(name text, decrypted_secret text);
      CREATE TABLE net.fake_requests(id bigint GENERATED ALWAYS AS IDENTITY, headers jsonb);
      CREATE OR REPLACE FUNCTION net.http_post(url text, body jsonb DEFAULT '{}'::jsonb,
        params jsonb DEFAULT '{}'::jsonb, headers jsonb DEFAULT '{}'::jsonb,
        timeout_milliseconds integer DEFAULT 1000)
      RETURNS bigint LANGUAGE sql AS $$
        INSERT INTO net.fake_requests(headers) VALUES (headers) RETURNING id
      $$;
      UPDATE private.sync_blob_cleanup_configuration SET
        worker_url='https://edge.test/functions/v1/sync-blob-storage/maintenance',
        authorization_secret_name='fake_cleanup_credential' WHERE id=1;
      INSERT INTO vault.decrypted_secrets VALUES
        ('fake_cleanup_credential','Bearer FAKE_LEGACY_SERVICE_ROLE');""")
    # The previous version remains usable before the new migration is applied.
    assert run("SELECT public.dispatch_sync_blob_cleanup();") == "dispatched"
    assert run("SELECT headers->>'Authorization'='Bearer FAKE_LEGACY_SERVICE_ROLE' FROM net.fake_requests ORDER BY id DESC LIMIT 1;") == "t"
    run((ROOT / "supabase/migrations" / MIGRATION).read_text())
    assert run("SELECT public.dispatch_sync_blob_cleanup();") == "dispatched"
    assert run("SELECT headers->>'Authorization'='Bearer FAKE_LEGACY_SERVICE_ROLE' AND NOT headers ? 'apikey' FROM net.fake_requests ORDER BY id DESC LIMIT 1;") == "t"
    run("UPDATE vault.decrypted_secrets SET decrypted_secret='sb_secret_FAKE_CRON';")
    assert run("SELECT public.dispatch_sync_blob_cleanup();") == "dispatched"
    assert run("SELECT headers->>'apikey'='sb_secret_FAKE_CRON' AND NOT headers ? 'Authorization' FROM net.fake_requests ORDER BY id DESC LIMIT 1;") == "t"
    assert run("SELECT last_request_id=(SELECT max(id) FROM net.fake_requests) AND last_status='dispatched' AND authorization_secret_name='fake_cleanup_credential' FROM private.sync_blob_cleanup_configuration;") == "t"
    for role in ("anon", "authenticated", "service_role"):
        assert run(f"SELECT has_function_privilege('{role}','public.dispatch_sync_blob_cleanup()','EXECUTE');") == "f"
        for rpc in ("claim_sync_blob_cleanup_jobs",):
            _, error = fixture.run(f"SET request.jwt.claim.role='{role}'; SET ROLE {role}; SELECT public.{rpc}(100);", 0 if role == "service_role" else 3)
            if role != "service_role":
                assert "42501" in error
    run("DELETE FROM vault.decrypted_secrets;")
    assert run("SELECT public.dispatch_sync_blob_cleanup();") == "missing_authorization"
    assert run("SELECT count(*) FROM net.fake_requests;") == "3"
    run("UPDATE private.sync_blob_cleanup_configuration SET worker_url='';")
    assert run("SELECT public.dispatch_sync_blob_cleanup();") == "unconfigured"
    assert run("SELECT count(*) FROM net.fake_requests;") == "3"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pg-bin")
    parser.add_argument("--psql")
    args = parser.parse_args()
    if not args.pg_bin:
        tools = pg16_tools(os.environ)
        if tools is None:
            print("PostgreSQL gate: FAIL (reason=pg16_tools_unavailable)")
            return 1
        return run_suite(ROOT, tools, os.environ, sys.stdout,
                         tests=("../../supabase/tests/sync_blob_cleanup_keys_postgres_test.py",))
    with contextlib.redirect_stdout(io.StringIO()):
        with PostgresMigrationFixture(args.pg_bin, args.psql,
                                      exclude_migrations=(MIGRATION,)) as fixture:
            qualify(fixture)
    print("PostgreSQL cleanup keys: PASS (legacy/new headers, Vault reference, request identity, role gates, missing credential)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
