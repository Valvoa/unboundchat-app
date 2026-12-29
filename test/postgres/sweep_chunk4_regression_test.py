#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Socket-only PG16 regressions against the cumulative production migrations.

--before-fix reverts this lane's migration by excluding it from the chain.
All native data, sockets, logs and bytecode stay under the checkout.
"""
import argparse
import contextlib
import io
import json
import os
from pathlib import Path
import shutil
import tempfile

from audit_sync_owner_admission_test import HeldTransaction, OwnerFixture, SERVICE
from postgres_migration_fixture import PostgresMigrationFixture
from promo_grace_wipe_isolation_test import TABLES

ROOT = Path(__file__).resolve().parents[2]
MIGRATION = '20261106180000_wipe_and_alert_regressions.sql'


def seed_inventory(owner, user, auth):
    for table in reversed(TABLES):
        columns = 'user_id,sync_id,encrypted_data,nonce'
        values = f"'{user}','fixture','opaque','opaque'"
        if table in ('sync_messages', 'sync_tool_data'):
            columns += ',conversation_sync_id'
            values += ",'fixture'"
        if table == 'sync_agent_skill_files':
            columns += ',skill_sync_id'
            values += ",'fixture'"
        if table == 'sync_attachments':
            columns = columns.replace('encrypted_data', 'encrypted_metadata')
            columns += ',message_sync_id'
            values += ",'fixture'"
        if table == 'sync_cost_events':
            columns = 'user_id,sync_id,api_key_hash,model_id,cost,event_created_at'
            values = f"'{user}','fixture','synthetic','synthetic',0,now()"
        owner.run(auth + f'INSERT INTO public.{table}({columns}) VALUES({values});')


def wipe(owner):
    owner.enable_reset_build()
    # Populate every table for both entrypoints and an unaffected account.
    other, _, other_auth = owner.seed()
    seed_inventory(owner, other, other_auth)
    for direct in (True, False):
        user, _, auth = owner.seed()
        seed_inventory(owner, user, auth)
        key = owner.capability(user, auth)
        owner.run(auth + owner.publication(user, key, 'blob-fixture'))
        operation = (f"UPDATE public.user_sync_profiles SET encryption_salt='DELETED',"
                     f"is_deleted=true,sync_version=0 WHERE id='{user}';" if direct
                     else 'SELECT public.wipe_own_sync_data(NULL);')
        # Even the expanded inventory must remain atomic and account-scoped.
        held = HeldTransaction(owner.fixture, operation, auth)
        try:
            assert owner.run(f"SELECT count(*) FROM public.sync_tasks WHERE user_id='{user}';")[0] == '1'
            owner.busy(auth, "SELECT public.authorize_own_sync_blob_upload(0);")
            owner.run(other_auth + "SET lock_timeout='400ms'; UPDATE public.sync_tasks "
                      f"SET encrypted_data='changed',base_revision=revision WHERE user_id='{other}';")
        finally:
            held.close()  # rollback
        assert owner.run(f"SELECT reset_generation FROM public.user_sync_profiles WHERE id='{user}';")[0] == '0'
        assert owner.run(f"SELECT count(*) FROM public.sync_encryption_reset_guards WHERE user_id='{user}';")[0] == '0'
        output = owner.run(auth + operation)[0]
        remaining = {table: owner.run(f"SELECT count(*) FROM public.{table} WHERE user_id='{user}';")[0]
                     for table in TABLES}
        assert set(remaining.values()) == {'0'}, f'legacy={direct}, retained={remaining}'
        assert owner.run(f"SELECT reset_generation FROM public.user_sync_profiles WHERE id='{user}';")[0] == '1'
        assert owner.run(f"SELECT reset_generation FROM public.sync_session_reset_generations WHERE user_id='{user}';")[0] == '0'
        # Blob deletion stays with the durable cleanup owner, including storage.
        assert owner.run(f"SELECT count(*) FROM public.sync_blob_cleanup_jobs WHERE user_id='{user}' AND storage_key='{key}';")[0] == '1'
        assert owner.run(f"SELECT count(*) FROM public.sync_blob_upload_reservations WHERE user_id='{user}' AND storage_key='{key}';")[0] == '1'
        owner.run(auth + "SELECT public.authorize_own_sync_blob_upload(0);", 3)
        if direct:
            assert output == '', 'direct wipe must not disclose a reset capability'
            _, error = owner.run(auth + 'SELECT public.wipe_own_sync_data(NULL);', 3)
            assert 'already pending' in error
        else:
            result = json.loads(output)
            assert result['reset_nonce'] and result['reset_generation'] == 1
            retry = json.loads(owner.run(auth + f"SELECT public.wipe_own_sync_data('{result['reset_nonce']}');")[0])
            assert retry['reset_generation'] == 1
        for table in TABLES:
            assert owner.run(f"SELECT count(*) FROM public.{table} WHERE user_id='{other}';")[0] == '1'


def reset_alerts(owner):
    owner.run('TRUNCATE public.failure_proxy_buckets,public.failure_keys,'
              'public.failure_incidents,public.failure_alert_outbox;')


def bucket(owner, reason, outcome, n, operation='chat', status=5):
    owner.run("INSERT INTO public.failure_proxy_buckets(bucket_start,operation,reason,status_class,outcome,n) "
              f"VALUES(date_trunc('minute',now())-interval '1 minute','{operation}','{reason}',{status},'{outcome}',{n});")


def proxy(owner):
    for outcome, event in [('failure', 'failed'), ('unknown', 'timedOut')]:
        reset_alerts(owner)
        reasons = ['upstream_failed', 'upstream_http_error', 'stream_failed', 'stream_terminal']
        for reason in reasons:
            bucket(owner, reason, outcome, 3)
        bucket(owner, 'ok', 'success', 1, status=2)
        # Refusals and cancellations must never inflate the numerator/denominator.
        bucket(owner, 'model_invalid', 'refused', 1000, status=4)
        bucket(owner, 'cancelled', 'cancelled', 1000, status=0)
        owner.run(SERVICE + 'SELECT public.evaluate_failure_alerts(now());')
        incidents = json.loads(owner.run("SELECT coalesce(jsonb_agg(metrics),'[]') FROM public.failure_incidents WHERE recovered_at IS NULL;")[0])
        assert incidents, f'mixed {outcome} outage did not open an incident'
        assert all(m['event'] == f'proxy.chat.{event}' and m['traffic_class'] == 'admitted'
                   and m['failures'] == 3 and m['sample'] == 13 and m['successes'] == 1 for m in incidents)
        assert {m['error_code'] for m in incidents} == {r + '_5xx' for r in reasons}, 'reason diagnosis lost'
        assert owner.run("SELECT count(*) FROM public.failure_alert_outbox WHERE kind='opened';")[0] == '1'
        owner.run(SERVICE + 'SELECT public.evaluate_failure_alerts(now());')
        assert owner.run("SELECT count(*) FROM public.failure_alert_outbox WHERE kind='opened';")[0] == '1'
        owner.run(SERVICE + "SELECT public.evaluate_failure_alerts(now()+interval '61 minutes');")
        assert owner.run('SELECT count(*) FROM public.failure_incidents WHERE recovered_at IS NOT NULL;')[0] == '0', 'idle is not recovery'
        owner.run("INSERT INTO public.failure_proxy_buckets(bucket_start,operation,reason,status_class,outcome,n) "
                  "VALUES(date_trunc('minute',now())+interval '61 minutes','chat','ok',2,'success',1);")
        owner.run(SERVICE + "SELECT public.evaluate_failure_alerts(now()+interval '62 minutes');")
        assert owner.run('SELECT count(*) FROM public.failure_incidents WHERE recovered_at IS NOT NULL;')[0] == '4'
        assert owner.run("SELECT count(*) FROM public.failure_alert_outbox WHERE kind='recovered';")[0] == '1'
    # Five failures spread across reasons also trip the zero-success threshold.
    reset_alerts(owner)
    bucket(owner, 'upstream_failed', 'failure', 3)
    bucket(owner, 'stream_failed', 'failure', 2)
    owner.run(SERVICE + 'SELECT public.evaluate_failure_alerts(now());')
    assert owner.run('SELECT count(*)>0 FROM public.failure_incidents;')[0] == 't'
    # Traffic classes, operations and unknown/confirmed failures stay separate.
    for control in ('class', 'operation', 'outcome', 'excluded'):
        reset_alerts(owner)
        bucket(owner, 'upstream_failed', 'failure', 4)
        if control == 'class':
            bucket(owner, 'body_invalid', 'failure', 4, status=4)
        elif control == 'operation':
            bucket(owner, 'stream_failed', 'failure', 4, operation='naming')
        elif control == 'outcome':
            bucket(owner, 'upstream_timeout', 'unknown', 4, status=0)
        else:
            bucket(owner, 'cancelled', 'cancelled', 100, status=0)
            bucket(owner, 'global_limit', 'refused', 100, status=4)
        owner.run(SERVICE + 'SELECT public.evaluate_failure_alerts(now());')
        assert owner.run('SELECT count(*) FROM public.failure_incidents;')[0] == '0', control


def logs(owner, version, errors=0, affected=3, active=25):
    owner.run(f"""INSERT INTO public.app_logs(app_version,device_id,level,message)
      SELECT '{version}','{version}-device-'||n,'info','app_log_info' FROM generate_series(1,{active}) n;
      INSERT INTO public.app_logs(app_version,device_id,level,message)
      SELECT '{version}','{version}-device-'||(1+(n-1)%{affected}),'error','app_log_error'
      FROM generate_series(1,{errors}) n;""")


def check_anomaly(owner):
    verdict = json.loads(owner.run(SERVICE + 'SELECT public.check_app_logs_error_rate_anomaly();')[0])
    saved = json.loads(owner.run("SELECT value FROM public.telemetry_runtime_state WHERE key='error_rate_anomaly';")[0])
    assert verdict == saved, 'verdict was not persisted'
    assert owner.run("SELECT count(*) FROM net.sweep_posts WHERE body->>'message'='storage.error_rate_anomaly.degraded';")[0] == ('1' if verdict['state'] == 'anomalous' else '0')
    return verdict


def clear_logs(owner):
    owner.run('TRUNCATE public.app_logs,net.sweep_posts;')


def zero_baseline(owner):
    clear_logs(owner)
    logs(owner, '1.5.1')
    logs(owner, '1.5.2', errors=100)
    verdict = check_anomaly(owner)
    assert verdict['state'] == 'anomalous' and verdict['baseline_median'] == 0, verdict
    # Keep absolute, active-device, affected-device, event and baseline guards.
    for errors, affected, active, baseline, expected in [
        (10, 3, 1000, True, 'ok'), (100, 2, 25, True, 'ok'),
        (9, 3, 25, True, 'ok'), (100, 3, 24, True, 'ok'),
        (100, 3, 25, False, 'ok'), (10, 3, 25, True, 'anomalous')]:
        clear_logs(owner)
        if baseline:
            logs(owner, '1.5.1')
        logs(owner, '1.5.2', errors, affected, active)
        assert check_anomaly(owner)['state'] == expected
    for old_errors, expected in [(9, 'anomalous'), (200, 'ok')]:
        clear_logs(owner)
        logs(owner, '1.5.1', errors=old_errors, active=1000)
        logs(owner, '1.5.2', errors=10)
        assert check_anomaly(owner)['state'] == expected


def malformed_versions(owner):
    # Each malformed form independently used to abort the hourly job.
    for bad in ('1..5', '999999999999999999999.5.1', '1.99999999999999999999.1',
                '.1.5', '1.5.', 'v1.5.2', '1.5.2garbage', '1.5.2+bad'):
        clear_logs(owner)
        logs(owner, '1.5.9+1', errors=9, active=1000)
        logs(owner, '1.5.10+2', errors=100)
        logs(owner, bad, errors=100)
        verdict = check_anomaly(owner)
        assert verdict['app_version'] == '1.5.10+2' and verdict['state'] == 'anomalous', verdict
        assert verdict['baseline_median'] == 9, 'malformed version polluted baseline'
        assert verdict['invalid_version_count'] == 1, 'invalid sampled version count lost'
        assert owner.run(f"SELECT count(*) FROM public.app_logs WHERE app_version='{bad}';")[0] == '125'
        assert owner.run(f"SELECT count(*) FROM public.app_logs_error_rate_by_version WHERE app_version='{bad}';")[0] == '1'
    clear_logs(owner)
    logs(owner, '1..5', errors=100)
    assert check_anomaly(owner)['state'] == 'insufficient_data'
    for role in ('anon', 'authenticated'):
        assert owner.run(f"SELECT has_function_privilege('{role}','public.check_app_logs_error_rate_anomaly()','EXECUTE');")[0] == 'f'


def run_regressions(owner):
    failures = []
    owner.run("""CREATE TABLE IF NOT EXISTS net.sweep_posts(body jsonb);
      CREATE OR REPLACE FUNCTION net.http_post(url text,body jsonb DEFAULT '{}'::jsonb,
        params jsonb DEFAULT '{}'::jsonb,headers jsonb DEFAULT '{"Content-Type":"application/json"}'::jsonb,
        timeout_milliseconds integer DEFAULT 1000) RETURNS bigint LANGUAGE plpgsql AS $$ BEGIN
        INSERT INTO net.sweep_posts VALUES(body); RETURN 1; END $$;
      INSERT INTO public.telemetry_runtime_state(key,value) VALUES('sentry_ingest',
        '{"store_url":"synthetic","client_key":"synthetic"}')
        ON CONFLICT(key) DO UPDATE SET value=excluded.value;""")
    for name, test in [('chatapp-3bol2', wipe), ('chatapp-5bu3k', proxy),
                       ('chatapp-go5vy', zero_baseline), ('chatapp-avbfk', malformed_versions)]:
        try:
            test(owner)
            print(f'{name}: PASS')
        except AssertionError as error:
            failures.append(name)
            print(f'{name}: FAIL {error}')
    print(f'Sweep chunk4 PostgreSQL regressions: {4-len(failures)} passed, {len(failures)} failed')
    return failures


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--before-fix', action='store_true')
    args = parser.parse_args()
    pg_bin = os.environ.get('UNBOUND_PG_BIN', str(Path.home() / '.local/opt/pgsql16/bin'))
    psql = os.environ.get('UNBOUND_PSQL') or shutil.which('psql')
    assert psql, 'PG16 psql required'
    build = ROOT / 'build'
    build.mkdir(exist_ok=True)
    failures = []
    with tempfile.TemporaryDirectory(prefix='sweep-chunk4-pg.', dir=build) as directory:
        descriptor = os.open(directory, os.O_RDONLY)
        previous = tempfile.tempdir
        try:
            # Keep the Unix socket below its pathname limit in this long worktree.
            tempfile.tempdir = f'/proc/{os.getpid()}/fd/{descriptor}'
            with contextlib.redirect_stdout(io.StringIO()):
                fixture = PostgresMigrationFixture(pg_bin, psql, exclude_migrations=(MIGRATION,) if args.before_fix else ())
                fixture.__enter__()
            try:
                owner = OwnerFixture(fixture)
                failures = run_regressions(owner)
            finally:
                fixture.close()
        finally:
            tempfile.tempdir = previous
            os.close(descriptor)
    raise SystemExit(bool(failures))


if __name__ == '__main__':
    main()
