# SPDX-License-Identifier: MIT
"""Verify the benchmark's migration selection without starting PostgreSQL."""
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[3]
with patch.object(sys, "path", [str(ROOT / "test/postgres"), *sys.path]):
    import audit_sync_owner_contention_benchmark as benchmark


class FixtureReached(Exception):
    """Stop the benchmark after capturing the fixture arguments."""


class MigrationSelectionTests(unittest.TestCase):
    def exclusions(self, before_fix):
        with patch.object(
            benchmark, "PostgresMigrationFixture", side_effect=FixtureReached
        ) as fixture:
            with self.assertRaises(FixtureReached):
                benchmark.benchmark("unused", "unused", before_fix, repetition=0)
        return fixture.call_args.kwargs["exclude_migrations"]

    def test_control_uses_schema_before_owner_lock_migration(self):
        excluded = self.exclusions(before_fix=True)
        self.assertIn(benchmark.MIGRATION, excluded)
        self.assertIn("20261115100941_sync_identity_denial_reasons.sql", excluded)
        self.assertIn(
            "20261124100000_sync_reset_version_lock_and_deletion_order.sql", excluded
        )
        self.assertCountEqual(
            excluded,
            [
                path.name
                for path in (ROOT / "supabase/migrations").glob("*.sql")
                if path.name >= benchmark.MIGRATION
            ],
        )

    def test_after_fix_uses_full_migration_chain(self):
        self.assertEqual(self.exclusions(before_fix=False), [])
