#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""The Cloud Sync storage limit under real PostgreSQL locks.

An owned socket-only cluster applies the migration chain up to the limits
migrations, then those while client transactions are open.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import shutil
import subprocess
import time

from audit_sync_owner_admission_test import SERVICE, HeldTransaction, OwnerFixture
from postgres_migration_fixture import PostgresMigrationFixture
from sync_reset_version_lock_test import RESET_CALLS, begin_deletion, invoke
from sync_wipe_capability_and_cleanup_test import initialize

SIZE_MIGRATION = "20261225095900_sync_blob_upload_size.sql"
MIGRATION = "20261225100000_sync_storage_limits.sql"
POLICIES = "20261225100100_sync_attachment_bucket_policies.sql"
ROLLBACK = "rollbacks/20261225100000_sync_storage_limits.rollback.sql"
SUPABASE = Path(__file__).resolve().parents[2] / "supabase"
MIGRATIONS = SUPABASE / "migrations"
# md5 text does not compress, like real ciphertext. One row is about 10 kB.
NOISE = "(SELECT string_agg(md5(g||':'||i),'') FROM generate_series(1,320) i)"


def limits(owner, size, files=10**12):
    owner.run(f"UPDATE private.sync_storage_limits SET max_bytes={size},max_file_bytes={files};")


def recount(user):
    """The job takes any due account; leave only this one due."""
    return (f"UPDATE private.sync_storage_usage SET counted_at=now() WHERE user_id<>'{user}';"
            "SELECT private.recount_sync_storage();")


def folders(user, prefix, count):
    return ("INSERT INTO public.sync_folders(user_id,sync_id,encrypted_data,nonce)"
            f"SELECT '{user}','{prefix}'||g,{NOISE},'opaque' FROM generate_series(1,{count}) g;")


def reserve(user, name, length):
    return ("SELECT public.reserve_own_sync_blob_upload_sized("
            f"'{user}/.sync-generation/0/00000000-0000-4000-8000-{name:012d}/workspace/f/1.blob',"
            f"'{user}/workspace/f/1.blob',0,{length});")


def refused(owner, auth, sql):
    _, error = owner.run(auth + sql, 3)
    assert "42501" in error and "sync_storage_limit_reached" in error, error


def usage(owner, user, columns="counted_bytes+written_bytes"):
    return owner.run(f"SELECT {columns} FROM private.sync_storage_usage WHERE user_id='{user}';")[0]


def apply(fixture, path):
    return subprocess.run(fixture.args + ["-f", str(SUPABASE / path)],
                          capture_output=True, text=True, timeout=60)


def retries_beside(fixture, path, first, then):
    """A client holds `first` and needs `then` while the file is being applied.

    The client waits less than the deadlock check, so it fails if the file waits
    for the client's lock while holding one that the client needs.
    """
    held = HeldTransaction(fixture, first)
    try:
        with ThreadPoolExecutor(1) as pool:
            applied = pool.submit(apply, fixture, path)
            time.sleep(2)
            assert not applied.done(), f"{path} did not retry"
            held.process.stdin.write("SET lock_timeout='400ms';" + then)
            held.commit()
            assert applied.result().returncode == 0, applied.result().stderr
    finally:
        held.close()


def apply_beside_clients(fixture):
    """A publication holds its metadata table and then needs the others. A reset
    has read storage.objects and then needs the profile."""
    first = apply(fixture, f"migrations/{SIZE_MIGRATION}")
    assert first.returncode == 0, first.stderr
    held = HeldTransaction(fixture, "LOCK TABLE storage.objects IN ACCESS SHARE MODE;")
    try:
        retries_beside(
            fixture, f"migrations/{MIGRATION}",
            "LOCK TABLE public.sync_attachments IN ROW EXCLUSIVE MODE;",
            "LOCK TABLE public.sync_folders, public.sync_messages,"
            "public.sync_blob_upload_reservations IN ROW EXCLUSIVE MODE;")
        blocked = apply(fixture, f"migrations/{POLICIES}")
        assert "lock timeout" in blocked.stderr, blocked.stderr
        held.process.stdin.write(
            "SET lock_timeout='400ms'; LOCK TABLE public.user_sync_profiles IN ROW EXCLUSIVE MODE;")
        held.commit()
    finally:
        held.close()
    last = apply(fixture, f"migrations/{POLICIES}")
    assert last.returncode == 0, last.stderr
    print("PASS the migrations wait beside open client work and hold nothing")


