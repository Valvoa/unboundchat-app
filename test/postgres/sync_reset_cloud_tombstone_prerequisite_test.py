#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Apply the 1.5.249 sync chain where the Cloud batch comes later.

The ledger of this test stops at 20261122120500, without the four Cloud files.
20261124100000 reads public.cloud_account_tombstones when it is
created, so the prerequisite must create that table first; the Cloud batch
must still apply on top of it later. A from-scratch build keeps its own shape.
"""

import argparse
import contextlib
import io
from pathlib import Path

from audit_sync_owner_admission_test import OwnerFixture
from postgres_migration_fixture import PostgresMigrationFixture


MIGRATIONS = Path(__file__).resolve().parents[2] / "supabase" / "migrations"
LEDGER_HEAD = "20261122120500"
PREREQUISITE = "20261124095900_sync_reset_cloud_tombstone_prerequisite.sql"
CHAIN = (
    "20261122121000_sync_reset_finish_format.sql",
    "20261124100000_sync_reset_version_lock_and_deletion_order.sql",
    "20261124110500_sync_reset_finish_build_gate.sql",
    "20261125090000_sync_guard_provenance.sql",
    "20261204063000_sync_identity_expected_owner.sql",
)
CLOUD = (
    "20261023120000_cloud_service_grants.sql",
    "20261101000000_cloud_account_authority.sql",
    "20261109120000_cloud_refund_observation.sql",
    "20261109120200_cloud_outbox_retention.sql",
)
SALT = "AAAAAAAAAAAAAAAAAAAAAA=="
NONCE = "AAAAAAAAAAAAAAAA"
TABLE = "public.cloud_account_tombstones"
# Columns, row security, policies and API grants: the Cloud migration's shape.
SHAPE = f"""
SELECT string_agg(attname || ' ' || format_type(atttypid, atttypmod) || ' ' ||
         attnotnull || ' ' || coalesce(pg_get_expr(adbin, adrelid), '-'), ', ' ORDER BY attnum)
  FROM pg_attribute LEFT JOIN pg_attrdef ON adrelid = attrelid AND adnum = attnum
 WHERE attrelid = '{TABLE}'::regclass AND attnum > 0 AND NOT attisdropped
UNION ALL SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conrelid = '{TABLE}'::regclass
UNION ALL SELECT relrowsecurity::text FROM pg_class WHERE oid = '{TABLE}'::regclass
UNION ALL SELECT count(*)::text FROM pg_policy WHERE polrelid = '{TABLE}'::regclass
UNION ALL SELECT count(*)::text FROM unnest(ARRAY['anon','authenticated','service_role']) r
 WHERE has_table_privilege(r, '{TABLE}', 'SELECT,INSERT,UPDATE,DELETE');
"""
EXPECTED_SHAPE = "\n".join((
    "account_id uuid true -, retired_at timestamp with time zone true now()",
    "PRIMARY KEY (account_id)",
    "true",
    "0",
    "0",
))


def production_shaped(name):
    version = name.split("_", 1)[0]
    return name in CLOUD or version > LEDGER_HEAD


def apply(fixture, name, expected=0):
    return fixture.run((MIGRATIONS / name).read_text(), expected)


def assert_shape(fixture):
    assert fixture.run(SHAPE)[0] == EXPECTED_SHAPE, fixture.run(SHAPE)[0]


def assert_both_clients_initialize(fixture):
    owner = OwnerFixture(fixture)
    # 1.5.248 sends salt, verifier and nonce to the legacy initializer.
    user, _, auth = owner.seed(initialize=False)
    assert fixture.run(
        auth + f"SELECT * FROM public.initialize_own_sync_encryption('{SALT}','{SALT}','{NONCE}');"
    )[0] == f"{SALT}|f|0"
    # 1.5.249 names the expected owner and generation.
    user, _, auth = owner.seed(initialize=False)
    assert fixture.run(
        auth + f"SELECT * FROM public.initialize_own_sync_encryption_v3("
        f"'{user}',0,'{SALT}','{SALT}','{NONCE}');"
    )[0] == f"{SALT}|f|0"


def production_chain(pg_bin, psql):
    held = sorted(path.name for path in MIGRATIONS.glob("*.sql") if production_shaped(path.name))
    with contextlib.redirect_stdout(io.StringIO()):
        fixture = PostgresMigrationFixture(pg_bin, psql, exclude_migrations=held).__enter__()
    try:
        assert fixture.run(f"SELECT to_regclass('{TABLE}') IS NULL;")[0] == "t"
        # Without the prerequisite the chain stops at its second file, whole.
        apply(fixture, CHAIN[0])
        _, error = apply(fixture, CHAIN[1], expected=3)
        assert '42P01: relation "public.cloud_account_tombstones" does not exist' in error, error
        assert fixture.run(
            "SELECT to_regprocedure('private.sync_reset_deletion_admitted(uuid)') IS NULL;"
        )[0] == "t"

        apply(fixture, PREREQUISITE)
        assert_shape(fixture)
        for name in CHAIN[1:]:
            apply(fixture, name)
        assert_both_clients_initialize(fixture)

        # The held Cloud batch still applies later, over the existing table.
        for name in CLOUD:
            apply(fixture, name)
        assert_shape(fixture)
    finally:
        fixture.close()


def from_scratch(pg_bin, psql):
    with contextlib.redirect_stdout(io.StringIO()):
        fixture = PostgresMigrationFixture(pg_bin, psql).__enter__()
    try:
        assert_shape(fixture)
        apply(fixture, PREREQUISITE)
        assert_shape(fixture)
    finally:
        fixture.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pg-bin", required=True)
    parser.add_argument("--psql", required=True)
    args = parser.parse_args()
    production_chain(args.pg_bin, args.psql)
    print("PASS production-shaped chain: prerequisite, five files, 1.5.248 and 1.5.249 set-up, Cloud batch later")
    from_scratch(args.pg_bin, args.psql)
    print("PASS from-scratch chain keeps the Cloud table shape; prerequisite is a no-op")


if __name__ == "__main__":
    main()
