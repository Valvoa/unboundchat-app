# SPDX-License-Identifier: MIT
"""Socket-only PG16 regressions for migration sweep supabase/migrations#3.

Run: PYTHONDONTWRITEBYTECODE=1 python3 test/postgres/telemetry_sync_notification_bounds_test.py
Only hosted platform interfaces are shimmed; routines, grants and locks are real.
"""
import argparse
import contextlib
import io
import json
import os
from pathlib import Path
import shutil
import select
import subprocess
import sys
import tempfile
import unittest

from postgres_migration_fixture import IDENTITY_RPC, PostgresMigrationFixture, current_identity_contract

ROOT = Path(__file__).resolve().parents[2]
MIGRATION = ROOT / 'supabase/migrations/20261106170000_telemetry_sync_notification_bounds.sql'
USER = '11111111-1111-4111-8111-111111111111'
OTHER = '22222222-2222-4222-8222-222222222222'
SESSION = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'
REQUEST = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb'


def authenticated(sql, platform='ios', session=SESSION):
    return f"""SET request.jwt.claim.sub='{USER}';
      SET request.jwt.claim.role='authenticated';
      SET request.jwt.claims='{{"sub":"{USER}","role":"authenticated","session_id":"{session}"}}';
      SET request.headers='{{"x-unbound-platform":"{platform}"}}';
      SET ROLE authenticated; {sql}"""


