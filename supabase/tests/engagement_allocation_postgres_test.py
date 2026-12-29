# SPDX-License-Identifier: MIT
"""PG16 concurrency proof for engagement identity admission and retention.

Run: PYTHONDONTWRITEBYTECODE=1 python3 supabase/tests/engagement_allocation_postgres_test.py
Only the existing hosted-platform shims are used; all locks are real PostgreSQL.
"""
import contextlib
import io
import os
from pathlib import Path
import queue
import shutil
import subprocess
import sys
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'test/postgres'))
from postgres_migration_fixture import PostgresMigrationFixture


class Held:
    def __init__(self, fixture, sql):
        self.process = subprocess.Popen(
            fixture.args, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE, text=True, bufsize=1)
        lines = queue.Queue()
        threading.Thread(target=lambda: [lines.put(line.strip())
                         for line in self.process.stdout], daemon=True).start()
        self.process.stdin.write("BEGIN;" + sql + "SELECT 'HELD';\n")
        self.process.stdin.flush()
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            try:
                if lines.get(timeout=.1) == 'HELD':
                    return
            except queue.Empty:
                if self.process.poll() is not None:
                    break
        self.close()
        raise AssertionError('engagement owned boundary not reached')

    def release(self, commit):
        self.process.stdin.write('COMMIT;\n' if commit else 'ROLLBACK;\n')
        self.process.stdin.close()
        self.process.wait(timeout=5)
        assert self.process.returncode == 0, 'engagement owner transaction failed'

    def close(self):
        if self.process.poll() is None:
            self.process.terminate()
            self.process.wait(timeout=3)


def qualify(fixture):
    def run(sql):
        return fixture.run(sql)[0]

    run("INSERT INTO public.telemetry_ingest_counters(scope,day,count) "
        "VALUES ('engagement_allocations', (statement_timestamp() AT TIME ZONE 'UTC')::date,19999);")
    for index, (owner, waiter, commit, expected) in enumerate([
        ("SET ROLE anon; SELECT public.record_user_milestone('same','install');",
         "SELECT public.upsert_daily_metric('other',NULL,'session_count');", True, 3),
        ("SET ROLE anon; SELECT public.record_user_milestone('same','install');",
         "SELECT public.record_user_milestone('same','install','updated');", True, 0),
        ("SET ROLE anon; SELECT public.upsert_feature_usage('rolled-back','hermes_message');",
         "SELECT public.upsert_daily_metric('after-rollback',NULL,'session_count');", False, 0),
        ("SET ROLE service_role; SELECT public.retain_engagement_metrics();",
         "SELECT public.record_user_milestone('expired','install');", True, 3),
    ]):
        if index == 2:
            run("UPDATE public.telemetry_ingest_counters SET count=19999 WHERE scope='engagement_allocations';")
        if index == 3:
            run("INSERT INTO public.user_milestones(device_id,milestone,reached_at) "
                "VALUES ('expired','install',now()-interval '212 days');")
        held = Held(fixture, owner)
        child = None
        try:
            child = subprocess.Popen(fixture.args, stdin=subprocess.PIPE,
                                     stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            name = f'engagement-waiter-{index}'
            child.stdin.write(f"SET application_name='{name}'; SET statement_timeout='6s'; SET ROLE anon;" + waiter)
            child.stdin.close()
            deadline = time.monotonic() + 3
            while time.monotonic() < deadline:
                assert child.poll() is None, 'waiter completed before release'
                if run("SELECT count(*) FROM pg_stat_activity WHERE application_name="
                       f"'{name}' AND wait_event_type='Lock';") == '1':
                    break
                time.sleep(.01)
            else:
                raise AssertionError('actual engagement lock wait not observed')
            held.release(commit)
            child.wait(timeout=5)
            error = child.stderr.read()
            assert child.returncode == expected, 'unexpected engagement waiter result'
            if expected:
                assert 'PT429' in error and 'engagement_allocation_capacity' in error
            assert run("SELECT count FROM public.telemetry_ingest_counters WHERE scope='engagement_allocations';") == '20000'
        finally:
            held.close()
            if child is not None and child.poll() is None:
                child.terminate()
                child.wait(timeout=3)
    assert run("SELECT count(*) FROM public.user_milestones WHERE device_id='expired';") == '0'
    assert run("SELECT count(*) FROM public.feature_usage WHERE device_id='rolled-back';") == '0'
    assert run("SELECT app_version FROM public.user_milestones WHERE device_id='same';") == 'updated'
    logs = (fixture.root / 'server.log').read_text()
    assert 'engagement.retention.observed complete=t milestone_rows=1 daily_rows=0 feature_rows=0' in logs
    print('PASS PG16: cap, duplicate, rollback and retention each prove actual lock wait and ordered result')


def main():
    pg_bin = os.environ.get('UNBOUND_PG_BIN', str(Path.home() / '.local/opt/pgsql16/bin'))
    psql = os.environ.get('UNBOUND_PSQL') or shutil.which('psql')
    assert psql, 'PG16 psql required'
    # The descriptor alias keeps Unix socket paths short. Every generated file
    # stays inside this checkout, including the fixture's private native logs.
    with tempfile.TemporaryDirectory(prefix='engagement-pg.', dir=ROOT / 'build') as directory:
        descriptor = os.open(directory, os.O_RDONLY)
        previous = tempfile.tempdir
        try:
            tempfile.tempdir = f'/proc/{os.getpid()}/fd/{descriptor}'
            with contextlib.redirect_stdout(io.StringIO()):
                fixture = PostgresMigrationFixture(pg_bin, psql)
                fixture.__enter__()
            try:
                qualify(fixture)
                print('PostgreSQL engagement regression: PASS (4 interleavings)')
            finally:
                fixture.close()
        finally:
            tempfile.tempdir = previous
            os.close(descriptor)


if __name__ == '__main__':
    main()
