# SPDX-License-Identifier: MIT
"""PG16 proof of bounded migration backfill and atomic blob settlement.

Run: PYTHONDONTWRITEBYTECODE=1 python3 supabase/tests/sync_blob_settlement_postgres_test.py
"""
import contextlib
import io
import os
from pathlib import Path
import shutil
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'test/postgres'))
from postgres_migration_fixture import PostgresMigrationFixture
from engagement_allocation_postgres_test import Held

MIGRATION = '20261106140000_sync_blob_settlement_capacity.sql'
USER = '11111111-1111-4111-8111-111111111111'
LEASE = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'


def qualify(fixture):
    def run(sql, expected=0):
        return fixture.run(sql, expected)

    run(f"""INSERT INTO auth.users(id) VALUES ('{USER}');
      INSERT INTO public.sync_blob_upload_reservations
        (user_id,storage_key,logical_key,signed_until,put_horizon,claimed_at)
      SELECT '{USER}','{USER}/workspace/'||i||'/1.blob',
        '{USER}/workspace/'||i||'/1.blob',now()-interval '2 days',
        now()-interval '2 days',now() FROM generate_series(1,4096) AS i;
      INSERT INTO public.sync_blob_cleanup_jobs
        (user_id,storage_key,attempt_count,last_attempt)
      SELECT user_id,storage_key,1,now() FROM public.sync_blob_upload_reservations;""")
    # Apply the actual migration over a blocked account, not an empty database.
    run((ROOT / 'supabase/migrations' / MIGRATION).read_text())
    assert run("SELECT count(*) FROM public.sync_blob_upload_reservations WHERE settled_at IS NOT NULL;")[0] == '1000'
    for expected in (2000, 3000, 4000, 4096):
        run("SELECT public.dispatch_sync_blob_cleanup();")
        assert run("SELECT count(*) FROM public.sync_blob_upload_reservations WHERE settled_at IS NOT NULL;")[0] == str(expected)
    assert run("SELECT count(*) FROM public.sync_blob_cleanup_jobs;")[0] == '0'
    assert run("SELECT count(*) FROM public.sync_blob_upload_reservations WHERE claimed_at IS NOT NULL;")[0] == '4096'

    key = f'{USER}/workspace/atomic/1.blob'
    run(f"""INSERT INTO public.sync_blob_upload_reservations
      (user_id,storage_key,logical_key,signed_until,put_horizon,claimed_at)
      VALUES ('{USER}','{key}','{key}',now()-interval '2 days',now()-interval '2 days',now());
      INSERT INTO public.sync_blob_cleanup_jobs(user_id,storage_key,lease,lease_until)
      VALUES ('{USER}','{key}','{LEASE}',now()+interval '2 minutes');""")
    receipt = ("SET request.jwt.claim.role='service_role'; SET ROLE service_role; "
               f"SELECT public.record_sync_blob_cleanup_attempt('{USER}','{key}','{LEASE}',TRUE);")
    state = (f"SELECT settled_at IS NULL AND EXISTS(SELECT 1 FROM public.sync_blob_cleanup_jobs WHERE storage_key='{key}') "
             f"FROM public.sync_blob_upload_reservations WHERE storage_key='{key}';")
    held = Held(fixture, receipt)
    try:
        assert run(state)[0] == 't', 'uncommitted settlement leaked'
        held.release(False)
    finally:
        held.close()
    assert run(state)[0] == 't', 'rollback did not restore the job and reservation'

    busy_key = f'{USER}/workspace/busy/1.blob'
    run(f"""INSERT INTO public.sync_blob_upload_reservations
      (user_id,storage_key,logical_key,signed_until,put_horizon,claimed_at)
      VALUES ('{USER}','{busy_key}','{busy_key}',now(),now(),now());""")
    held = Held(fixture, f"SELECT private.try_sync_owner_admission(ARRAY['{USER}'::uuid]);")
    try:
        _, error = run(receipt, 3)
        assert '55P03' in error and 'sync_owner_busy' in error
        run("SELECT public.dispatch_sync_blob_cleanup();")
        assert run(f"SELECT count(*) FROM public.sync_blob_cleanup_jobs WHERE storage_key='{busy_key}';")[0] == '0'
        held.release(True)
    finally:
        held.close()
    assert run(state)[0] == 't', 'busy-owner refusal changed settlement'
    run("SELECT public.dispatch_sync_blob_cleanup();")
    assert run(f"SELECT count(*) FROM public.sync_blob_cleanup_jobs WHERE storage_key='{busy_key}';")[0] == '1'

    # Force the tombstone update to fail after the CTE's delete: both must roll
    # back as one statement, preserving retryability and permanent-key safety.
    run("""CREATE FUNCTION public.fixture_refuse_settlement() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN RAISE EXCEPTION 'synthetic_settlement_failure'; END $$;
      CREATE TRIGGER fixture_refuse_settlement BEFORE UPDATE OF settled_at
        ON public.sync_blob_upload_reservations FOR EACH ROW
        EXECUTE FUNCTION public.fixture_refuse_settlement();""")
    _, error = run(receipt, 3)
    assert 'synthetic_settlement_failure' in error
    assert run(state)[0] == 't', 'delete survived failed settlement update'
    run("DROP TRIGGER fixture_refuse_settlement ON public.sync_blob_upload_reservations; DROP FUNCTION public.fixture_refuse_settlement();")
    assert run(receipt)[0] == 't'
    assert run(state)[0] == 'f'
    assert run("SELECT count(*) FROM public.sync_blob_cleanup_jobs;")[0] == '1'
    logs = (fixture.root / 'server.log').read_text()
    assert 'sync_blob.recovery.observed settled=1000 requeued=0 busy=0' in logs
    assert 'sync_blob.recovery.observed settled=0 requeued=0 busy=1' in logs
    assert 'sync_blob.recovery.observed settled=0 requeued=1 busy=0' in logs
    print('PASS PG16: historical proof, bounded recovery, rollback, owner contention and atomic failure')


def main():
    pg_bin = os.environ.get('UNBOUND_PG_BIN', str(Path.home() / '.local/opt/pgsql16/bin'))
    psql = os.environ.get('UNBOUND_PSQL') or shutil.which('psql')
    assert psql, 'PG16 psql required'
    # The descriptor alias keeps Unix socket paths short. Every generated file
    # stays inside this checkout, including the fixture's private native logs.
    with tempfile.TemporaryDirectory(prefix='settlement-pg.', dir=ROOT / 'build') as directory:
        descriptor = os.open(directory, os.O_RDONLY)
        previous = tempfile.tempdir
        try:
            tempfile.tempdir = f'/proc/{os.getpid()}/fd/{descriptor}'
            with contextlib.redirect_stdout(io.StringIO()):
                fixture = PostgresMigrationFixture(pg_bin, psql, exclude_migrations=(MIGRATION,))
                fixture.__enter__()
            try:
                qualify(fixture)
                print('PostgreSQL blob settlement regression: PASS (bounded migration backfill, rollback, busy owner, atomic settlement)')
            finally:
                fixture.close()
        finally:
            tempfile.tempdir = previous
            os.close(descriptor)


if __name__ == '__main__':
    main()
