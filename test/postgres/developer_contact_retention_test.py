#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Actual PG16 row ownership for bounded contact redaction and renewable holds.

Socket-only disposable cluster. Only hosted auth/storage/cron interfaces are
shimmed; no hosted cron execution or deployment is claimed. All application
migrations, row locks and transaction interleavings run on actual PostgreSQL.
"""
import argparse
import concurrent.futures
import queue
import shutil
import subprocess
import threading
import time
from pathlib import Path

from postgres_migration_fixture import PostgresMigrationFixture

SERVICE = "SET ROLE service_role;"
CONTACT = '11111111-1111-4111-8111-111111111111'


class Held:
    def __init__(self, fixture, sql):
        self.p = subprocess.Popen(fixture.args, stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                  text=True, bufsize=1)
        self.lines = queue.Queue()
        threading.Thread(target=lambda: [self.lines.put(s.strip())
                                         for s in self.p.stdout], daemon=True).start()
        self.p.stdin.write("BEGIN;" + SERVICE + sql + "SELECT 'HELD';\n")
        self.p.stdin.flush()
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            try:
                if self.lines.get(timeout=.1) == 'HELD':
                    return
            except queue.Empty:
                if self.p.poll() is not None:
                    raise AssertionError(self.p.stderr.read())
        self.abort()
        raise AssertionError('actual owned boundary was not reached')

    def commit(self):
        self.p.stdin.write('COMMIT;\n')
        self.p.stdin.close()
        self.p.wait(timeout=5)
        assert self.p.returncode == 0, self.p.stderr.read()

    def abort(self):
        if self.p.poll() is None:
            self.p.terminate()
            self.p.wait(timeout=3)


def qualify(fixture):
    def run(sql):
        return fixture.run(sql)[0]

    seed = f"INSERT INTO public.developer_contacts(id,created_at,reason,user_note) VALUES ('{CONTACT}',now()-interval '366 days','private reason','private note');"
    run(seed)
    held = Held(fixture, f"SELECT public.set_developer_contact_hold('{CONTACT}','support',now()+interval '90 days');")
    try:
        assert run(SERVICE + "SELECT public.purge_developer_contact_content();") == '0'
        held.commit()
        assert run(SERVICE + "SELECT public.purge_developer_contact_content();") == '0'
        assert run("SELECT user_note FROM public.developer_contacts;") == 'private note'
        print('PASS hold-before-purge actual SKIP LOCKED and committed live hold protects content')
    finally:
        held.abort()
    run(SERVICE + f"SELECT public.set_developer_contact_hold('{CONTACT}',NULL,NULL);")
    held = Held(fixture, "SELECT public.purge_developer_contact_content();")
    waiter = None
    try:
        waiter = subprocess.Popen(fixture.args, stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                  text=True)
        waiter.stdin.write("SET application_name='contact-hold-after-purge';SET statement_timeout='6s';" + SERVICE +
                           f"SELECT public.set_developer_contact_hold('{CONTACT}','legal',now()+interval '1 day');")
        waiter.stdin.close()
        deadline = time.monotonic() + 3
        while time.monotonic() < deadline:
            assert waiter.poll() is None, 'hold completed before owning purge release'
            if run("SELECT count(*) FROM pg_stat_activity WHERE application_name='contact-hold-after-purge' AND wait_event_type='Lock';") == '1':
                break
            time.sleep(.01)
        else:
            raise AssertionError('actual hold wait not observed')
        held.commit()
        waiter.wait(timeout=5)
        assert waiter.returncode == 3, waiter.stdout.read()
        assert '55000' in waiter.stderr.read()
        assert run("SELECT reason||':'||(user_note IS NULL)::text||':'||(content_purged_at IS NOT NULL)::text FROM public.developer_contacts;") == 'expired:true:true'
        print('PASS purge-before-hold actual row wait then terminal 55000, no resurrection')
    finally:
        held.abort()
        if waiter is not None and waiter.poll() is None:
            waiter.terminate()
            waiter.wait(timeout=3)

    run("INSERT INTO public.developer_contacts(created_at,reason,user_note) SELECT now()-interval '366 days','private','private' FROM generate_series(1,600);")
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        results = list(pool.map(lambda _: int(run(SERVICE + "SELECT public.purge_developer_contact_content();")), range(2)))
    assert sum(results) == 600 and all(0 <= n <= 500 for n in results), results
    assert run("SELECT count(*) FROM public.developer_contacts WHERE content_purged_at IS NOT NULL AND user_note IS NULL;") == '601'
    assert run(SERVICE + "SELECT public.purge_developer_contact_content();") == '0'
    print('PASS two actual concurrent purges bounded <=500 each, total600, idempotent zero retry')

    # Simulate a genuinely elapsed dated purpose, without a forever flag or
    # changing the original created_at. This is source-policy proof, not waiting
    # ninety real days on a hosted deployment.
    run(f"INSERT INTO public.developer_contacts(id,created_at,reason,user_note,hold_purpose,hold_set_at,hold_until) VALUES ('22222222-2222-4222-8222-222222222222',now()-interval '366 days','private','private','security',now()-interval '90 days',now()-interval '1 second');")
    assert run(SERVICE + "SELECT public.purge_developer_contact_content();") == '1'
    assert run("SELECT count(*) FROM cron.job WHERE jobname='unboundchat-developer-contact-retention-v1';") == '0'
    print('PASS actual expired purpose hold does not extend original365day clock; scheduler remains disabled')


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--pg-bin', default=str(Path.home() / '.local/opt/pgsql16/bin'))
    parser.add_argument('--psql', default=shutil.which('psql') or str(Path.home() / '.local/bin/psql'))
    parser.add_argument('--keep-fixture', action='store_true')
    args = parser.parse_args()
    with PostgresMigrationFixture(args.pg_bin, args.psql, keep=args.keep_fixture) as fixture:
        qualify(fixture)


if __name__ == '__main__':
    main()
