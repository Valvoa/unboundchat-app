#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Prove the sync crypto DELETE gate rollback and ledger refusals on PostgreSQL 16."""

import argparse
import json
from pathlib import Path

from postgres_migration_fixture import PostgresMigrationFixture


SUPABASE = Path(__file__).resolve().parents[2] / "supabase"
VERSION = "20260927120000"
NAME = "sync_crypto_delete_gate"
MIGRATION = f"{VERSION}_{NAME}.sql"
TARGET_ROW = (VERSION, NAME)
MISMATCHED_ROW = (VERSION, "synthetic_mismatched_name")
# Keep a same-name row at another version and a row from later history.
UNRELATED_ROWS = (
    ("20000101000000", NAME),
    ("20990101000000", "synthetic_unrelated_migration"),
)
REFUSAL = (
    f"ERROR:  P0001: Rollback refused: migration {VERSION} ({NAME}) "
    "is missing or mismatched in the ledger"
)
WRITE_FORMAT = "public.is_sync_write_format_compatible("
TARGET_POLICIES = (
    ("public", "sync_agent_memories", "Users can delete own agent_memories"),
    ("public", "sync_agent_runs", "Users can delete own agent runs"),
    ("public", "sync_attachments", "Users can delete own attachments"),
    ("public", "sync_conversations", "Users can delete own conversations"),
    ("public", "sync_folders", "Users can delete own folders"),
    ("public", "sync_messages", "Users can delete own messages"),
    ("public", "sync_tool_data", "Users can delete own tool_data"),
    ("storage", "objects", "Users can delete own sync attachments"),
)


def record_migration(fixture, row):
    version, name = row
    fixture.run(f"""
        INSERT INTO supabase_migrations.schema_migrations (version, name)
        VALUES ('{version}', '{name}');
    """)


def seed_ledger(fixture):
    # 20250101000000_genesis_dashboard_sync_schema.sql documents the hosted
    # (version, statements, name) ledger. The rollback uses only version and
    # name and expects one row per version. The native fixture has no ledger.
    fixture.run("""
        CREATE SCHEMA supabase_migrations;
        CREATE TABLE supabase_migrations.schema_migrations (
            version text PRIMARY KEY,
            name text
        );
    """)
    for row in UNRELATED_ROWS:
        record_migration(fixture, row)


def snapshot(fixture, stage):
    # Each run opens a new psql connection. Qualify application helpers in
    # the deparsed policy expressions by keeping public off the search path.
    output, _ = fixture.run("""
        SET search_path = pg_catalog;
        SELECT jsonb_build_array(
            (SELECT jsonb_agg(to_jsonb(p) ORDER BY schemaname, tablename, policyname)
             FROM pg_policies AS p),
            (SELECT COALESCE(jsonb_agg(jsonb_build_array(version, name)
                                      ORDER BY version), '[]'::jsonb)
             FROM supabase_migrations.schema_migrations)
        );
    """)
    policies, ledger = json.loads(output)
    catalog = {
        (row["schemaname"], row["tablename"], row["policyname"]): row
        for row in policies or []
    }
    missing = set(TARGET_POLICIES).difference(catalog)
    assert not missing, f"{stage}: missing DELETE policies {sorted(missing)}"
    return catalog, tuple(tuple(row) for row in ledger)


def assert_later_policies(catalog):
    # The later device-session migration installs a separate restrictive
    # policy on each of these relations, including Storage.
    for schema, relation, _ in TARGET_POLICIES:
        policy = catalog.get((schema, relation, "live_device_session"))
        assert policy is not None, f"{schema}.{relation}: missing live_device_session"
        assert (policy["cmd"], policy["roles"], policy["permissive"]) == (
            "ALL", ["authenticated"], "RESTRICTIVE"
        ), f"{schema}.{relation}: unexpected live_device_session metadata"
        for clause in ("qual", "with_check"):
            assert "public.is_own_auth_session_live(" in (policy[clause] or ""), (
                f"{schema}.{relation}: missing live session condition in {clause}"
            )

    # These helpers distinguish the later agent-run policies from their
    # predecessors. The complete definitions are compared in each arm.
    expected = {
        "SELECT": {"qual": ("public.is_sync_read_format_compatible(",), "with_check": ()},
        "INSERT": {
            "qual": (),
            "with_check": ("public.is_sync_profile_active(", "public.can_user_sync("),
        },
        "UPDATE": {
            "qual": ("public.is_sync_profile_active(",),
            "with_check": ("public.is_sync_profile_active(", "public.can_user_sync("),
        },
    }
    for command, clauses in expected.items():
        key = ("public", "sync_agent_runs", f"Users can {command.lower()} own agent runs")
        policy = catalog.get(key)
        assert policy is not None, f"missing later agent-run {command} policy"
        assert (policy["cmd"], policy["roles"], policy["permissive"]) == (
            command, ["authenticated"], "PERMISSIVE"
        ), f"unexpected later agent-run {command} policy metadata"
        for clause, helpers in clauses.items():
            if helpers:
                assert all(helper in (policy[clause] or "") for helper in helpers), (
                    f"later agent-run {command}: missing expected helpers in {clause}"
                )
            else:
                assert policy[clause] is None, f"later agent-run {command}: unexpected {clause}"


