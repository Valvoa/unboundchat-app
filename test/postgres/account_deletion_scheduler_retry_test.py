#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Native PG16 regression for pre-lease scheduler starvation (chatapp-oc4ki).

Only the platform interfaces are shimmed; selections, lease rejection, repair,
row locks and permissions execute the cumulative repository migrations.
"""
import contextlib
import io
import json
import os
from pathlib import Path
import select
import shutil
import subprocess
import tempfile

from postgres_migration_fixture import PostgresMigrationFixture

ROOT = Path(__file__).resolve().parents[2]
SERVICE = "SET request.jwt.claim.role='service_role';"
TOKEN = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'


def identifier(n):
    return f'00000000-0000-4000-8000-{n:012d}'


class Fixture(PostgresMigrationFixture):
    def __init__(self):
        super().__init__(os.environ.get('UNBOUND_PG_BIN', str(
            Path.home() / '.local/opt/pgsql16/bin')),
            os.environ.get('UNBOUND_PSQL') or shutil.which('psql'))
        # Keep both native artifacts and the short Unix socket path in-worktree.
        short = Path(tempfile.mkdtemp(prefix='p', dir=ROOT / 'build'))
        short.rmdir()
        self.root.rename(short)
        self.root = short
        self.data = short / 'data'
        self.socket = short / 'socket'
        self.args[2] = str(self.socket)


def rows(db, sql):
    return json.loads(db.run(SERVICE +
        f"SELECT coalesce(json_agg(t),'[]'::json) FROM ({sql}) t;")[0])


def due(db):
    return [row['operation_id'] for row in rows(db,
        'SELECT operation_id FROM public.list_due_account_deletions()')]


def regression(db):
    db.run("""
      INSERT INTO public.account_deletion_receipts
        (user_id,operation_id,capability_hash,status,caller_kind,actor_user_id,
         quiesce_until,updated_at,hermes_policy,hermes_target_origin,
         hermes_inventory_baseline_id,hermes_verified,hermes_inventory_version,
         hermes_expected_token_count,hermes_expected_gateway_count,
         hermes_started_at_ms,hermes_verified_at_ms,attempt_count)
      SELECT ('00000000-0000-4000-8000-'||lpad(n::text,12,'0'))::uuid,
        ('00000000-0000-4000-8000-'||lpad(n::text,12,'0'))::uuid,
        lpad(n::text,64,'0'),'auth','self',
        ('00000000-0000-4000-8000-'||lpad(n::text,12,'0'))::uuid,
        now()-interval '1 hour',now()-interval '1 hour'*(20-n),
        'required','https://relay.example.test','baseline-v1',true,1,
        0,0,1000,2000,100
      FROM generate_series(1,6) n;
    """)
    snapshot = rows(db, 'SELECT * FROM public.account_deletion_receipts ORDER BY operation_id')
    assert due(db) == [identifier(n) for n in range(1,6)]
    for n in range(1,6):
        _, error = db.run(SERVICE + f"SELECT * FROM public.acquire_account_deletion_lease('{identifier(n)}','{TOKEN}');", expected=3)
        assert 'hermes_auth_not_ready' in error
    assert rows(db, 'SELECT * FROM public.account_deletion_receipts ORDER BY operation_id') == snapshot
    assert due(db) == [identifier(6)], 'pre-lease failures starve newer receipts'
    assert due(db) == [], 'selected receipts must wait five minutes'
    attempts = 'private.account_deletion_scheduler_attempts'
    assert rows(db, f"SELECT count(*) AS n FROM {attempts} WHERE next_attempt_at-last_selected_at=interval '5 minutes'") == [{'n': 6}]

    # Move the scheduler clock only, leaving saga progress and authorization intact.
    db.run(f"UPDATE {attempts} SET last_selected_at=now()-interval '6 minutes',next_attempt_at=now()-interval '1 minute';")
    assert due(db) == [identifier(n) for n in range(1,6)]
    assert due(db) == [identifier(6)]
    assert rows(db, 'SELECT * FROM public.account_deletion_receipts ORDER BY operation_id') == snapshot
    # Qualifying exact historical authority repairs the real lease rejection.
    db.run(SERVICE + f"""SELECT public.record_account_deletion_hermes_frozen_authority(
      '{identifier(1)}','{identifier(1)}','bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb',
      'https://relay.example.test','baseline-v1','{TOKEN}',
      'synthetic-scheduler-qualification',true,0,0,1000,2000);
      UPDATE {attempts} SET last_selected_at=now()-interval '6 minutes',
        next_attempt_at=now()-interval '1 minute' WHERE operation_id='{identifier(1)}';""")
    assert due(db) == [identifier(1)]  # No attempt-count cutoff, even at 100.
    leased = rows(db, f"SELECT attempt_count,lease_token FROM public.acquire_account_deletion_lease('{identifier(1)}','{TOKEN}')")
    assert leased == [{'attempt_count': 101, 'lease_token': TOKEN}]
    assert rows(db, f"SELECT operation_id FROM public.acquire_account_deletion_lease('{identifier(1)}','{identifier(99)}')") == []
    print('PASS real pre-lease rejection yields to newer work; bounded retries and operator repair preserve fencing')

    for role in ('anon', 'authenticated', 'service_role'):
        assert rows(db, f"SELECT has_function_privilege('{role}','public.list_due_account_deletions()','EXECUTE') AS allowed") == [{'allowed': role == 'service_role'}]
        assert rows(db, f"SELECT has_table_privilege('{role}','{attempts}','SELECT,INSERT,UPDATE,DELETE') AS allowed") == [{'allowed': False}]
    _, error = db.run("SET request.jwt.claim.role='authenticated'; SELECT * FROM public.list_due_account_deletions();", expected=3)
    assert 'service_role_required' in error

    # Deletion RPCs are service_role only, read from one catalog snapshot. The
    # coalesce keeps a NULL proacl (the default ACL) visible as a PUBLIC grant.
    # False: anon/authenticated are already checked on every overload in leases().
    deletion_rpcs = {
        'public.begin_account_deletion(uuid,text,text,uuid)': True,
        'public.begin_account_deletion(uuid,text,text,uuid,text,text,text)': True,
        'public.acquire_account_deletion_lease(uuid,uuid)': True,
        'public.checkpoint_account_deletion(uuid,uuid,text,text,jsonb)': False,
        'public.delete_account_relational_data(uuid,uuid)': False,
        'public.account_deletion_relational_residuals(uuid)': True,
        'public.bind_account_deletion_hermes_required(uuid,uuid,text,uuid,uuid,text,text)': False,
        'public.checkpoint_account_deletion_hermes(uuid,uuid,uuid,uuid,text,boolean,integer,bigint,bigint,bigint,bigint,text,uuid)': True,
        'public.assert_account_deletion_auth_ready(uuid,uuid)': True,
    }
    values = ','.join(f"('{sig}',{str(clients).lower()})" for sig, clients in deletion_rpcs.items())
    grants = rows(db, f"""SELECT sig,
        CASE WHEN clients THEN has_function_privilege('anon',sig,'EXECUTE') END AS anon,
        CASE WHEN clients THEN has_function_privilege('authenticated',sig,'EXECUTE') END AS authenticated,
        has_function_privilege('service_role',sig,'EXECUTE') AS service_role,
        (SELECT count(*) FROM pg_proc p, aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a
          WHERE p.oid=sig::regprocedure AND a.grantee=0) AS public_entries
      FROM (VALUES {values}) v(sig,clients)""")
    assert len(grants) == 9 and {row['sig'] for row in grants} == set(deletion_rpcs), grants
    for row in grants:
        sig = row['sig']
        assert row['service_role'] is True, f'service_role lacks EXECUTE on {sig}'
        assert row['public_entries'] == 0, f'PUBLIC has an ACL entry on {sig}'
        if deletion_rpcs[sig]:
            for role in ('anon', 'authenticated'):
                assert row[role] is False, f'{role} has EXECUTE on {sig}'
    print(f'PASS service_role-only EXECUTE on {len(grants)} account-deletion RPCs; '
          f'anon/authenticated checked here on {sum(deletion_rpcs.values())}')

    # Existing eligibility predicates still exclude active/unknown leases,
    # quiescing and terminal rows, but accept an expired lease.
    db.run(f"""UPDATE {attempts} SET last_selected_at=now()-interval '6 minutes',next_attempt_at=now()-interval '1 minute';
      UPDATE public.account_deletion_receipts SET lease_token='{TOKEN}',lease_expires_at=now()+interval '1 hour' WHERE operation_id='{identifier(2)}';
      UPDATE public.account_deletion_receipts SET lease_token='{TOKEN}',lease_expires_at=NULL WHERE operation_id='{identifier(3)}';
      UPDATE public.account_deletion_receipts SET quiesce_until=now()+interval '1 hour' WHERE operation_id='{identifier(4)}';
      UPDATE public.account_deletion_receipts SET status='completed',completed_at=now(),expires_at=now()+interval '30 days' WHERE operation_id='{identifier(5)}';
      UPDATE public.account_deletion_receipts SET lease_token='{TOKEN}',lease_expires_at=now()-interval '1 minute' WHERE operation_id='{identifier(6)}';""")
    assert due(db) == [identifier(6)]
    db.run(f"DELETE FROM public.account_deletion_receipts WHERE operation_id='{identifier(5)}';")
    assert rows(db, f"SELECT count(*) AS n FROM {attempts} WHERE operation_id='{identifier(5)}'") == [{'n': 0}]
    print('PASS restricted privileges, eligibility, unchanged receipts and cascading scheduler cleanup')

    # Hold a selection transaction open. A second database connection must skip
    # its locked receipts, and subsequent calls must honor the committed delay.
    db.run(f"""UPDATE public.account_deletion_receipts SET lease_token=NULL,lease_expires_at=NULL,quiesce_until=now()-interval '1 hour';
      DELETE FROM {attempts};""")
    child = subprocess.Popen(db.args, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                             stderr=subprocess.PIPE, text=True)
    try:
        child.stdin.write(SERVICE + "BEGIN; SELECT count(*) FROM public.list_due_account_deletions();\n")
        child.stdin.flush()
        assert select.select([child.stdout], [], [], 8)[0], 'selection did not finish'
        assert child.stdout.readline().strip() == '5'
        assert due(db) == []
        child.stdin.write('COMMIT;\n')
        child.stdin.flush()
        _, error = child.communicate(timeout=8)
        assert child.returncode == 0, error
        assert due(db) == []
    finally:
        if child.poll() is None:
            child.kill()
            child.communicate(timeout=8)
    print('PASS overlapping selectors skip locked receipts and do not duplicate selections')


def main():
    (ROOT / 'build').mkdir(exist_ok=True)
    # The base fixture initially creates a directory before it is shortened.
    tempfile.tempdir = str(ROOT / 'build')
    fixture = Fixture()
    try:
        with contextlib.redirect_stdout(io.StringIO()):
            fixture.__enter__()
        regression(fixture)
    finally:
        fixture.close()
    print('PASS account deletion scheduler retry regression (native PostgreSQL 16)')


if __name__ == '__main__':
    main()
