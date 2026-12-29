#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Native PostgreSQL admission/retirement ordering and cap concurrency.

Uses an owned fresh socket-only full migration-chain fixture. External deletion
checkpoints are synthetic inputs, not hosted provider or release qualification.
Every success requires a real lock wait and ordered commit; timeout is failure.
"""
import argparse
import concurrent.futures
import json
import queue
import shutil
import subprocess
import threading
import time
from pathlib import Path

from postgres_migration_fixture import PostgresMigrationFixture

SERVICE = "SET request.jwt.claim.role='service_role'; SET ROLE service_role;"


def ownership_ordering(fixture):
    ARGS = fixture.args
    def run(sql, expected=0):
        return fixture.run(sql, expected)[0]
    class Held:
     def __init__(self,sql,prefix=''):
      self.p=subprocess.Popen(ARGS,stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True,bufsize=1)
      self.lines=queue.Queue()
      threading.Thread(target=lambda:[self.lines.put(x.strip()) for x in self.p.stdout],daemon=True).start()
      self.p.stdin.write(prefix+'BEGIN;'+sql+"SELECT 'HELD';\n");self.p.stdin.flush()
      deadline=time.monotonic()+5
      while time.monotonic()<deadline:
       try:
        if self.lines.get(timeout=0.1)=='HELD':return
       except queue.Empty:
        if self.p.poll() is not None:raise AssertionError(self.p.stderr.read())
      self.abort();raise AssertionError('no held boundary observed')
     def commit(self):
      self.p.stdin.write('COMMIT;\n');self.p.stdin.close();self.p.wait(timeout=5)
      assert self.p.returncode==0,self.p.stderr.read()
     def abort(self):
      if self.p.poll() is None:self.p.terminate();self.p.wait(timeout=3)

    def start(sql,name,prefix=''):
     p=subprocess.Popen(ARGS,stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
     p.stdin.write("SET application_name='"+name+"';SET statement_timeout='6s';"+prefix+sql);p.stdin.close()
     return p

    def lock_wait(p,name):
     deadline=time.monotonic()+3
     while time.monotonic()<deadline:
      assert p.poll() is None,('waiter finished before controlled owner release: '+p.stderr.read())
      if run("SELECT count(*) FROM pg_stat_activity WHERE application_name='"+name+"' AND wait_event_type='Lock'")=='1':return
      time.sleep(0.01)
     raise AssertionError('actual PostgreSQL lock wait not observed')

    def result(p,expected=0):
     p.wait(timeout=5)
     out=p.stdout.read().strip();err=p.stderr.read()
     assert p.returncode==expected,(out,err)
     return out,err

    def seed(i):
     u=f'11111111-1111-4111-8111-{i:012d}'
     sid=f'aaaaaaaa-aaaa-4aaa-8aaa-{i:012d}'
     run(f"INSERT INTO auth.users(id) VALUES ('{u}'); INSERT INTO auth.sessions(id,user_id) VALUES ('{sid}','{u}');")
     auth=f"SET request.jwt.claim.sub='{u}';SET request.jwt.claim.role='authenticated';SET request.jwt.claims='{{\"sub\":\"{u}\",\"role\":\"authenticated\",\"session_id\":\"{sid}\"}}';SET ROLE authenticated;"
     begin=f"SELECT operation_id FROM public.begin_account_deletion('{u}',md5('{u}')||md5('{u}'),'self','{u}','required','https://relay.fixture.test','fixture');"
     ssh=f"INSERT INTO public.user_ssh_authority(user_id,reset_generation,ciphertext,nonce) VALUES ('{u}',0,'opaque','nonce');"
     billing=f"SELECT public.apply_revenuecat_subscription_snapshot('{u}','{u}','free',false,'none',NULL,NULL,false,NULL,now(),NULL,NULL,'production','fixture-app',1800000000000,'event-{i}',1800000000000,'TRANSFER');"
     return u,auth,begin,ssh,billing

    for kind in ['ssh','billing']:
     for reverse in [False,True]:
      i=200+(10 if kind=='billing' else 0)+int(reverse)
      u,auth,begin,ssh,billing=seed(i)
      write=ssh if kind=='ssh' else billing
      writer_prefix=auth if kind=='ssh' else SERVICE
      held=Held(begin if reverse else write,SERVICE if reverse else writer_prefix)
      waiter=None
      try:
       name=f'fixture-{kind}-{reverse}'
       waiter=start(write if reverse else begin,name,writer_prefix if reverse else SERVICE)
       lock_wait(waiter,name)
       held.commit()
       if reverse and kind=='ssh':
        _,err=result(waiter,3)
        assert '55000' in err,err
        assert run(f"SELECT count(*) FROM public.user_ssh_authority WHERE user_id='{u}'")=='0'
       else:
        out,_=result(waiter)
        if reverse:
         assert out=='account_retired',out
         assert run(f"SELECT count(*) FROM public.revenuecat_webhook_events WHERE user_id='{u}'")=='0'
        else:
         assert run(f"SELECT count(*) FROM public.account_deletion_receipts WHERE user_id='{u}'")=='1'
       print('PASS',kind,'quiesce-before-write' if reverse else 'write-before-quiesce','actual lock wait, committed ordered result')
      finally:
       held.abort()
       if waiter and waiter.poll() is None:waiter.terminate();waiter.wait(timeout=3)

    # Auth row deletion is a separate owning boundary, protected by KEY SHARE.
    u,_,_,_,billing=seed(230)
    held=Held(f"DELETE FROM auth.sessions WHERE user_id='{u}'; DELETE FROM auth.users WHERE id='{u}';")
    waiter=None
    try:
     waiter=start(billing,'fixture-auth-retirement',SERVICE)
     lock_wait(waiter,'fixture-auth-retirement')
     held.commit()
     out,_=result(waiter)
     assert out=='account_retired',out
     print('PASS auth-row-delete-before-billing actual lock wait and retired result')
    finally:
     held.abort()
     if waiter and waiter.poll() is None:waiter.terminate();waiter.wait(timeout=3)


def concurrent_cap(fixture):
    fixture.run("DELETE FROM public.telemetry_ingest_counters; INSERT INTO public.telemetry_ingest_counters(scope,day,count) VALUES ('global',(pg_catalog.statement_timestamp() AT TIME ZONE 'UTC')::DATE,19999);")
    def record(index):
        return fixture.run(f"SELECT public.record_app_log_v2(p_event=>'sync.push.failed',p_level=>'warning',p_device_id=>'parallel-{index}');")[0]
    with concurrent.futures.ThreadPoolExecutor(max_workers=8) as executor:
        outcomes = list(executor.map(record, range(32)))
    assert outcomes.count('recorded') == 1, outcomes
    assert outcomes.count('quota_exceeded') == 31, outcomes
    actual, _ = fixture.run("SELECT count FROM public.telemetry_ingest_counters WHERE scope='global'; SELECT count(*) FROM public.telemetry_ingest_counters WHERE scope LIKE 'device:%'; SELECT count(*) FROM public.app_logs;")
    assert actual == '20000\n1\n1', actual
    print('PASS32 real concurrent public v2 RPCs: exactly1 admitted31 refused, cap20000, exactly1 device counter/row')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--pg-bin', type=Path, required=True)
    parser.add_argument('--psql', default=shutil.which('psql'))
    parser.add_argument('--keep', action='store_true')
    args = parser.parse_args()
    if not args.psql:
        parser.error('psql is required')
    with PostgresMigrationFixture(args.pg_bin, args.psql, args.keep) as fixture:
        ownership_ordering(fixture)
        concurrent_cap(fixture)


if __name__ == '__main__':
    main()
