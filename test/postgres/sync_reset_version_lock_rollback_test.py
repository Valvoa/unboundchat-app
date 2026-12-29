#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Verify real PostgreSQL rollback restores the reset API and routine definitions."""

import argparse
import contextlib
import io

from audit_sync_owner_admission_test import OwnerFixture
from postgres_migration_fixture import PostgresMigrationFixture
from sync_reset_version_lock_test import (
    CONFIG, MIGRATION, MIGRATIONS, RESET_CALLS, UPDATE_REQUIRED,
    assert_error, invoke, seed,
)

ORDINARY_CLEANUP = (
    "claim_sync_blob_cleanup_jobs", "record_sync_blob_cleanup_attempt",
    "record_sync_blob_cleanup_attempts", "reconcile_sync_blob_settlements",
    "dispatch_sync_blob_cleanup",
)

ROUTINES = (
    "wipe_own_sync_data", "wipe_own_sync_data_v2", "erase_own_sync_data",
    "claim_own_retired_sync_blob_cleanup", "initialize_own_sync_encryption",
    "initialize_own_sync_encryption_v2", "require_live_auth_session",
    *ORDINARY_CLEANUP,
)


class PlatformDefaultsFixture(PostgresMigrationFixture):
    def _bootstrap_platform(self):
        super()._bootstrap_platform()
        self.run("ALTER DEFAULT PRIVILEGES IN SCHEMA public "
                 "GRANT EXECUTE ON FUNCTIONS TO service_role;")


def catalog(fixture, routines=ROUTINES):
    names = ",".join(f"'{name}'" for name in routines)
    return fixture.run(f"""
        SELECT n.nspname, p.oid, pg_get_functiondef(p.oid), p.proowner, p.proacl
        FROM pg_proc p JOIN pg_namespace n ON p.pronamespace=n.oid
        WHERE n.nspname IN ('private','public') AND p.proname IN ({names})
        ORDER BY p.oid;
    """)[0]


def regression(fixture):
    assert fixture.run(
        "SELECT has_function_privilege('service_role','public.wipe_own_sync_data(text)','EXECUTE');"
    )[0] == "t"
    previous = catalog(fixture)
    cleanup = catalog(fixture, ORDINARY_CLEANUP)
    fixture.run("UPDATE cron.job SET command = E'  SELECT public.dispatch_sync_blob_cleanup();  ' "
                "WHERE jobname='unboundchat-sync-blob-cleanup-v1';")
    job = ("SELECT schedule,encode(convert_to(command,'UTF8'),'hex'),active "
           "FROM cron.job WHERE jobname='unboundchat-sync-blob-cleanup-v1';")
    previous_job = fixture.run(job)[0]
    owner = OwnerFixture(fixture)
    _, _, auth = seed(owner)
    wipe = invoke("wipe_own_sync_data_v2", RESET_CALLS["wipe_own_sync_data_v2"])
    fixture.run((MIGRATIONS / MIGRATION).read_text())
    assert_error(fixture, auth + wipe, UPDATE_REQUIRED)
    assert fixture.run(job)[0] == previous_job, "forward changed the ordinary cron command bytes"
    assert catalog(fixture, ORDINARY_CLEANUP) == cleanup
    for routine in ORDINARY_CLEANUP[:3]:
        observed = fixture.run(
            "BEGIN;SET LOCAL ROLE service_role;SET LOCAL request.jwt.claim.role='service_role';"
            f"SET LOCAL request.path='/rpc/{routine}';"
            "SET LOCAL lock_timeout='325ms';SET LOCAL statement_timeout='2s';"
            "SELECT public.require_live_auth_session();"
            "SELECT current_setting('lock_timeout'),current_setting('statement_timeout');ROLLBACK;"
        )[0]
        assert observed == "325ms|2s", (routine, observed)

    rollback = MIGRATIONS.parent / "rollbacks" / MIGRATION.replace(".sql", ".rollback.sql")
    fixture.run(rollback.read_text())
    assert catalog(fixture) == previous, "rollback did not restore the original OIDs, bodies and ACLs"
    assert fixture.run(job)[0] == previous_job
    assert fixture.run(f"SELECT to_regclass('{CONFIG}') IS NULL;")[0] == "t"
    assert fixture.run(auth + wipe)[0] != ""

    fixture.run((MIGRATIONS / MIGRATION).read_text())
    assert_error(fixture, auth + wipe, UPDATE_REQUIRED)
    print("PASS forward, rollback and reapply preserve original routines and restore default closed")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pg-bin", required=True)
    parser.add_argument("--psql", required=True)
    args = parser.parse_args()
    with contextlib.redirect_stdout(io.StringIO()):
        exclude = [path.name for path in MIGRATIONS.glob("*.sql") if path.name >= MIGRATION]
        fixture = PlatformDefaultsFixture(
            args.pg_bin, args.psql, exclude_migrations=exclude,
        ).__enter__()
    try:
        regression(fixture)
    finally:
        fixture.close()


if __name__ == "__main__":
    main()
