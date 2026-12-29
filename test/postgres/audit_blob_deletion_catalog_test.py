#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Actual PostgreSQL16+ catalog/saga/issued-capability regression.

Runs only an owned socket-only cluster, with a fresh database and bounded
commands. Fixtures stop their owned cluster before cleanup.
Auth/storage/cron/net shims supply missing
hosted platform interfaces; row locks, transactions, tables and owning routines
are the actual cumulative migrations. External provider stages are synthetic
SQL inputs and a local file models a late PUT; this is no S3/Hermes qualification.

Example: python3 test/postgres/audit_blob_deletion_catalog_test.py \
  --pg-bin $HOME/.local/opt/pgsql16/bin
"""
import argparse
import hashlib
import json
import re
import shutil
import subprocess
import tempfile
from pathlib import Path

from postgres_migration_fixture import FixtureRecord, Postgres


def owning_saga(ROOT, ARGS):
    SERVICE="SET request.jwt.claim.role='service_role'; SET ROLE service_role;"
    def run(sql,expected=0):
     p=subprocess.run(ARGS,input=sql,text=True,capture_output=True,timeout=8)
     assert p.returncode==expected,(p.stdout,p.stderr)
     return p.stdout.strip(),p.stderr
    U='11111111-1111-4111-8111-000000000501'
    S='aaaaaaaa-aaaa-4aaa-8aaa-000000000501'
    KEY=U+'/fixture/v3/file.bin'
    run(f"INSERT INTO auth.users(id) VALUES ('{U}');INSERT INTO auth.sessions(id,user_id) VALUES ('{S}','{U}');")
    # Real authenticated admission; cryptographic payloads are synthetic test values.
    run(f"""INSERT INTO public.user_subscriptions(user_id,revenuecat_app_user_id,plan_id,is_pro,status,
     subscription_started_at,subscription_expires_at,auto_renew_enabled,current_store,billing_source,
     billing_verified_at,revenuecat_product_id,revenuecat_entitlement_id,revenuecat_environment,revenuecat_observed_at_ms)
     VALUES ('{U}','{U}','pro_monthly',true,'active',now()-interval '1 day',now()+interval '30 days',true,'play_store','revenuecat',now(),'pro_subscription:monthly-plan','UnboundChat Pro','production',1);""")
    AUTH=f"SET request.jwt.claim.sub='{U}'; SET request.jwt.claim.role='authenticated';SET request.jwt.claims='{{\"sub\":\"{U}\",\"role\":\"authenticated\",\"session_id\":\"{S}\"}}';SET ROLE authenticated;"
    run(AUTH+f"SELECT * FROM public.initialize_own_sync_encryption_v3('{U}',0,'AAAAAAAAAAAAAAAAAAAAAA==','AAAAAAAAAAAAAAAAAAAAAA==','AAAAAAAAAAAAAAAA');")
    out,_=run(AUTH+f"SELECT public.reserve_own_sync_blob_upload('{KEY}','{KEY}',NULL);")
    assert json.loads(out)['storageKey']==KEY
    print('PASS actual authenticated issued upload has durable reservation and job')
    out,_=run(SERVICE+f"SELECT operation_id FROM public.begin_account_deletion('{U}',md5('{U}')||md5('{U}'),'self','{U}','required','https://relay.fixture.test','fixture');")
    OP=out
    print('PASS actual seven-argument begin_account_deletion creates quiescing receipt')
    LEASE='dddddddd-dddd-4ddd-8ddd-dddddddddddd'
    run(SERVICE+f"SELECT operation_id FROM public.acquire_account_deletion_lease('{OP}','{LEASE}');")
    for old,new in [('quiescing','external_storage'),('external_storage','revenuecat'),('revenuecat','relational')]:
     run(SERVICE+f"SELECT operation_id FROM public.checkpoint_account_deletion('{OP}','{LEASE}','{old}','{new}','{{}}');")
    # External checkpoints here are synthetic SQL fixture inputs, not S3/RevenueCat/Hermes claims.
    print('PASS actual leased checkpoint calls reach relational ownership')
    out,_=run(SERVICE+f"SELECT public.delete_account_relational_data('{OP}','{LEASE}');")
    result=json.loads(out)
    assert result['complete'] is True,result
    out,_=run(SERVICE+f"SELECT public.account_deletion_relational_residuals('{OP}');")
    residuals=json.loads(out)
    assert all(v==0 for v in residuals.values()),residuals
    for table in ['sync_blob_cleanup_jobs','sync_blob_upload_reservations']:
     out,_=run(f"SELECT count(*) FROM public.{table} WHERE user_id='{U}';")
     assert out=='1',(table,out)
     assert table not in residuals,table
    print('PASS actual bounded purge and residual verification preserve both unknown-issued capability ledgers')
    # Native auth-row retirement/late object write qualification remains separate
    # from external Hermes terminal proof; no fake external proof is installed.
    run(f"DELETE FROM auth.sessions WHERE user_id='{U}'; DELETE FROM auth.users WHERE id='{U}';")
    out,err=run(AUTH+f"SELECT public.finalize_own_sync_blob_upload('{KEY}',0);",3)
    assert '42501' in err or 'PT409' in err,err
    print('PASS retired identity cannot finalize its previously issued upload')
    # Simulate the provider completing an already-issued PUT after first purge.
    # Its physical transport is unqualified; SQL debt and repeat-owned service work are actual.
    obj=ROOT/'synthetic-late-put-object';obj.write_bytes(b'fixture bytes')
    run(f"UPDATE public.sync_blob_upload_reservations SET put_horizon=now()-interval '1 second' WHERE user_id='{U}';UPDATE public.sync_blob_cleanup_jobs SET next_attempt=now() WHERE user_id='{U}';")
    out,_=run(SERVICE+"SELECT row_to_json(j) FROM public.claim_sync_blob_cleanup_jobs(100) j;")
    job=next(json.loads(x) for x in out.splitlines() if json.loads(x)['user_id']==U)
    obj.unlink()
    out,_=run(SERVICE+f"SELECT public.record_sync_blob_cleanup_attempt('{U}','{KEY}','{job['lease']}',true);")
    assert out=='t',out
    obj.write_bytes(b'later same fixture PUT')
    run(f"UPDATE public.sync_blob_cleanup_jobs SET next_attempt=now() WHERE user_id='{U}';")
    out,_=run(SERVICE+"SELECT row_to_json(j) FROM public.claim_sync_blob_cleanup_jobs(100) j;")
    job2=next(json.loads(x) for x in out.splitlines() if json.loads(x)['user_id']==U)
    assert job2['lease']!=job['lease']
    obj.unlink()
    run(SERVICE+f"SELECT public.record_sync_blob_cleanup_attempt('{U}','{KEY}','{job2['lease']}',true);")
    out,_=run(f"SELECT attempt_count FROM public.sync_blob_cleanup_jobs WHERE user_id='{U}';")
    assert out=='2',out
    print('PASS unknown issued PUT debt survives retirement and two successful owned purge attempts; neither success discharges unknown lifetime')
    run('CREATE TABLE public.fixture_unknown_owner(user_id uuid);')
    out,err=run(SERVICE+'SELECT public.assert_account_deletion_catalog_allowlist();',3)
    assert 'unallowlisted_user_table' in err and 'fixture_unknown_owner' in err,err
    run('DROP TABLE public.fixture_unknown_owner;')
    print('PASS unrelated new owned table still fails catalog guard closed')


def ordering(ROOT, ARGS):
    import threading, queue, time
    SERVICE="SET request.jwt.claim.role='service_role'; SET ROLE service_role;"
    def run(sql, expected=0):
     p=subprocess.run(ARGS,input=sql,text=True,capture_output=True,timeout=8)
     assert p.returncode==expected,p.stderr
     return p.stdout.strip()
    class Held:
     def __init__(self,sql,prefix=''):
      self.p=subprocess.Popen(ARGS,stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True,bufsize=1)
      self.lines=queue.Queue()
      threading.Thread(target=lambda:[self.lines.put(x.strip()) for x in self.p.stdout],daemon=True).start()
      self.p.stdin.write(prefix+'BEGIN;'+sql+"SELECT 'HELD';\n");self.p.stdin.flush()
      self.boundary('HELD')
     def boundary(self,marker):
      deadline=time.monotonic()+5
      while time.monotonic()<deadline:
       try:
        if self.lines.get(timeout=0.1)==marker:return
       except queue.Empty:
        if self.p.poll() is not None:raise AssertionError(self.p.stderr.read())
      self.abort();raise AssertionError('no transaction boundary observed: '+marker)
     def commit(self):
      # The retry starts only after PostgreSQL acknowledges the owner's COMMIT.
      self.p.stdin.write("COMMIT;SELECT 'COMMITTED';\n");self.p.stdin.close()
      self.boundary('COMMITTED');self.p.wait(timeout=5)
      assert self.p.returncode==0,self.p.stderr.read()
     def abort(self):
      if self.p.poll() is None:self.p.terminate();self.p.wait(timeout=3)

    def fixture(i):
     u=f'11111111-1111-4111-8111-{i:012d}'
     sid=f'aaaaaaaa-aaaa-4aaa-8aaa-{i:012d}'
     key=u+'/fixture/v3/file.bin'
     run(f"INSERT INTO auth.users(id) VALUES ('{u}');INSERT INTO auth.sessions(id,user_id) VALUES ('{sid}','{u}');")
     run(f"""INSERT INTO public.user_subscriptions(user_id,revenuecat_app_user_id,plan_id,is_pro,status,
     subscription_started_at,subscription_expires_at,auto_renew_enabled,current_store,billing_source,
     billing_verified_at,revenuecat_product_id,revenuecat_entitlement_id,revenuecat_environment,revenuecat_observed_at_ms)
     VALUES ('{u}','{u}','pro_monthly',true,'active',now()-interval '1 day',now()+interval '30 days',true,'play_store','revenuecat',now(),'pro_subscription:monthly-plan','UnboundChat Pro','production',1);""")
     auth=f"SET request.jwt.claim.sub='{u}';SET request.jwt.claim.role='authenticated';SET request.jwt.claims='{{\"sub\":\"{u}\",\"role\":\"authenticated\",\"session_id\":\"{sid}\"}}';SET ROLE authenticated;"
     run(auth+f"SELECT * FROM public.initialize_own_sync_encryption_v3('{u}',0,'AAAAAAAAAAAAAAAAAAAAAA==','AAAAAAAAAAAAAAAAAAAAAA==','AAAAAAAAAAAAAAAA');")
     begin=f"SELECT operation_id FROM public.begin_account_deletion('{u}',md5('{u}')||md5('{u}'),'self','{u}','required','https://relay.fixture.test','fixture');"
     reserve=f"SELECT public.reserve_own_sync_blob_upload('{key}','{key}',NULL);"
     return u,auth,begin,reserve

    u,auth,begin,reserve=fixture(700)
    held=Held(reserve,auth)
    try:
     op=run(SERVICE+begin)
     lease='cccccccc-cccc-4ccc-8ccc-cccccccccccc'
     run(SERVICE+f"SELECT operation_id FROM public.acquire_account_deletion_lease('{op}','{lease}');")
     for old,new in [('quiescing','external_storage'),('external_storage','revenuecat'),('revenuecat','relational')]:
      run(SERVICE+f"SELECT operation_id FROM public.checkpoint_account_deletion('{op}','{lease}','{old}','{new}','{{}}');")
     purge=SERVICE+f"SELECT public.delete_account_relational_data('{op}','{lease}');"
     # Owner admission is NOWAIT: contention must refuse without purging, not
     # park a waiter. HELD keeps the admitted upload open until this assertion.
     p=subprocess.run(ARGS,input="SET statement_timeout='2s';"+purge,text=True,capture_output=True,timeout=5)
     assert p.returncode==3 and '55P03' in p.stderr and 'sync_owner_busy' in p.stderr and '57014' not in p.stderr,(p.stdout,p.stderr)
     assert held.p.poll() is None,'owner exited before controlled release'
     for table,column in [('user_sync_profiles','id'),('user_subscriptions','user_id')]:
      assert run(f"SELECT count(*) FROM public.{table} WHERE {column}='{u}';")=='1'
     for table in ['sync_blob_cleanup_jobs','sync_blob_upload_reservations']:
      assert run(f"SELECT count(*) FROM public.{table} WHERE user_id='{u}';")=='0'
     held.commit()
     for table in ['sync_blob_cleanup_jobs','sync_blob_upload_reservations']:
      assert run(f"SELECT count(*) FROM public.{table} WHERE user_id='{u}';")=='1'
     out=run(purge)
     assert json.loads(out)['complete'] is True,out
     residual=json.loads(run(SERVICE+f"SELECT public.account_deletion_relational_residuals('{op}');"))
     assert all(v==0 for v in residual.values()),residual
     for table in ['sync_blob_cleanup_jobs','sync_blob_upload_reservations']:
      assert run(f"SELECT count(*) FROM public.{table} WHERE user_id='{u}';")=='1'
     print('PASS foundation reserve-before-quiesce: purge refuses55P03 while owner held; retry after acknowledged commit preserves both capability ledgers')
    finally:
     held.abort()

    u,auth,begin,reserve=fixture(701)
    held=Held(begin,SERVICE)
    try:
     held.commit()
     p=subprocess.run(ARGS,input=auth+reserve,text=True,capture_output=True,timeout=5)
     assert p.returncode==3 and '42501' in p.stderr,(p.stdout,p.stderr)
     assert run(f"SELECT count(*) FROM public.sync_blob_upload_reservations WHERE user_id='{u}';")=='0'
     print('PASS foundation quiesce-before-reserve: committed deletion authority refuses fresh capability and allocates no debt')
    finally:held.abort()

    run('CREATE TABLE public.fixture_unknown_fk_only(owner_uuid uuid REFERENCES auth.users(id));')
    p=subprocess.run(ARGS,input=SERVICE+'SELECT public.assert_account_deletion_catalog_allowlist();',text=True,capture_output=True,timeout=5)
    assert p.returncode==3 and 'unallowlisted_auth_user_table' in p.stderr and 'fixture_unknown_fk_only' in p.stderr,p.stderr
    run('DROP TABLE public.fixture_unknown_fk_only;')
    print('PASS foundation FK-only unknown table still fails catalog guard closed')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pg-bin", type=Path, required=True)
    parser.add_argument("--psql", default=shutil.which("psql"))
    parser.add_argument("--keep", action="store_true", help="Keep synthetic logs after stopping")
    args = parser.parse_args()
    if not args.psql:
        parser.error("psql is required")
    repo = Path(__file__).resolve().parents[2]
    record = FixtureRecord()
    postgres = Postgres(record)
    root = Path(tempfile.mkdtemp(prefix="unboundchat-blob-deletion-test-"))
    socket = root / "socket"
    socket.mkdir(mode=0o700)
    data = root / "data"
    def command(command_args, log):
        with (root / log).open("w") as output:
            subprocess.run(command_args, stdout=output, stderr=subprocess.STDOUT,
                           timeout=postgres.command_timeout(20), check=True)
    try:
        record.bind(root, data)
        command([str(args.pg_bin / "initdb"), "-D", str(data), "-U", "synthetic_owner",
                 "--auth=trust", "--no-locale"], "init.log")
        postgres.start(args.pg_bin, root, data, socket)
        pg_args = [args.psql, "-h", str(socket), "-U", "synthetic_owner", "-d", "postgres",
                   "-X", "-q", "-A", "-t", "-v", "ON_ERROR_STOP=1", "-v", "VERBOSITY=verbose"]
        # Reuse the reviewed platform-only contract of the retained PGlite test.
        fixture = (repo / "supabase/functions/delete-user/blob_cleanup_allowlist_test.ts").read_text()
        base = re.search(r"const platform = `(.*?)`;", fixture, re.S).group(1)
        helper = (repo / "supabase/functions/_shared/pglite_migration_test_helper.ts").read_text()
        extension = re.search(r"const PGLITE_PLATFORM_EXTENSION_SHIM = `(.*?)`;", helper, re.S).group(1)
        platform = root / "platform.sql"
        platform.write_text("CREATE SCHEMA extensions; CREATE EXTENSION pgcrypto WITH SCHEMA extensions;\n" + base + extension)
        command(pg_args + ["-f", str(platform)], "platform.log")
        files = sorted((repo / "supabase/migrations").glob("*.sql"))
        assert files, "empty migration chain"
        for migration in files:
            source = migration.read_text()
            snapshot = root / migration.name
            snapshot.write_text(source.replace("CREATE EXTENSION IF NOT EXISTS pg_cron;", "-- platform shim")
                               .replace("CREATE EXTENSION IF NOT EXISTS pg_net;", "-- platform shim"))
            command(pg_args + ["-f", str(snapshot)], migration.name + ".log")
            print("APPLY", migration.name, hashlib.sha256(source.encode()).hexdigest())
        print("PASS full cumulative source migrations", len(files))
        owning_saga(root, pg_args)
        ordering(root, pg_args)
    finally:
        postgres.close(root, data, args.keep)


if __name__ == "__main__":
    main()
