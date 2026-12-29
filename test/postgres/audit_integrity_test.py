# SPDX-License-Identifier: MIT
"""Real PostgreSQL regression proof in a fresh database in a local test container.

Run: python3 test/postgres/audit_integrity_test.py --container <postgres-container>
The container must already exist. This test never installs or deploys anything.
Only its uniquely named synthetic database is removed on exit.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import subprocess
import time
import uuid

ROOT = Path(__file__).resolve().parents[2]
MIGRATIONS = ROOT / 'supabase/migrations'


def source(name):
    return (MIGRATIONS / name).read_text()


def table(text, name):
    start = text.index('CREATE TABLE IF NOT EXISTS ' + name + ' (')
    return text[start:text.index('\n);', start) + 3]


def function(text, name):
    start = text.index('CREATE OR REPLACE FUNCTION public.' + name + '(')
    return text[start:text.index('\n$$;', start) + 4]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--container', required=True)
    args = parser.parse_args()
    database = 'audit_integrity_' + uuid.uuid4().hex

    def sql(query, db=database):
        command = ['podman', 'exec', '-i', args.container, 'psql', '-X', '-A', '-t',
                   '-v', 'ON_ERROR_STOP=1', '-U', 'postgres', '-d', db]
        result = subprocess.run(command, input=query, text=True, capture_output=True,
                                timeout=30)
        if result.returncode:
            raise AssertionError(result.stderr)
        return result.stdout.strip()

    sql('CREATE DATABASE ' + database, 'postgres')
    try:
        sql("""DO $$ BEGIN
          IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname='anon') THEN CREATE ROLE anon; END IF;
          IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname='authenticated') THEN CREATE ROLE authenticated; END IF;
          IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname='service_role') THEN CREATE ROLE service_role; END IF;
        END $$;
        CREATE SCHEMA auth;
        CREATE TABLE auth.users(id UUID PRIMARY KEY);
        INSERT INTO auth.users VALUES ('11111111-1111-4111-8111-111111111111');
        """)
        sql(table(source('20250110_user_subscriptions.sql'), 'public.user_subscriptions'))
        hardening = source('20260719184200_revenuecat_writer_hardening.sql')
        start = hardening.index('ALTER TABLE public.user_subscriptions')
        sql(hardening[start:hardening.index(';', start) + 1])
        sql(table(hardening, 'public.revenuecat_webhook_events'))
        original_billing = function(source('20260719185000_revenuecat_product_catalog_alignment.sql'),
                                    'apply_revenuecat_subscription_snapshot')
        sql(original_billing)
        sql("""CREATE FUNCTION public.delay_old_snapshot() RETURNS trigger LANGUAGE plpgsql AS $$
          BEGIN
            IF NEW.revenuecat_observed_at_ms = 100 THEN PERFORM pg_sleep(2); END IF;
            RETURN NEW;
          END $$;
          CREATE TRIGGER delay_old BEFORE INSERT ON public.user_subscriptions
          FOR EACH ROW EXECUTE FUNCTION public.delay_old_snapshot();""")

        def snapshot(observed, event='NULL', timestamp='NULL', app='NULL', kind='NULL'):
            return "SELECT public.apply_revenuecat_subscription_snapshot(" + (
                "'11111111-1111-4111-8111-111111111111','customer','free',false,'none',"
                "NULL,NULL,false,NULL,now(),NULL,NULL,'production',"
                f"{app},{observed},{event},{timestamp},{kind});")

        def race():
            sql('TRUNCATE public.user_subscriptions, public.revenuecat_webhook_events;')
            with ThreadPoolExecutor(2) as pool:
                old = pool.submit(sql, "SET application_name='audit_billing_old';" + snapshot(100))
                deadline = time.monotonic() + 10
                while sql("SELECT count(*) FROM pg_stat_activity WHERE datname=current_database() "
                           "AND application_name='audit_billing_old' AND wait_event='PgSleep';") != '1':
                    if old.done() or time.monotonic() > deadline:
                        raise AssertionError('Old insert did not enter controlled race window')
                    time.sleep(.02)
                new = pool.submit(sql, snapshot(200))
                old.result()
                new.result()
            return sql('SELECT revenuecat_observed_at_ms FROM public.user_subscriptions;')

        assert race() == '100', 'Original function must reproduce stale first-write overwrite'
        print('RED proved: original concurrent first write stores the older snapshot')
        sql(source('20260908094100_billing_snapshot_account_lock.sql'))
        assert race() == '200', 'Corrected writer must preserve newest observation'
        assert sql(snapshot(150)) == 'stale'
        event_call = snapshot(300, "'event-1'", '300', "'app'", "'RENEWAL'")
        assert sql(event_call) == 'applied'
        assert sql(event_call) == 'duplicate'
        assert sql(snapshot(400, "'event-2'", '299', "'app'", "'RENEWAL'")) == 'stale'
        print('GREEN: concurrent first write, stale observation, event order and duplicate')

        sql(table(source('20250101000000_genesis_dashboard_sync_schema.sql'), 'public.app_logs'))
        expand = source('20260731000000_telemetry_v2_expand.sql')
        sql(expand[expand.index('ALTER TABLE public.app_logs'):expand.index('CREATE OR REPLACE FUNCTION')])
        sql('ALTER TABLE public.app_logs ADD COLUMN session_id TEXT;')
        sql(function(source('20260722120000_telemetry_rpc_expansion.sql'), 'record_app_log'))
        sql(function(source('20260802140000_telemetry_trail_field.sql'), 'record_app_log_v2'))
        v1 = "SELECT public.record_app_log('warning','app_log_warning',p_device_id=>'device-a') FROM generate_series(1,250);"
        v2 = "SELECT public.record_app_log_v2('test.audit.degraded','warning',p_device_id=>'device-a') FROM generate_series(1,251);"
        sql(v1 + v2)
        assert sql('SELECT count(*) FROM public.app_logs;') == '501'
        print('RED proved: original legacy and v2 calls bypass the shared device cap')
        sql(source('20260908094200_shared_telemetry_admission.sql'))
        sql('TRUNCATE public.app_logs, public.telemetry_ingest_counters;')
        sql(v1 + v2)
        assert sql('SELECT count(*) FROM public.app_logs;') == '500'
        assert sql("SELECT count FROM public.telemetry_ingest_counters WHERE scope='global';") == '500'
        sql("UPDATE public.telemetry_ingest_counters SET count=19999 WHERE scope='global';")
        sql("SELECT public.record_app_log('warning','app_log_warning',p_device_id=>'new-'||i) FROM generate_series(1,2) i;")
        assert sql('SELECT count(*) FROM public.app_logs;') == '501'
        sql('TRUNCATE public.app_logs, public.telemetry_ingest_counters;')
        sql("SELECT public.record_app_log('warning','app_log_warning') FROM generate_series(1,501);")
        assert sql('SELECT count(*) FROM public.app_logs;') == '500'
        sql('TRUNCATE public.app_logs, public.telemetry_ingest_counters;')
        duplicate = "SELECT public.record_app_log_v2('test.audit.degraded','warning',p_device_id=>'device-a',p_client_row_id=>'22222222-2222-4222-8222-222222222222');"
        assert sql(duplicate) == 'recorded'
        assert sql(duplicate) == 'duplicate'
        assert sql("SELECT count FROM public.telemetry_ingest_counters WHERE scope='global';") == '1'
        sql("INSERT INTO public.telemetry_runtime_state(key,value) VALUES ('measured','{\"app_logs_bytes\":999999999}'::jsonb) ON CONFLICT(key) DO UPDATE SET value=EXCLUDED.value;")
        sql("SELECT public.record_app_log('warning','app_log_warning',p_device_id=>'other');")
        assert sql('SELECT count(*) FROM public.app_logs;') == '1'
        assert sql("SELECT has_function_privilege('anon','public.admit_app_log(text)','EXECUTE');") == 'f'
        print('GREEN: mixed device cap, global cap with rotating IDs, null legacy ID, duplicate, capacity and helper privilege')
        sql((ROOT / 'test/postgres/free_tier_fixture.sql').read_text())
        for migration in [
            '20260722140000_free_tier_atomic_accounting.sql',
            '20260724150000_free_tier_configurable_global_ceilings.sql',
            '20260727122000_free_tier_request_cap.sql',
            '20260727130000_free_tier_naming_requests.sql',
        ]:
            sql(source(migration))
        request = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'
        reserve = "SELECT public.reserve_free_tier_request('" + request + "','11111111-1111-4111-8111-111111111111','" + 'a' * 64 + "');"
        sql(reserve)
        sql("UPDATE public.free_tier_request_reservations SET created_at=now()-interval '16 minutes';")
        assert sql('SELECT public.reap_stale_free_tier_reservations();') == '1'
        assert sql('SELECT messages_used FROM public.free_tier_usage;') == '0'
        print('RED proved: original reaper refunds uncertain provider work')
        sql('TRUNCATE public.free_tier_request_reservations, public.free_tier_usage, public.free_tier_client_usage, public.free_tier_global_usage;')
        sql(source('20260908095500_preserve_uncertain_proxy_charges.sql'))
        sql(reserve)
        assert sql("SELECT public.mark_free_tier_request_dispatched('" + request + "');") == 't'
        sql("UPDATE public.free_tier_request_reservations SET created_at=now()-interval '16 minutes';")
        assert sql('SELECT public.reap_stale_free_tier_reservations();') == '1'
        assert sql('SELECT messages_used FROM public.free_tier_usage;') == '1'
        assert sql('SELECT state FROM public.free_tier_request_reservations;') == 'fail_safe_charged'
        sql("SELECT public.settle_free_tier_request('" + request + "',true,0.01);")
        assert float(sql('SELECT total_cost_usd FROM public.free_tier_usage;')) == 0.01
        sql("SELECT public.settle_free_tier_request('" + request + "',true,0.01);")
        assert float(sql('SELECT total_cost_usd FROM public.free_tier_usage;')) == 0.01
        print('GREEN: durable dispatch, conservative cleanup and exact-once late settlement')
        print('PostgreSQL audit integrity tests passed')
    finally:
        sql('DROP DATABASE ' + database + ' WITH (FORCE)', 'postgres')


if __name__ == '__main__':
    main()
