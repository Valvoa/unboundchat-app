#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Identical actual-PG upload/commit contention probes before/after owner locks.

The control uses the schema immediately before the owner-lock migration.
The owner-lock variant applies the full chain.
Providers never run inside transactions.
A 10ms synthetic SQL hold represents bounded database work after admission.
Timing is local synthetic PostgreSQL; no hosted latency/throughput claim.
"""
import argparse
import concurrent.futures
import json
import math
from pathlib import Path
import re
import shutil
import subprocess
import threading
import time

from audit_sync_owner_admission_test import INITIALIZE, MIGRATION, OwnerFixture
from postgres_migration_fixture import PostgresMigrationFixture

WORKERS = 8
ROUNDS = 8
HOLD_MS = 10


def percentile(values, fraction):
    if not values:
        return None
    ordered = sorted(values)
    return ordered[math.ceil(len(ordered) * fraction) - 1]


def benchmark(pg_bin, psql, before_fix, repetition):
    excluded = []
    if before_fix:
        migrations = Path(__file__).resolve().parents[2] / "supabase/migrations"
        excluded = [MIGRATION] + sorted(
            path.name for path in migrations.glob("*.sql") if path.name > MIGRATION
        )
    with PostgresMigrationFixture(pg_bin, psql, exclude_migrations=excluded) as fixture:
        owner = OwnerFixture(fixture)
        participants = []
        for _ in range(WORKERS * 2):
            user, _, auth = owner.seed()
            key = owner.capability(user, auth, suffix="contention-benchmark")
            participants.append((user, auth, key))
        barrier = threading.Barrier(WORKERS)

        def exercise(worker):
            results = []
            barrier.wait(timeout=5)
            for round_id in range(ROUNDS):
                # Each worker has two exclusive owners. No same-owner race
                # can masquerade as cross-account table-lock contention.
                user, auth, key = participants[worker + (round_id % 2) * WORKERS]
                sync_id = f"benchmark-{worker}-{round_id}"
                sql = auth + "SET statement_timeout='2s';BEGIN;" + """
                  DO $measure$
                  DECLARE started timestamptz := clock_timestamp();
                  BEGIN
                    PERFORM public.authorize_own_sync_blob_upload(0);
                    RAISE NOTICE 'UNBOUND_AUTH_US=%',
                      extract(epoch FROM clock_timestamp()-started)*1000000;
                  END $measure$;
                """ + f"SELECT pg_sleep({HOLD_MS / 1000});" + owner.publication(
                    user, key, sync_id
                ) + "COMMIT;"
                start = time.perf_counter_ns()
                process = subprocess.run(
                    fixture.args, input=sql, text=True, capture_output=True, timeout=8
                )
                elapsed_us = (time.perf_counter_ns() - start) / 1000
                if process.returncode == 0:
                    match = re.search(r"UNBOUND_AUTH_US=([0-9.]+)", process.stderr)
                    assert match is not None, process.stderr
                    results.append({
                        "worker": worker, "round": round_id, "committed": True,
                        "sqlState": None, "clientTransactionUs": elapsed_us,
                        "successfulAuthorizationSqlUs": float(match.group(1)),
                    })
                else:
                    assert process.returncode == 3, process.stderr
                    assert "55P03" in process.stderr, process.stderr
                    assert "57014" not in process.stderr and "40P01" not in process.stderr
                    results.append({
                        "worker": worker, "round": round_id, "committed": False,
                        "sqlState": "55P03", "clientTransactionUs": elapsed_us,
                        "successfulAuthorizationSqlUs": None,
                    })
            return results

        start = time.perf_counter()
        with concurrent.futures.ThreadPoolExecutor(max_workers=WORKERS) as executor:
            groups = list(executor.map(exercise, range(WORKERS)))
        wall_seconds = time.perf_counter() - start
        attempts = [result for group in groups for result in group]
        assert len(attempts) == WORKERS * ROUNDS
        succeeded = [result for result in attempts if result["committed"]]
        refused = [result for result in attempts if not result["committed"]]
        rows = int(owner.run("SELECT count(*) FROM public.sync_workspace_files;")[0])
        assert rows == len(succeeded), (rows, succeeded)
        if before_fix:
            assert refused, "Controlled global-lock baseline did not exercise contention"
        else:
            assert not refused, refused
            assert rows == WORKERS * ROUNDS
        sql_us = [result["successfulAuthorizationSqlUs"] for result in succeeded]
        client_us = [result["clientTransactionUs"] for result in attempts]
        commit_us = [result["clientTransactionUs"] for result in succeeded]
        return {
            "variant": "original-table-lock" if before_fix else "owner-lock",
            "repetition": repetition, "workers": WORKERS, "independentAccounts": WORKERS * 2,
            "attempts": len(attempts), "successfulCommits": rows,
            "refused55P03": len(refused), "refusalRate": len(refused) / len(attempts),
            "syntheticPostAdmissionSqlHoldMs": HOLD_MS,
            "actualWallSeconds": wall_seconds,
            "actualSuccessfulCommitsPerSecond": rows / wall_seconds,
            "successfulSqlAuthorizationP95Us": percentile(sql_us, 0.95),
            "successfulSqlAuthorizationP99Us": percentile(sql_us, 0.99),
            "allClientAttemptP95Us": percentile(client_us, 0.95),
            "allClientAttemptP99Us": percentile(client_us, 0.99),
            "successfulClientCommitP95Us": percentile(commit_us, 0.95),
            "successfulClientCommitP99Us": percentile(commit_us, 0.99),
            "actualAttempts": attempts,
            "limitations": "Real local PG16.4 locks/SQL/commits, socket-only synthetic platform. The control uses the schema cut before the owner-lock migration; the owner-lock variant uses the full chain. Client timing includes psql startup and SQL hold; SQL authorization timing is backend clock_timestamp. Busy failures lack successful-authorization timing. No retry, provider I/O, hosted p95 or production throughput claim.",
        }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pg-bin", required=True)
    parser.add_argument("--psql", default=shutil.which("psql"))
    args = parser.parse_args()
    if not args.psql:
        parser.error("psql is required (set --psql or PATH)")
    measurements = []
    for repetition in range(3):
        # Preserve alternating order instead of selecting favorable timings.
        for before_fix in ([True, False] if repetition % 2 == 0 else [False, True]):
            measurements.append(benchmark(args.pg_bin, args.psql, before_fix, repetition))
    print("UNBOUND_SYNC_OWNER_CONTENTION_MEASUREMENTS " + json.dumps(measurements))


if __name__ == "__main__":
    main()