class BoundsRegression(unittest.TestCase):
    fixture = None

    def run_sql(self, sql, expected=0):
        return self.fixture.run(sql, expected)

    def scalar(self, sql):
        return self.run_sql(sql)[0]

    def check(self):
        return json.loads(self.scalar('SELECT public.check_app_logs_error_rate_anomaly();'))

    def test_anonymous_versions_cannot_abort_checker(self):
        self.run_sql("""TRUNCATE public.app_logs;
          CREATE TABLE net.fixture_posts (body jsonb);
          CREATE OR REPLACE FUNCTION net.http_post(
            url text, body jsonb DEFAULT '{}'::jsonb, params jsonb DEFAULT '{}'::jsonb,
            headers jsonb DEFAULT '{"Content-Type":"application/json"}'::jsonb,
            timeout_milliseconds integer DEFAULT 1000
          ) RETURNS bigint LANGUAGE plpgsql AS $$ BEGIN
            INSERT INTO net.fixture_posts VALUES (body); RETURN 1; END $$;
          INSERT INTO public.telemetry_runtime_state(key,value) VALUES
            ('sentry_ingest','{"store_url":"synthetic","client_key":"synthetic"}')
          ON CONFLICT (key) DO UPDATE SET value=EXCLUDED.value;""")
        invalid = ['2147483648.0.0', '1.2147483648.0', '9' * 64,
                   '1..2', '1.2.', 'untrusted-content-sentinel']
        versions = invalid + ['1.5.156+611', '0001.0005.0157-dev.1+612']
        for index, version in enumerate(versions):
            # Exercise the actual anonymous admission path, not a privileged
            # INSERT of rows the public ingestion API might refuse.
            self.run_sql(f"""SET ROLE anon;
              SELECT public.record_app_log_v2(p_event=>'sync.push.failed',
                p_level=>'warning',p_device_id=>'version-{index}-'||n,
                p_app_version=>'{version}') FROM generate_series(1,25) AS n;""")
            if index == 0:
                # Isolate the reported INT overflow before adding malformed
                # versions, which used to abort with a different cast error.
                verdict = self.check()
                self.assertEqual(verdict['state'], 'insufficient_data')
                self.assertEqual(verdict['invalid_version_count'], 1)
        self.assertEqual(self.scalar('SELECT count(*) FROM public.app_logs;'), '200')
        verdict = self.check()
        self.assertEqual(verdict['state'], 'ok')
        self.assertEqual(verdict['app_version'], versions[-1])
        self.assertEqual(verdict['invalid_version_count'], len(invalid))
        self.assertEqual(verdict['active_devices'], 25)
        # Invalid groups must also be excluded from the baseline, not just
        # from newest selection (six zero-rate groups would mask this alarm).
        self.run_sql("""SET ROLE anon;
          SELECT public.record_app_log_v2(p_event=>'sync.push.failed',p_level=>'error',
            p_device_id=>'version-6-1',p_app_version=>'1.5.156+611');
          SELECT public.record_app_log_v2(p_event=>'sync.push.failed',p_level=>'error',
            p_device_id=>'version-7-'||(1+(n-1)%3),
            p_app_version=>'0001.0005.0157-dev.1+612')
          FROM generate_series(1,9) AS n;""")
        self.assertEqual(self.check()['state'], 'ok', '10-event floor changed')
        self.run_sql("""SET ROLE anon;
          SELECT public.record_app_log_v2(p_event=>'sync.push.failed',p_level=>'fatal',
            p_device_id=>'version-7-3',p_app_version=>'0001.0005.0157-dev.1+612');""")
        verdict = self.check()
        self.assertEqual(verdict['state'], 'anomalous')
        self.assertEqual(verdict['baseline_median'], 40)
        self.assertEqual(verdict['error_devices'], 3)
        self.assertEqual(self.scalar('SELECT count(*) FROM net.fixture_posts;'), '1')
        saved = json.loads(self.scalar("SELECT value FROM public.telemetry_runtime_state WHERE key='error_rate_anomaly';"))
        self.assertEqual(saved, verdict)
        self.assertNotIn('untrusted-content-sentinel', json.dumps(saved))
        self.assertNotIn('untrusted-content-sentinel', self.scalar('SELECT body FROM net.fixture_posts;'))
        self.assertIn('storage.error_rate_versions.degraded invalid_version_count=6',
                      (self.fixture.root / 'server.log').read_text())
        # The INT boundary is valid, and the 25-device threshold is unchanged.
        self.run_sql("""SET ROLE anon;
          SELECT public.record_app_log_v2(p_event=>'sync.push.failed',p_level=>'warning',
            p_device_id=>'boundary-'||n,p_app_version=>'2147483647.0.0')
          FROM generate_series(1,24) AS n;""")
        self.assertEqual(self.check()['app_version'], versions[-1])
        self.run_sql("""SET ROLE anon;
          SELECT public.record_app_log_v2(p_event=>'sync.push.failed',p_level=>'warning',
            p_device_id=>'boundary-25',p_app_version=>'2147483647.0.0');""")
        self.assertEqual(self.check()['app_version'], '2147483647.0.0')
        self.run_sql("DELETE FROM public.app_logs WHERE app_version='2147483647.0.0';")
        # Invalid-only populations still publish an observable verdict.
        self.run_sql("DELETE FROM public.app_logs WHERE app_version IN ('1.5.156+611','0001.0005.0157-dev.1+612');")
        verdict = self.check()
        self.assertEqual(verdict['state'], 'insufficient_data')
        self.assertEqual(verdict['invalid_version_count'], 6)

    def test_notification_allocation_is_private_bounded_and_atomic(self):
        self.run_sql(f"INSERT INTO auth.users(id) VALUES ('{USER}'),('{OTHER}');"
                     f"INSERT INTO auth.sessions(id,user_id) VALUES ('{SESSION}','{USER}');")
        privileges = self.scalar("""SELECT bool_or(has_table_privilege(role,
          'public.sync_version_increment_ledger', privilege))
          FROM (VALUES ('anon'),('authenticated'),('service_role')) r(role)
          CROSS JOIN (VALUES ('SELECT'),('INSERT'),('UPDATE'),('DELETE')) p(privilege);""")
        self.assertEqual(privileges, 'f', 'untrusted callers still own ledger writes')
        _, error = self.run_sql(authenticated(f"""INSERT INTO public.sync_version_increment_ledger
          (request_id,user_id,applied_at) VALUES ('{REQUEST}','{USER}','infinity');"""), 3)
        self.assertIn('42501', error)
        # A valid authenticated account without a profile must allocate nothing.
        self.run_sql(authenticated(f"SELECT public.increment_sync_version('{USER}',gen_random_uuid()) FROM generate_series(1,25);"))
        self.assertEqual(self.scalar('SELECT count(*) FROM public.sync_version_increment_ledger;'), '0')
        # --through-170000 stops before the owner-bound endpoint exists.
        initialize = (f"public.{IDENTITY_RPC}('{USER}',0," if current_identity_contract(self.fixture)
                      else "public.initialize_own_sync_encryption(")
        self.run_sql(authenticated(
            f"SELECT * FROM {initialize}'AAAAAAAAAAAAAAAAAAAAAA==','opaque-verifier','opaque-nonce');"
        ))
        initial = int(self.scalar(f"SELECT sync_version FROM public.user_sync_profiles WHERE id='{USER}';"))
        call = f"SELECT public.increment_sync_version('{USER}','{REQUEST}');"
        self.run_sql(authenticated(call + call))
        self.assertEqual(self.scalar(f"SELECT sync_version FROM public.user_sync_profiles WHERE id='{USER}';"), str(initial + 1))
        self.assertEqual(self.scalar(f"SELECT isfinite(applied_at) AND applied_at BETWEEN now()-interval '1 minute' AND now() FROM public.sync_version_increment_ledger WHERE request_id='{REQUEST}';"), 't')
        # Legacy omitted/NULL requests still increment and allocate no receipt.
        self.run_sql(authenticated(f"SELECT public.increment_sync_version('{USER}'); SELECT public.increment_sync_version('{USER}',NULL);"))
        self.assertEqual(self.scalar(f"SELECT sync_version FROM public.user_sync_profiles WHERE id='{USER}';"), str(initial + 3))
        self.assertEqual(self.scalar('SELECT count(*) FROM public.sync_version_increment_ledger;'), '1')
        self.run_sql(authenticated(f"SELECT public.increment_sync_version('{USER}',gen_random_uuid());", platform='android'))
        self.assertEqual(self.scalar('SELECT count(*) FROM public.sync_version_increment_ledger;'), '1', 'lapsed account allocated a receipt')
        _, error = self.run_sql(authenticated(f"SELECT public.increment_sync_version('{OTHER}',gen_random_uuid());"), 3)
        self.assertIn('42501', error)
        # At capacity, exact replays succeed; new IDs cannot evict evidence.
        self.run_sql(f"""INSERT INTO public.sync_version_increment_ledger(request_id,user_id)
          SELECT gen_random_uuid(),'{USER}' FROM generate_series(1,4094);""")
        # One real transaction owns the last slot. A concurrent request must
        # fail admission, and rollback must leave that slot available.
        child = subprocess.Popen(self.fixture.args, stdin=subprocess.PIPE,
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                 text=True, bufsize=1)
        try:
            child.stdin.write(authenticated(
                f"BEGIN; SELECT public.increment_sync_version('{USER}',gen_random_uuid()); SELECT 'HELD';\n"))
            child.stdin.flush()
            readable, _, _ = select.select([child.stdout], [], [], 5)
            self.assertTrue(readable, 'notification transaction never acquired admission')
            # The VOID RPC contributes an empty output line before HELD.
            self.assertEqual(child.stdout.readline().strip(), '')
            self.assertEqual(child.stdout.readline().strip(), 'HELD')
            _, error = self.run_sql(authenticated(f"SELECT public.increment_sync_version('{USER}',gen_random_uuid());"), 3)
            self.assertIn('55P03', error)
            self.assertIn('sync_owner_busy', error)
            self.assertEqual(self.scalar('SELECT count(*) FROM public.sync_version_increment_ledger;'), '4095')
            child.stdin.write('ROLLBACK;\n')
            child.stdin.close()
            child.wait(timeout=5)
            self.assertEqual(child.returncode, 0)
        finally:
            if child.poll() is None:
                child.terminate()
                child.wait(timeout=3)
            child.stdout.close()
            child.stderr.close()
        self.run_sql(authenticated(f"SELECT public.increment_sync_version('{USER}',gen_random_uuid());"))
        initial += 1
        self.run_sql(authenticated(call))
        _, error = self.run_sql(authenticated(f"SELECT public.increment_sync_version('{USER}',gen_random_uuid());"), 3)
        self.assertIn('PT429', error)
        self.assertIn('sync_notification_capacity', error)
        self.assertIn('sync_notification_capacity', (self.fixture.root / 'server.log').read_text())
        self.assertEqual(self.scalar('SELECT count(*) FROM public.sync_version_increment_ledger;'), '4096')
        self.assertEqual(self.scalar(f"SELECT sync_version FROM public.user_sync_profiles WHERE id='{USER}';"), str(initial + 3))
        # Expiry does not depend on an entitled caller invoking the RPC.
        self.run_sql(f"UPDATE public.sync_version_increment_ledger SET applied_at=now()-interval '31 days' WHERE request_id<>'{REQUEST}';")
        command = self.scalar("SELECT command FROM cron.job WHERE jobname='unboundchat-sync-notification-expiry-v1';")
        self.assertTrue(command)
        self.run_sql(command)
        self.assertEqual(self.scalar('SELECT count(*) FROM public.sync_version_increment_ledger;'), '1')
        self.assertIn('sync.notification_expiry.observed removed=4095',
                      (self.fixture.root / 'server.log').read_text())
        # Force failure after ledger allocation: the profile and receipt must
        # roll back together, so a retry still applies exactly once.
        self.run_sql("""CREATE FUNCTION public.fixture_refuse_notification() RETURNS trigger
          LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'synthetic_notification_failure'; END $$;
          CREATE TRIGGER fixture_refuse_notification BEFORE UPDATE ON public.user_sync_profiles
          FOR EACH ROW EXECUTE FUNCTION public.fixture_refuse_notification();""")
        new_request = 'cccccccc-cccc-4ccc-8ccc-cccccccccccc'
        _, error = self.run_sql(authenticated(f"SELECT public.increment_sync_version('{USER}','{new_request}');"), 3)
        self.assertIn('synthetic_notification_failure', error)
        self.assertEqual(self.scalar('SELECT count(*) FROM public.sync_version_increment_ledger;'), '1')
        self.run_sql('DROP TRIGGER fixture_refuse_notification ON public.user_sync_profiles; DROP FUNCTION public.fixture_refuse_notification();')
        self.run_sql(authenticated(f"SELECT public.increment_sync_version('{USER}','{new_request}');"))
        self.assertEqual(self.scalar(f"SELECT sync_version FROM public.user_sync_profiles WHERE id='{USER}';"), str(initial + 4))
        # Repair historical forged timestamps without evicting live receipts.
        self.run_sql(f"UPDATE public.sync_version_increment_ledger SET applied_at='infinity' WHERE request_id='{REQUEST}';")
        self.run_sql(MIGRATION.read_text())
        self.assertEqual(self.scalar('SELECT bool_and(isfinite(applied_at) AND applied_at<=now()) FROM public.sync_version_increment_ledger;'), 't')


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--pg-bin', default=os.environ.get(
        'UNBOUND_PG_BIN', str(Path.home() / '.local/opt/pgsql16/bin')))
    parser.add_argument('--psql', default=os.environ.get('UNBOUND_PSQL') or shutil.which('psql'))
    parser.add_argument('--through-170000', action='store_true',
                        help='Prove 170000 independently of later migrations')
    args = parser.parse_args()
    assert args.psql, 'PG16 psql required'
    (ROOT / 'build').mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='bounds-pg.', dir=os.environ.get("TMPDIR", ROOT / "build")) as directory:
        descriptor = os.open(directory, os.O_RDONLY)
        previous = tempfile.tempdir
        try:
            tempfile.tempdir = f'/proc/{os.getpid()}/fd/{descriptor}'
            with contextlib.redirect_stdout(io.StringIO()):
                excluded = [path.name for path in (ROOT / 'supabase/migrations').glob('*.sql')
                            if args.through_170000 and path.name > MIGRATION.name]
                fixture = PostgresMigrationFixture(args.pg_bin, args.psql,
                                                   exclude_migrations=excluded)
                fixture.__enter__()
            try:
                BoundsRegression.fixture = fixture
                suite = unittest.defaultTestLoader.loadTestsFromTestCase(BoundsRegression)
                result = unittest.TextTestRunner(verbosity=2).run(suite)
            finally:
                fixture.close()
        finally:
            tempfile.tempdir = previous
            os.close(descriptor)
    print(f"Supabase migration chunk 3 regression: {'PASS' if result.wasSuccessful() else 'FAIL'} ({result.testsRun} tests)")
    return 0 if result.wasSuccessful() else 1


if __name__ == '__main__':
    sys.exit(main())
