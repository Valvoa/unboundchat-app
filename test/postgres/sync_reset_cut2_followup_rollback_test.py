#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Verify forward, rollback and reapply restore the reset finish RPC catalog."""

import argparse
import contextlib
import io

from postgres_migration_fixture import PostgresMigrationFixture
from sync_reset_version_lock_test import MIGRATIONS

FINISH = "20261124110500_sync_reset_finish_build_gate.sql"

CATALOG = """
SELECT jsonb_build_array('policy', to_jsonb(p)) FROM pg_policies p
WHERE schemaname = 'public' AND tablename = 'user_sync_profiles' ORDER BY policyname;
SELECT jsonb_build_array('table', relowner, relacl, relrowsecurity, relforcerowsecurity)
FROM pg_class WHERE oid = 'public.user_sync_profiles'::regclass;
SELECT jsonb_build_array('column', attname, attacl) FROM pg_attribute
WHERE attrelid = 'public.user_sync_profiles'::regclass AND attnum > 0 ORDER BY attnum;
SELECT jsonb_build_array('function', n.nspname, p.proname,
                         p.oid, p.proowner, p.proacl,
                         pg_get_functiondef(p.oid))
FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname IN ('private','public') AND p.proname IN (
  'sync_reset_build_allowed',
  'initialize_own_sync_encryption_v2', 'initialize_sync_encryption_v2_for_request'
) ORDER BY n.nspname, p.proname;
"""


def check(fixture, migration):
    forward = MIGRATIONS / migration
    reverse = MIGRATIONS.parent / "rollbacks" / migration.replace(".sql", ".rollback.sql")
    before = fixture.run(CATALOG)[0]
    fixture.run(forward.read_text())
    after = fixture.run(CATALOG)[0]
    assert after != before, f"{migration} did not change the catalog"
    fixture.run(reverse.read_text())
    assert fixture.run(CATALOG)[0] == before, f"{migration} rollback changed the catalog"
    fixture.run(forward.read_text())
    assert fixture.run(CATALOG)[0] == after, f"{migration} reapply produced a different catalog"
    print(f"PASS exact catalog rollback and reapply for {migration}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pg-bin", required=True)
    parser.add_argument("--psql", required=True)
    args = parser.parse_args()
    later = tuple(path.name for path in MIGRATIONS.glob("*.sql") if path.name > FINISH)
    with contextlib.redirect_stdout(io.StringIO()):
        fixture = PostgresMigrationFixture(args.pg_bin, args.psql,
                                           exclude_migrations=(FINISH, *later)).__enter__()
    try:
        check(fixture, FINISH)
    finally:
        fixture.close()


if __name__ == "__main__":
    main()
