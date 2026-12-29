#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Prove the pending-reset RPC and agent-run policy reversals on PostgreSQL 16."""

import argparse
from pathlib import Path

from audit_sync_owner_admission_test import OwnerFixture
from postgres_migration_fixture import PostgresMigrationFixture


SUPABASE = Path(__file__).resolve().parents[2] / "supabase"
PENDING = "20261122120000_sync_pending_reset_status"
RUNS = "20261122120500_sync_agent_runs_active_profile"
FINISH = "20261122121000_sync_reset_finish_format"
PROBE = "SELECT public.get_own_sync_pending_reset_status('{}'::json);"

FUNCTIONS = """
    p.pronamespace = 'public'::regnamespace
    AND p.proname IN ('get_own_sync_pending_reset_status',
                      'get_sync_reset_finish_format',
                      'initialize_own_sync_encryption_v2')
"""
CATALOG_QUERIES = {
    "function definitions, owners, settings, comments and ACL": f"""
        SELECT jsonb_build_array(
            p.proname, pg_get_function_identity_arguments(p.oid),
            pg_get_functiondef(p.oid), pg_get_userbyid(p.proowner),
            p.proconfig, obj_description(p.oid, 'pg_proc'),
            (SELECT jsonb_agg(to_jsonb(entry) ORDER BY
                              grantor, grantee, privilege_type, is_grantable)
             FROM aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) AS entry)
        )
        FROM pg_proc AS p
        WHERE {FUNCTIONS}
        ORDER BY p.proname, pg_get_function_identity_arguments(p.oid);
    """,
    "routine grants": f"""
        SELECT jsonb_build_array(
            p.proname, pg_get_function_identity_arguments(p.oid),
            g.grantor, g.grantee, g.privilege_type, g.is_grantable
        )
        FROM pg_proc AS p
        JOIN information_schema.role_routine_grants AS g
          ON g.specific_schema = 'public'
         AND g.specific_name = p.proname::text || '_' || p.oid::text
        WHERE {FUNCTIONS}
        ORDER BY 1;
    """,
    "agent-run policies and comments": """
        SELECT jsonb_build_array(to_jsonb(policy), obj_description(p.oid, 'pg_policy'))
        FROM pg_policies AS policy
        JOIN pg_policy AS p
          ON p.polrelid = 'public.sync_agent_runs'::regclass AND p.polname = policy.policyname
        WHERE policy.schemaname = 'public' AND policy.tablename = 'sync_agent_runs'
        ORDER BY policy.policyname;
    """,
    "agent-run table ACL and comment": """
        SELECT jsonb_build_array(relacl, obj_description(oid, 'pg_class'))
        FROM pg_class WHERE oid = 'public.sync_agent_runs'::regclass;
    """,
    "finish trigger and comment": """
        SELECT jsonb_build_array(pg_get_triggerdef(oid), obj_description(oid, 'pg_trigger'))
        FROM pg_trigger WHERE tgrelid = 'public.user_sync_profiles'::regclass
          AND tgname = 'clear_sync_ciphertext_epoch_on_tombstone_insert';
    """,
}


def catalog(fixture):
    return {section: fixture.run(sql)[0] for section, sql in CATALOG_QUERIES.items()}


def assert_catalog(fixture, expected, stage):
    actual = catalog(fixture)
    for section in expected:
        assert actual[section] == expected[section], f"{stage}: changed {section}"


def apply(fixture, name):
    fixture.run((SUPABASE / "migrations" / f"{name}.sql").read_text())


def rollback(fixture, name):
    fixture.run((SUPABASE / "rollbacks" / f"{name}.rollback.sql").read_text())


def probe(fixture, auth, sql):
    # Use the same starting rows for all policy versions.
    out, diagnostics = fixture.run(
        "BEGIN;\n" + auth + "\n\\set ON_ERROR_STOP off\n"
        + sql + "\n\\echo :SQLSTATE\nROLLBACK;"
    )
    *rows, state = out.splitlines()
    return rows, state, diagnostics


def assert_rpc_absent(fixture, auth):
    rows, state, _ = probe(fixture, auth, PROBE)
    assert (rows, state) == ([], "42883"), f"pending reset RPC still callable: {state}"


def pending_round_trip(fixture, auth):
    before = catalog(fixture)
    assert_rpc_absent(fixture, auth)
    apply(fixture, PENDING)
    first = catalog(fixture)
    assert fixture.run(auth + PROBE) == ("no_match", "")
    assert first != before

    rollback(fixture, PENDING)
    assert_rpc_absent(fixture, auth)
    assert_catalog(fixture, before, "pending reset rollback")

    apply(fixture, PENDING)
    assert_catalog(fixture, first, "pending reset forward again")
    print("PASS pending reset catalog round trip and authenticated 42883 after rollback")
    return before


def insert_run(user, sync_id):
    return (
        "INSERT INTO public.sync_agent_runs(user_id,sync_id,encrypted_data,nonce) "
        f"VALUES('{user}','{sync_id}','opaque','nonce') RETURNING sync_id;"
    )