def assert_forward_policies(predecessor, gated):
    restored_predicates = gated.copy()
    for key in TARGET_POLICIES:
        before, after = predecessor[key], gated[key]
        assert before["cmd"] == "DELETE" and before["qual"] is not None, (
            f"forward apply: expected a predecessor DELETE predicate for {key}"
        )
        assert WRITE_FORMAT not in before["qual"] and WRITE_FORMAT in (after["qual"] or ""), (
            f"forward apply: expected a new write-format condition for {key}"
        )
        restored_predicates[key] = {**after, "qual": before["qual"]}
    assert restored_predicates == predecessor, "forward apply changed other policy attributes"


def assert_snapshot(fixture, expected, stage):
    expected_catalog, expected_ledger = expected
    catalog, ledger = snapshot(fixture, stage)
    assert catalog == expected_catalog, f"{stage}: policy catalog differs"
    assert ledger == expected_ledger, f"{stage}: migration ledger differs"


def assert_refusal(fixture, rollback, before, arm):
    try:
        _, diagnostics = fixture.run(rollback, expected=3)
    except AssertionError as error:
        raise AssertionError(f"{arm}: expected psql to stop with exit 3") from error
    assert REFUSAL in diagnostics.splitlines(), f"{arm}: unexpected refusal: {diagnostics}"
    assert_snapshot(fixture, before, arm)
    print(f"PASS {arm}: rollback refused and catalog and ledger preserved")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pg-bin", required=True)
    parser.add_argument("--psql", required=True)
    args = parser.parse_args()

    forward = (SUPABASE / "migrations" / MIGRATION).read_bytes().decode("utf-8")
    rollback_path = SUPABASE / "rollbacks" / f"{VERSION}_{NAME}.rollback.sql"
    rollback = rollback_path.read_bytes().decode("utf-8")
    with PostgresMigrationFixture(args.pg_bin, args.psql, exclude_migrations=(MIGRATION,)) as fixture:
        seed_ledger(fixture)
        predecessor = snapshot(fixture, "predecessor")
        predecessor_catalog, predecessor_ledger = predecessor
        assert predecessor_ledger == UNRELATED_ROWS, "predecessor: expected only synthetic ledger rows"
        assert_later_policies(predecessor_catalog)

        fixture.run(forward)
        record_migration(fixture, TARGET_ROW)
        gated_catalog, gated_ledger = snapshot(fixture, "forward apply")
        assert_forward_policies(predecessor_catalog, gated_catalog)
        assert gated_ledger == tuple(sorted((*UNRELATED_ROWS, TARGET_ROW))), (
            "forward apply: incorrect ledger"
        )
        fixture.run(rollback)
        assert_snapshot(fixture, predecessor, "matching ledger rollback")
        print("PASS matching ledger rollback: eight DELETE policies restored and one ledger row removed")

        assert_refusal(fixture, rollback, predecessor, "missing target version")

        fixture.run(forward)
        record_migration(fixture, MISMATCHED_ROW)
        mismatched = (gated_catalog, tuple(sorted((*UNRELATED_ROWS, MISMATCHED_ROW))))
        assert_snapshot(fixture, mismatched, "mismatched ledger setup")
        assert_refusal(fixture, rollback, mismatched, "mismatched target name")


if __name__ == "__main__":
    main()
