# SPDX-License-Identifier: MIT
"""Socket-only PG16 telemetry physical-retention regression; no hosted calls."""
import argparse
import contextlib
import io
import os
from pathlib import Path
import shutil
import select
import subprocess
import time
import sys
import tempfile

from postgres_migration_fixture import PostgresMigrationFixture

ROOT = Path(__file__).resolve().parents[2]
MIGRATION = '20261107010000_telemetry_time_partitions.sql'


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--pg-bin', default=os.environ.get('UNBOUND_PG_BIN', str(Path.home() / '.local/opt/pgsql16/bin')))
    parser.add_argument('--psql', default=os.environ.get('UNBOUND_PSQL') or shutil.which('psql'))
    parser.add_argument('--unfixed', action='store_true')
    args = parser.parse_args()
    (ROOT / 'build').mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='partition-pg.', dir=os.environ.get("TMPDIR", ROOT / "build")) as directory:
        descriptor = os.open(directory, os.O_RDONLY)
        previous = tempfile.tempdir
        tempfile.tempdir = f'/proc/{os.getpid()}/fd/{descriptor}'
        try:
            with contextlib.redirect_stdout(io.StringIO()):
                # Keep the baseline before this migration and any later replacements.
                excluded = [MIGRATION] + [
                    path.name for path in (ROOT / 'supabase/migrations').glob('*.sql')
                    if path.name > MIGRATION]
                fixture = PostgresMigrationFixture(args.pg_bin, args.psql, exclude_migrations=excluded)
                fixture.__enter__()
            try:
                def scalar(sql):
                    return fixture.run(sql)[0]
                # Catalog snapshots prove the swap preserves deployed privileges,
                # policies, triggers, columns, data and dependent view identities.
                scalar("""CREATE TABLE public.fixture_acl AS SELECT relacl::text,relrowsecurity FROM pg_class WHERE oid='public.app_logs'::regclass;
                  CREATE TABLE public.fixture_policies AS SELECT policyname,permissive,roles,cmd,qual,with_check FROM pg_policies WHERE tablename='app_logs';
                  CREATE TABLE public.fixture_views AS SELECT DISTINCT c.oid,c.relname FROM pg_depend d JOIN pg_rewrite r ON r.oid=d.objid JOIN pg_class c ON c.oid=r.ev_class WHERE d.refobjid='public.app_logs'::regclass AND c.relkind='v';
                  INSERT INTO public.app_logs(level,message,created_at,client_row_id,fields,session_id)
                  VALUES ('error','sync.push.failed',now()-interval '40 days','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','{"count":1}','session');
                  CREATE TABLE public.fixture_rows AS SELECT * FROM public.app_logs;""")
                if not args.unfixed:
                    scalar((ROOT / 'supabase/migrations' / MIGRATION).read_text())
                    assert scalar("SELECT count(*) FROM (SELECT to_jsonb(r) FROM public.fixture_rows r EXCEPT SELECT to_jsonb(l)-'received_at' FROM public.app_logs l) x;") == '0'
                    assert scalar("SELECT (relacl::text,relrowsecurity)=(SELECT relacl,relrowsecurity FROM public.fixture_acl) FROM pg_class WHERE oid='public.app_logs'::regclass;") == 't'
                    assert scalar("SELECT count(*) FROM ((SELECT policyname,permissive,roles,cmd,qual,with_check FROM pg_policies WHERE tablename='app_logs') EXCEPT TABLE public.fixture_policies) x;") == '0'
                    assert scalar("SELECT count(*) FROM ((TABLE public.fixture_policies) EXCEPT SELECT policyname,permissive,roles,cmd,qual,with_check FROM pg_policies WHERE tablename='app_logs') x;") == '0'
                assert scalar('SELECT bool_and(to_regclass(\'public.\'||relname)::oid=oid) FROM public.fixture_views;') == 't'
                if not args.unfixed:
                    print('Preserved views: ' + scalar("SELECT string_agg(relname,', ' ORDER BY relname) FROM public.fixture_views;"))
                    print('Reparsed functions: ' + scalar("SELECT string_agg(proname,', ' ORDER BY proname) FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace WHERE n.nspname='public' AND p.prosrc ILIKE '%app_logs%' AND p.prokind='f';"))
                if not args.unfixed:
                    # Admission must preserve buffered client event time while
                    # routing by server time. Existing wire RPCs have no client
                    # timestamp argument, so exercise their shared admission
                    # primitive and insert in one transaction.
                    assert scalar("""BEGIN;
                      SELECT public.admit_app_log('buffered-device');
                      WITH inserted AS (
                        INSERT INTO public.app_logs(level,message,created_at)
                        VALUES ('error','sync.push.failed',statement_timestamp()-interval '3 days')
                        RETURNING created_at,received_at,tableoid)
                      SELECT count(*) FROM inserted
                      WHERE TRUE
                        AND created_at=statement_timestamp()-interval '3 days'
                        AND received_at=statement_timestamp()
                        AND tableoid=('public.app_logs_d'||to_char(statement_timestamp() AT TIME ZONE 'UTC','YYYYMMDD'))::regclass;
                      COMMIT;""").splitlines() == ['admitted', '1']
                if not args.unfixed:
                    for role in ('anon', 'authenticated'):
                        _, error = fixture.run(f"SET ROLE {role}; INSERT INTO public.app_logs(level,message) VALUES ('error','sync.push.failed');", 3)
                        assert '42501' in error
                        # Even with an INSERT grant, RLS has no client policy.
                        _, error = fixture.run(f"BEGIN; GRANT INSERT ON public.app_logs TO {role}; SET ROLE {role}; INSERT INTO public.app_logs(level,message) VALUES ('error','sync.push.failed');", 3)
                        assert 'row-level security' in error
                    scalar("SELECT public.record_app_log('info','app_started',p_device_id=>'legacy-device');")
                    assert scalar("SELECT bool_and(created_at=received_at) FROM public.app_logs WHERE device_id='legacy-device';") == 't'
                # Lower the same production budget to bound disk/CPU: real heap,
                # index and TOAST allocation exceeds it, not a forged measurement.
                fill_sql = """UPDATE public.telemetry_runtime_state SET value='1048576' WHERE key='app_logs_budget_bytes';
                  ALTER TABLE public.app_logs DISABLE TRIGGER USER;
                  INSERT INTO public.app_logs(level,message,created_at,received_at,extra_data)
                  SELECT 'error','sync.push.failed',now()-interval '40 days',now()-interval '40 days',
                    (SELECT jsonb_object_agg(n::text,md5((i*100+n)::text)) FROM generate_series(1,80) n)
                  FROM generate_series(1,750) i;
                  ALTER TABLE public.app_logs ENABLE TRIGGER USER;"""
                if args.unfixed:
                    fill_sql = fill_sql.replace(',received_at,extra_data', ',extra_data').replace(
                        "now()-interval '40 days',now()-interval '40 days',",
                        "now()-interval '40 days',")
                scalar(fill_sql)
                command = scalar("SELECT command FROM cron.job WHERE jobname='unboundchat-app-logs-retention-v1';")
                # Old admission only consults this cron measurement.
                if args.unfixed:
                    scalar("UPDATE public.telemetry_runtime_state SET value=jsonb_build_object('app_logs_bytes',pg_total_relation_size('public.app_logs')) WHERE key='measured';")
                call = "SELECT public.record_app_log_v2('sync.push.failed','error',p_device_id=>'fixture-device');"
                assert scalar(call) == 'capacity_guard'
                scalar(command)
                assert scalar(call) == 'recorded', 'retention left physical allocation blocking admission: ' + scalar("SELECT value FROM public.telemetry_runtime_state WHERE key='measured';")
                if args.unfixed:
                    raise AssertionError('unfixed control unexpectedly passed')
                retry = "SELECT public.record_app_log_v2('sync.push.failed','error',p_device_id=>'fixture-device',p_client_row_id=>'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa');"
                assert scalar("SELECT count(*) FROM public.app_log_receipts WHERE client_row_id='aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';") == '0', 'expired receipts survived retention'
                assert scalar(retry) == 'recorded', 'expired replay must use normal admission'
                assert scalar(retry) == 'duplicate'
                scalar("UPDATE public.telemetry_runtime_state SET value='157286400' WHERE key='app_logs_budget_bytes';")
                # Simulate yesterday's accepted row in yesterday's partition;
                # today's retry must consult the shared ledger across partitions.
                scalar("""SELECT public.ensure_app_logs_day((statement_timestamp() AT TIME ZONE 'UTC')::date-1);
                  ALTER TABLE public.app_logs DISABLE TRIGGER USER;
                  UPDATE public.app_logs SET received_at=statement_timestamp()-interval '1 day'
                    WHERE client_row_id='aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
                  ALTER TABLE public.app_logs ENABLE TRIGGER USER;
                  UPDATE public.app_log_receipts SET received_at=statement_timestamp()-interval '1 day'
                    WHERE client_row_id='aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';""")
                assert scalar(retry) == 'duplicate'
                _, error = fixture.run("INSERT INTO public.app_logs(level,message,client_row_id) VALUES ('error','sync.push.failed','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa');", 3)
                assert '23505' in error
                _, error = fixture.run("UPDATE public.app_logs SET client_row_id='bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb' WHERE client_row_id='aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';", 3)
                assert '23505' in error and 'app_log_identity_immutable' in error
                _, error = fixture.run("UPDATE public.app_logs SET created_at=statement_timestamp()+interval '100 days' WHERE client_row_id='aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';", 3)
                assert '22023' in error and 'app_log_timestamp_immutable' in error
                # Simulate 70 days at fixed daily volume by aging receipts, then
                # running the real maintenance. Logical size plateaus at 31 days.
                scalar("TRUNCATE public.app_log_receipts;")
                for day in range(70):
                    scalar("""UPDATE public.app_log_receipts SET received_at=received_at-interval '1 day';
                      INSERT INTO public.app_log_receipts(id,client_row_id)
                      SELECT gen_random_uuid(),gen_random_uuid() FROM generate_series(1,10);""")
                    scalar(command)
                    count = int(scalar('SELECT count(*) FROM public.app_log_receipts;'))
                    assert count <= 310, (day, count)
                assert count == 310
                assert scalar("SELECT count(*) FROM public.app_log_receipts WHERE received_at < statement_timestamp()-interval '31 days';") == '0'
                # Expiry is also honored before the next cron sweep.
                scalar("UPDATE public.app_log_receipts SET received_at=statement_timestamp()-interval '32 days';")
                assert scalar(retry) == 'recorded'
                assert scalar(retry) == 'duplicate'
                # A missed cron leaves today's partition absent. Normal inserts
                # land safely in DEFAULT, stamped with server receive time.
                scalar("""DO $$ DECLARE part text := 'app_logs_d'||to_char(statement_timestamp() AT TIME ZONE 'UTC','YYYYMMDD');
                  BEGIN EXECUTE format('DROP TABLE public.%I',part); END $$;""")
                assert scalar(call) == 'recorded'
                assert scalar("SELECT pg_get_expr(adbin,adrelid) FROM pg_attrdef WHERE adrelid='public.app_logs'::regclass AND adnum=(SELECT attnum FROM pg_attribute WHERE attrelid='public.app_logs'::regclass AND attname='received_at');") == 'statement_timestamp()'
                assert scalar("SELECT count(*) FROM public.app_logs_default;") == '1'
                assert scalar("WITH x AS (INSERT INTO public.app_logs(level,message,created_at) VALUES ('error','sync.push.failed',date_trunc('day',statement_timestamp() AT TIME ZONE 'UTC') AT TIME ZONE 'UTC') RETURNING created_at) SELECT bool_and(created_at=date_trunc('day',statement_timestamp() AT TIME ZONE 'UTC') AT TIME ZONE 'UTC') FROM x;") == 't'
                for timestamp in ("NULL", "'infinity'", "'-infinity'", "statement_timestamp()+interval '6 minutes'", "statement_timestamp()+interval '100 days'", "statement_timestamp()-interval '40 days'"):
                    _, error = fixture.run(f"INSERT INTO public.app_logs(level,message,created_at) VALUES ('error','sync.push.failed',{timestamp});", 3)
                    assert '22023' in error and 'app_log_timestamp_invalid' in error
                # Inject pre-migration/bypassed rows to prove DEFAULT cleanup,
                # including invalid timestamps that cannot be cast to dates.
                scalar("""ALTER TABLE public.app_logs DISABLE TRIGGER USER;
                  INSERT INTO public.app_logs(level,message,created_at,received_at)
                  SELECT 'error','sync.push.failed',t,t FROM (VALUES
                    (now()-interval '40 days'),(NULL::timestamptz),
                    ('infinity'::timestamptz),('-infinity'::timestamptz),
                    (now()+interval '100 days')) x(t);
                  ALTER TABLE public.app_logs ENABLE TRIGGER USER;""")
                scalar(command)
                assert scalar('SELECT count(*) FROM public.app_logs_default;') == '0'
                assert scalar("SELECT count(*) FROM public.app_logs WHERE received_at IS NULL OR NOT isfinite(received_at) OR received_at<now()-interval '31 days' OR received_at>statement_timestamp();") == '0'
                assert scalar(call) == 'recorded'
                assert scalar("SELECT count(*) FROM pg_trigger WHERE tgrelid='public.app_logs'::regclass AND tgname='enforce_app_log_insert_budget';") == '1'
                assert 'storage.telemetry_retention.observed' in (fixture.root / 'server.log').read_text()
                assert scalar("SELECT bool_and(NOT has_table_privilege(role,relid,'SELECT,INSERT,UPDATE,DELETE')) FROM pg_partition_tree('public.app_logs') CROSS JOIN (VALUES ('anon'),('authenticated')) r(role) WHERE isleaf;") == 't'
                for view in scalar('SELECT relname FROM public.fixture_views;').splitlines():
                    scalar(f'SELECT * FROM public.{view} LIMIT 1;')
                assert scalar("SELECT public.app_logs_storage_bytes()=(SELECT sum(pg_total_relation_size(relid)) FROM pg_partition_tree('public.app_logs') WHERE isleaf);") == 't'
                # One uncommitted writer takes admission and grows real storage.
                # The contender must wait, then measure the committed allocation.
                scalar("UPDATE public.telemetry_runtime_state SET value=to_jsonb(public.app_logs_storage_bytes()+262144) WHERE key='app_logs_budget_bytes';")
                owner = subprocess.Popen(fixture.args, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                         stderr=subprocess.PIPE, text=True, bufsize=1)
                contender = None
                try:
                    owner.stdin.write("BEGIN; " + call + "\n")
                    owner.stdin.flush()
                    assert select.select([owner.stdout], [], [], 5)[0]
                    assert owner.stdout.readline().strip() == 'recorded'
                    owner.stdin.write("INSERT INTO public.app_logs(level,message,extra_data) SELECT 'error','sync.push.failed',(SELECT jsonb_object_agg(n::text,md5((i*100+n)::text)) FROM generate_series(1,80) n) FROM generate_series(1,750) i; SELECT 'HELD';\n")
                    owner.stdin.flush()
                    assert select.select([owner.stdout], [], [], 5)[0]
                    assert owner.stdout.readline().strip() == 'HELD'
                    contender = subprocess.Popen(fixture.args, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                                 stderr=subprocess.PIPE, text=True)
                    contender.stdin.write("SET application_name='telemetry-contender'; " + call)
                    contender.stdin.close()
                    deadline = time.monotonic() + 4
                    while scalar("SELECT count(*) FROM pg_stat_activity WHERE application_name='telemetry-contender' AND wait_event_type='Lock';") != '1':
                        assert time.monotonic() < deadline, 'contender did not wait for admission'
                        time.sleep(0.02)
                    owner.stdin.write('COMMIT;\n')
                    owner.stdin.close()
                    owner.wait(timeout=5)
                    contender.wait(timeout=5)
                    assert owner.returncode == contender.returncode == 0
                    assert contender.stdout.read().strip() == 'capacity_guard'
                finally:
                    for child in (owner, contender):
                        if child is not None:
                            if child.poll() is None:
                                child.terminate()
                                child.wait(timeout=5)
                            child.stdout.close()
                            child.stderr.close()
                print('Telemetry time partitions: PASS (retention recovery, 31-day dedup, bounded ledger, buffered event time, timestamp validation, missing-period inserts, migration preservation, RLS/grants)')
            finally:
                fixture.close()
        finally:
            tempfile.tempdir = previous
            os.close(descriptor)
    return 0


if __name__ == '__main__':
    sys.exit(main())