def seed_pending_run(fixture, user, auth):
    # Seed the same guarded tombstone used by reset, with no live capability.
    fixture.run(f"""
        BEGIN;
        SET LOCAL unboundchat.sync_encryption_transition = 'wipe';
        INSERT INTO public.sync_encryption_reset_guards(user_id, reset_generation, nonce_hash)
        VALUES ('{user}', 1, decode(repeat('00', 32), 'hex'));
        INSERT INTO public.user_sync_profiles(id, encryption_salt, is_deleted, reset_generation, sync_version)
        VALUES ('{user}', 'DELETED', true, 1, 0);
        COMMIT;
    """)
    assert fixture.run(auth + """
        SELECT current_user = 'authenticated', public.can_user_sync(auth.uid()),
            public.is_sync_profile_active(auth.uid()),
            public.is_sync_read_format_compatible(auth.uid());
    """)[0] == "t|t|f|t", "pending writer must be entitled, inactive and read-compatible"
    assert fixture.run(auth + insert_run(user, "existing")) == ("existing", "")


def assert_run_writes(fixture, user, auth, *, allowed, stage):
    rows, state, diagnostics = probe(fixture, auth, insert_run(user, "candidate"))
    if allowed:
        assert (rows, state, diagnostics) == (["candidate"], "00000", ""), (
            f"{stage}: INSERT expected one row and 00000, got {len(rows)} rows and {state}"
        )
    else:
        assert (rows, state) == ([], "42501") and "row-level security policy" in diagnostics, (
            f"{stage}: INSERT expected RLS 42501, got {len(rows)} rows and {state}"
        )

    rows, state, diagnostics = probe(fixture, auth, """
        UPDATE public.sync_agent_runs SET encrypted_data = 'changed', base_revision = revision
        WHERE sync_id = 'existing' RETURNING encrypted_data;
    """)
    expected = ["changed"] if allowed else []
    assert (rows, state, diagnostics) == (expected, "00000", ""), (
        f"{stage}: UPDATE expected {len(expected)} rows and 00000, got {len(rows)} rows and {state}"
    )


def run_policy_round_trip(fixture, user, auth):
    seed_pending_run(fixture, user, auth)
    before = catalog(fixture)
    assert_run_writes(fixture, user, auth, allowed=True, stage="before companion")

    apply(fixture, RUNS)
    first = catalog(fixture)
    assert_run_writes(fixture, user, auth, allowed=False, stage="after companion")
    assert first != before

    rollback(fixture, RUNS)
    assert_run_writes(fixture, user, auth, allowed=True, stage="after companion rollback")
    assert_catalog(fixture, before, "agent-run rollback")

    apply(fixture, RUNS)
    assert_catalog(fixture, first, "agent-run forward again")
    print("PASS agent-run catalog round trip; pending writer admission restored for INSERT and UPDATE")
    return before


def rollback_order(fixture, user, auth, baseline, before_companion):
    rollback(fixture, RUNS)
    assert_catalog(fixture, before_companion, "companion first without finish")
    rollback(fixture, PENDING)
    assert_catalog(fixture, baseline, "pending reset second without finish")

    for name in (PENDING, RUNS, FINISH):
        apply(fixture, name)
    with_finish = catalog(fixture)

    # Test each rollback independently while the finish migration stays applied.
    rollback(fixture, PENDING)
    assert_rpc_absent(fixture, auth)
    assert fixture.run(auth + "SELECT public.get_sync_reset_finish_format();") == ("3", "")
    apply(fixture, PENDING)
    assert_catalog(fixture, with_finish, "pending reset reapply with finish")

    rollback(fixture, RUNS)
    assert_run_writes(fixture, user, auth, allowed=True, stage="companion rollback with finish")
    assert fixture.run(auth + "SELECT public.get_sync_reset_finish_format();") == ("3", "")
    apply(fixture, RUNS)
    assert_catalog(fixture, with_finish, "agent-run reapply with finish")

    # The finish rollback already restores the pre-companion write policies.
    rollback(fixture, FINISH)
    assert_catalog(fixture, before_companion, "finish rolled back first")
    rollback(fixture, RUNS)
    assert_catalog(fixture, before_companion, "companion rolled back second")
    rollback(fixture, PENDING)
    assert_catalog(fixture, baseline, "pending reset rolled back third")
    assert_rpc_absent(fixture, auth)
    print("PASS reverse order with and without finish; neither rollback requires removing finish")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pg-bin", required=True)
    parser.add_argument("--psql", required=True)
    args = parser.parse_args()
    # Apply the complete predecessor chain, then apply the three checked files
    # explicitly so each committed state can be observed.
    excluded = {
        path.name for path in (SUPABASE / "migrations").glob("*.sql")
        if path.name >= f"{PENDING}.sql"
    }
    with PostgresMigrationFixture(args.pg_bin, args.psql, exclude_migrations=excluded) as fixture:
        user, _, auth = OwnerFixture(fixture).seed(initialize=False)
        baseline = pending_round_trip(fixture, auth)
        before_companion = run_policy_round_trip(fixture, user, auth)
        rollback_order(fixture, user, auth, baseline, before_companion)


if __name__ == "__main__":
    main()