def roll_back_in_two_tries(owner):
    """One table stays busy through every attempt of the first rollback."""
    limits(owner, 1)
    user, _, auth = owner.seed()
    refused(owner, auth, folders(user, "a", 1))
    held = HeldTransaction(owner.fixture, "LOCK TABLE public.sync_tasks IN ROW EXCLUSIVE MODE;")
    try:
        given_up = apply(owner.fixture, ROLLBACK)
        assert "sync tables stayed busy" in given_up.stderr, given_up.stderr
        owner.run(auth + folders(user, "a", 1))
    finally:
        held.close()
    print("PASS a rollback that gave up refuses nobody")
    # A recount holds its counter and then needs every sync table.
    retries_beside(
        owner.fixture, ROLLBACK,
        f"SELECT 1 FROM private.sync_storage_usage WHERE user_id='{user}' FOR UPDATE;",
        "SELECT count(*) FROM public.sync_folders; SELECT count(*) FROM public.sync_messages;")
    assert owner.run("SELECT count(*) FROM pg_trigger WHERE tgname LIKE 'sync_storage_%';")[0] == "0"
    owner.run(auth + folders(user, "b", 1))
    print("PASS the next rollback waits beside an open recount and succeeds")


def race(owner, first, second):
    """`second` starts while `first` is still open."""
    user, _, auth = owner.seed()
    held = HeldTransaction(owner.fixture, first(user), auth)
    try:
        owner.busy(auth, second(user))
        held.commit()
    finally:
        held.close()
    refused(owner, auth, second(user))


def recount_beside_a_write(owner):
    """A write that is open during the recount is counted once, never lost."""
    limits(owner, 100_000)
    user, _, auth = owner.seed()
    owner.run(auth + folders(user, "a", 8))
    owner.run(f"DELETE FROM public.sync_folders WHERE user_id='{user}' AND sync_id<>'a1';")
    held = HeldTransaction(owner.fixture, folders(user, "b", 1), auth)
    try:
        # The writer's row lock makes the job skip this account.
        assert owner.run(recount(user))[0] == ""
        held.commit()
    finally:
        held.close()
    before = int(usage(owner, user))
    held = HeldTransaction(owner.fixture, recount(user))
    try:
        with ThreadPoolExecutor(1) as pool:
            write = pool.submit(owner.run, auth + folders(user, "c", 1))
            time.sleep(0.5)
            assert not write.done(), "a write passed an open recount"
            held.commit()
            write.result()
    finally:
        held.close()
    after = [int(value) for value in usage(owner, user, "counted_bytes,written_bytes").split("|")]
    assert before > 90_000 and 20_000 < after[0] < 23_000 and 10_000 < after[1] < 11_500, (before, after)


def leaving_a_full_account(owner):
    """Wipe, new setup and account deletion work far above the limit."""
    user, session, auth = owner.seed()
    owner.run(f"INSERT INTO public.sync_reset_qa_users(user_id) VALUES('{user}');")
    limits(owner, 10**12)
    owner.run(auth + folders(user, "a", 5) + reserve(user, 1, 1000))
    limits(owner, 1, 1)
    refused(owner, auth, folders(user, "b", 1))
    refused(owner, auth, reserve(user, 2, 1))
    owner.run(auth + invoke("wipe_own_sync_data_v2", RESET_CALLS["wipe_own_sync_data_v2"]))
    owner.run(auth + initialize(owner=owner, user=user))
    assert owner.run(f"SELECT count(*) FROM public.sync_folders WHERE user_id='{user}';")[0] == "0"
    limits(owner, 40_000)
    assert owner.run(recount(user))[0] == user
    owner.run(auth + folders(user, "again", 2))

    limits(owner, 1, 1)
    owner.run(SERVICE + begin_deletion(user))
    owner.run(f"DELETE FROM auth.sessions WHERE id='{session}'; DELETE FROM auth.users WHERE id='{user}';")
    assert usage(owner, user) == ""


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--pg-bin", required=True)
    parser.add_argument("--psql", default=shutil.which("psql"))
    parser.add_argument("--keep", action="store_true")
    args = parser.parse_args()
    later = [path.name for path in MIGRATIONS.glob("*.sql") if path.name >= SIZE_MIGRATION]
    with PostgresMigrationFixture(args.pg_bin, args.psql, args.keep, exclude_migrations=later) as fixture:
        apply_beside_clients(fixture)
        owner = OwnerFixture(fixture)
        owner.enable_reset_build()
        limits(owner, 100_000, 1000)
        race(owner, lambda u: folders(u, "phone", 9), lambda u: folders(u, "laptop", 1))
        race(owner, lambda u: reserve(u, 1, 1000), lambda u: reserve(u, 2, 1))
        print("PASS two devices share one limit for rows and files")
        recount_beside_a_write(owner)
        print("PASS a recount beside a write loses nothing")
        leaving_a_full_account(owner)
        print("PASS a full account can be wiped, set up again and deleted")
        roll_back_in_two_tries(owner)


if __name__ == "__main__":
    main()
