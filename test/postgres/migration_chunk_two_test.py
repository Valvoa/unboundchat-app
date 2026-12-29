#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Socket-only PG16 regressions against real historical/current migrations.

Auth/storage platform interfaces are shims; RLS, triggers and RPCs are native.
All temporary files, database state and sockets stay within this worktree.
"""
import argparse
import contextlib
import io
import json
import os
from pathlib import Path
import shutil
import tempfile

from audit_sync_owner_admission_test import OwnerFixture, SERVICE
from postgres_migration_fixture import PostgresMigrationFixture
from account_deletion_scheduler_retry_test import regression as scheduler_retry

ROOT = Path(__file__).resolve().parents[2]
CURSOR = '20260724140000_sync_change_seq_v2.sql'
USER = '11111111-1111-4111-8111-111111111111'
TOKEN = '22222222-2222-4222-8222-222222222222'
OTHER_TOKEN = '33333333-3333-4333-8333-333333333333'
TABLES = ('sync_folders', 'sync_conversations', 'sync_messages',
          'sync_tool_data', 'sync_agent_memories', 'sync_cost_events')


class Fixture(PostgresMigrationFixture):
    def __init__(self, cutoff=None, pg_bin=None, psql=None):
        super().__init__(pg_bin or os.environ.get('UNBOUND_PG_BIN',
                         str(Path.home() / '.local/opt/pgsql16/bin')),
                         psql or os.environ.get('UNBOUND_PSQL') or shutil.which('psql'))
        self.cutoff = cutoff

    def _apply_migrations(self):
        for path in sorted((ROOT / 'supabase/migrations').glob('*.sql')):
            if self.cutoff and path.name >= self.cutoff:
                break
            snapshot = self.root / path.name
            snapshot.write_text(path.read_text().replace(
                'CREATE EXTENSION IF NOT EXISTS pg_cron;', '-- platform shim'
            ).replace('CREATE EXTENSION IF NOT EXISTS pg_net;', '-- platform shim'))
            self._command(self.args + ['-f', str(snapshot)], path.name + '.log')


def cursor(fixture, strict):
    user, _, auth = OwnerFixture(fixture).seed()
    for table in TABLES:
        if table == 'sync_cost_events':
            fixture.run(auth + f"""INSERT INTO public.{table}(user_id,sync_id,
              api_key_hash,model_id,cost,event_created_at)
              VALUES('{user}','row','opaque','model',1,'2026-01-01');""")
        else:
            parent_columns = (',conversation_sync_id'
                              if table in ('sync_messages', 'sync_tool_data') else '')
            parent_values = ",'row'" if parent_columns else ''
            fixture.run(auth + f"""INSERT INTO public.{table}(user_id,sync_id,
              encrypted_data,nonce{parent_columns})
              VALUES('{user}','row','opaque','nonce'{parent_values});""")
    # Include tombstones and a nontrivial revision, using the actual guards.
    fixture.run(auth + f"""UPDATE public.sync_folders SET is_deleted=true,
      base_revision=revision WHERE user_id='{user}';""")
    if strict:
        fixture.run('UPDATE public.sync_revision_rollout_config SET '
                    'legacy_null_base_revision_enabled=false;')
    # Preserve non-default trigger modes as well as ordinary enabled guards.
    fixture.run('ALTER TABLE public.sync_agent_memories ENABLE ALWAYS TRIGGER '
                'trigger_sync_agent_memories_invariants;'
                'ALTER TABLE public.sync_messages ENABLE REPLICA TRIGGER '
                'trigger_sync_messages_invariants;')
    union = ' UNION ALL '.join(
        f"SELECT '{table}' AS table_name,to_jsonb(t)-'change_seq' AS row "
        f'FROM public.{table} t' for table in TABLES)
    snapshot = f'SELECT jsonb_agg(x ORDER BY table_name) FROM ({union}) x;'
    before = fixture.run(snapshot)[0]
    triggers = """SELECT jsonb_agg(jsonb_build_array(tgrelid::regclass::text,
      tgname,tgenabled) ORDER BY tgrelid,tgname) FROM pg_trigger
      WHERE NOT tgisinternal;"""
    before_triggers = json.loads(fixture.run(triggers)[0])
    expected = fixture.run('SELECT jsonb_agg(x ORDER BY change_seq) FROM (' +
        'SELECT table_name,row->>\'sync_id\' AS sync_id,row_number() OVER '
        "(ORDER BY (row->>'updated_at')::timestamptz,table_name,row->>'sync_id') "
        f'AS change_seq FROM ({union}) source) x;')[0]
    # An unrelated guard must remain active, and a failed backfill must restore
    # both row data and trigger modes through the migration's transaction.
    fixture.run("""CREATE FUNCTION public.test_refuse_backfill() RETURNS trigger
      LANGUAGE plpgsql AS $$ BEGIN
        RAISE EXCEPTION 'SYNTHETIC_BACKFILL_BLOCKED' USING ERRCODE='23514';
      END; $$;
      CREATE TRIGGER test_refuse_backfill BEFORE UPDATE ON public.sync_tool_data
      FOR EACH ROW EXECUTE FUNCTION public.test_refuse_backfill();""")
    _, error = fixture.run((ROOT / 'supabase/migrations' / CURSOR).read_text(), 3)
    assert 'SYNTHETIC_BACKFILL_BLOCKED' in error, error
    assert fixture.run("SELECT to_regclass('public.user_sync_change_heads') IS NULL;")[0] == 't'
    assert fixture.run(snapshot)[0] == before
    fixture.run('DROP TRIGGER test_refuse_backfill ON public.sync_tool_data;'
                'DROP FUNCTION public.test_refuse_backfill();')
    assert json.loads(fixture.run(triggers)[0]) == before_triggers
    fixture.run((ROOT / 'supabase/migrations' / CURSOR).read_text())
    assert fixture.run(snapshot)[0] == before, 'cursor backfill changed logical row data'
    sequence_union = ' UNION ALL '.join(
        f"SELECT '{table}' AS table_name,sync_id,change_seq FROM public.{table}"
        for table in TABLES)
    assert fixture.run('SELECT jsonb_agg(x ORDER BY change_seq) FROM (' +
                       sequence_union + ') x;')[0] == expected
    assert fixture.run('SELECT committed_head=6 AND backfill_head=6 '
                       'FROM public.user_sync_change_heads;')[0] == 't'
    after_triggers = json.loads(fixture.run(triggers)[0])
    for trigger in before_triggers:
        assert trigger in after_triggers, f'logical trigger not restored: {trigger}'
    # A subsequent ordinary write must still enforce revision rules.
    _, error = fixture.run(f"UPDATE public.sync_conversations SET "
                           f"base_revision=900 WHERE user_id='{user}';", 3)
    assert 'SYNC_REVISION_CONFLICT' in error
    fixture.run(f"UPDATE public.sync_conversations SET base_revision=revision "
                f"WHERE user_id='{user}';")
    assert fixture.run('SELECT revision=2 AND change_seq=7 '
                       'FROM public.sync_conversations;')[0] == 't'
    print(f'PASS cursor {"strict" if strict else "legacy"}: unchanged rows, deterministic sequence, restored guards')


def leases(fixture):
    assert fixture.run("SELECT count(*) FROM pg_proc WHERE pronamespace='public'::regnamespace "
                       "AND prosrc LIKE '%deletion_lease%' AND prosrc LIKE '%40001%';")[0] == '0', \
        'a live deletion routine still requests transaction retries after losing authority'
    fixture.run(f"INSERT INTO auth.users(id) VALUES('{USER}');")
    operation = fixture.run(f"INSERT INTO public.account_deletion_receipts "
        f"(user_id,capability_hash,caller_kind,actor_user_id,status,quiesce_until) "
        f"VALUES('{USER}','{'a' * 64}','self','{USER}','quiescing',now()) "
        "RETURNING operation_id;")[0]
    calls = {
        'checkpoint_account_deletion': ('quiescing',
            f"'{operation}','{TOKEN}','quiescing','external_storage','{{}}'"),
        'persist_account_deletion_progress': ('quiescing',
            f"'{operation}','{TOKEN}','{{\"processed\":1}}'"),
        'snapshot_account_deletion_revenuecat_ids': ('revenuecat',
            f"'{operation}','{TOKEN}',ARRAY['synthetic-customer']"),
        'delete_account_relational_data': ('relational', f"'{operation}','{TOKEN}'"),
        'bind_account_deletion_hermes_required': ('hermes',
            f"'{operation}','{USER}','self','{USER}','{TOKEN}',"
            "'https://relay.example.test','synthetic-baseline'"),
    }
    for name, (status, parameters) in calls.items():
        for scenario, token, expiry in [
            ('expired', TOKEN, "now()-interval '1 second'"),
            ('replaced', OTHER_TOKEN, "now()+interval '2 minutes'"),
            ('missing', None, 'NULL'),
        ]:
            value = f"'{token}'" if token else 'NULL'
            fixture.run(f"UPDATE public.account_deletion_receipts SET status='{status}',"
                        f"lease_token={value},lease_expires_at={expiry} "
                        f"WHERE operation_id='{operation}';")
            before = fixture.run('SELECT to_jsonb(r) FROM public.account_deletion_receipts r;')[0]
            _, error = fixture.run(SERVICE + f'SELECT public.{name}({parameters});', 3)
            assert 'PT409' in error and '40001' not in error, (name, scenario, error)
            assert 'deletion_lease' in error
            assert fixture.run('SELECT to_jsonb(r) FROM public.account_deletion_receipts r;')[0] == before
        for role in ('anon', 'authenticated'):
            assert fixture.run(f"SELECT bool_and(NOT has_function_privilege('{role}',p.oid,'EXECUTE')) "
                f"FROM pg_proc p WHERE pronamespace='public'::regnamespace AND proname='{name}';")[0] == 't'
    fixture.run(f"UPDATE public.account_deletion_receipts SET status='external_storage',"
                f"lease_token='{TOKEN}',lease_expires_at=now()+interval '2 minutes' "
                f"WHERE operation_id='{operation}';")
    _, error = fixture.run(SERVICE + f"SELECT public.checkpoint_account_deletion("
        f"'{operation}','{TOKEN}','quiescing','external_storage','{{}}');", 3)
    assert 'PT409' in error and 'deletion_lease_or_checkpoint_lost' in error
    # Explicitly reload through lease acquisition, then resume from its authority.
    fixture.run(SERVICE + f"SELECT public.release_account_deletion_lease('{operation}','{TOKEN}');")
    loaded = fixture.run(SERVICE + f"SELECT status FROM public.acquire_account_deletion_lease('{operation}','{OTHER_TOKEN}');")[0]
    assert loaded == 'external_storage'
    assert fixture.run(SERVICE + f"SELECT status FROM public.checkpoint_account_deletion("
        f"'{operation}','{OTHER_TOKEN}','{loaded}','revenuecat','{{}}');")[0] == 'revenuecat'
    print('PASS leases: five RPCs reject expired/replaced/missing authority with PT409; reload resumes safely')


def reads(fixture):
    owner = OwnerFixture(fixture)
    user, session, auth = owner.seed()
    other_user, _, other_auth = owner.seed()
    fixture.run(auth + f"INSERT INTO public.sync_conversations(user_id,sync_id,encrypted_data,nonce) "
                f"VALUES('{user}','parent','opaque','nonce');"
                f"INSERT INTO public.sync_agent_runs(user_id,sync_id,conversation_sync_id,encrypted_data,nonce) "
                f"VALUES('{user}','run','parent','opaque','nonce');")
    fixture.run(auth + f"UPDATE public.sync_agent_runs SET conversation_sync_id=NULL,base_revision=revision "
                f"WHERE user_id='{user}';"
                f"UPDATE public.sync_conversations SET is_deleted=true,base_revision=revision WHERE user_id='{user}';")
    query = "SELECT count(*) FROM public.sync_agent_runs;"
    assert fixture.run(auth + query)[0] == '1', 'retained run disappeared with parent'
    assert fixture.run(other_auth + query)[0] == '0', other_user
    fixture.run(f"UPDATE public.user_subscriptions SET is_pro=false,plan_id='free',status='none',"
                f"subscription_expires_at=NULL,trial_started_at=NULL,trial_expires_at=NULL,"
                f"has_promo_access=false,promo_access_expires_at=NULL WHERE user_id='{user}';")
    assert fixture.run(auth + f"SELECT public.can_user_sync('{user}');")[0] == 'f'
    assert fixture.run(auth + query)[0] == '1', 'compatible reads depend on entitlement'
    fixture.run(f"UPDATE public.sync_session_reset_generations SET reset_generation=1 WHERE session_id='{session}';")
    assert fixture.run(auth + f"SELECT public.is_sync_read_format_compatible('{user}');")[0] == 'f'
    assert fixture.run(auth + query)[0] == '0', 'stale generation exposed agent-run ciphertext'
    fixture.run(f"UPDATE public.sync_session_reset_generations SET reset_generation=0 WHERE session_id='{session}';"
                f"INSERT INTO public.sync_session_ciphertext_capabilities(session_id,user_id,max_format_version) "
                f"VALUES('{session}','{user}',3) ON CONFLICT(session_id) DO UPDATE SET max_format_version=3;")
    fixture.run(f"INSERT INTO public.sync_account_ciphertext_epochs(user_id,ciphertext_version,migration_state,"
                f"migration_session_id,migration_started_at) VALUES('{user}',1,'migrating','{OTHER_TOKEN}',now()) "
                "ON CONFLICT(user_id) DO UPDATE SET ciphertext_version=1,migration_state='migrating',"
                f"migration_session_id='{OTHER_TOKEN}',migration_started_at=now();")
    assert fixture.run(auth + query)[0] == '0', 'non-owner migration session exposed agent run'
    fixture.run(f"UPDATE public.sync_account_ciphertext_epochs SET migration_session_id='{session}' WHERE user_id='{user}';")
    assert fixture.run(auth + query)[0] == '1', 'migration owner cannot read retained run'
    fixture.run(f"UPDATE public.sync_account_ciphertext_epochs SET migration_state='stable',"
                f"migration_session_id=NULL,migration_started_at=NULL,ciphertext_version=3 WHERE user_id='{user}';"
                f"UPDATE public.sync_session_ciphertext_capabilities SET max_format_version=2 WHERE session_id='{session}';")
    assert fixture.run(auth + query)[0] == '0', 'incompatible format exposed agent run'
    fixture.run(f"UPDATE public.sync_session_ciphertext_capabilities SET max_format_version=3 WHERE session_id='{session}';")
    assert fixture.run(auth + query)[0] == '1'
    print('PASS reads: generation, migration ownership, format, account isolation, unpaid reads and retained runs')


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--pg-bin', default=os.environ.get(
        'UNBOUND_PG_BIN', str(Path.home() / '.local/opt/pgsql16/bin')))
    parser.add_argument('--psql', default=os.environ.get('UNBOUND_PSQL') or shutil.which('psql'))
    parser.add_argument('--finding', choices=['leases', 'cursor-legacy', 'cursor-strict', 'reads', 'scheduler', 'current'])
    args = parser.parse_args()
    assert args.psql, 'PG16 psql required'
    build = ROOT / 'build'
    build.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='migration-chunk-two.', dir=os.environ.get("TMPDIR", build)) as directory:
        # A short socket path still resolves into our owned checkout directory.
        descriptor = os.open(directory, os.O_RDONLY)
        previous = tempfile.tempdir
        try:
            tempfile.tempdir = f'/proc/{os.getpid()}/fd/{descriptor}'
            findings = [args.finding] if args.finding else ['cursor-legacy', 'cursor-strict', 'current']
            for finding in findings:
                with contextlib.redirect_stdout(io.StringIO()):
                    fixture = Fixture(CURSOR if finding.startswith('cursor') else None,
                                      args.pg_bin, args.psql)
                    fixture.__enter__()
                try:
                    if finding.startswith('cursor'):
                        cursor(fixture, finding == 'cursor-strict')
                    elif finding == 'current':
                        scheduler_retry(fixture)
                        leases(fixture)
                        reads(fixture)
                    elif finding == 'scheduler':
                        scheduler_retry(fixture)
                    else:
                        (leases if finding == 'leases' else reads)(fixture)
                finally:
                    fixture.close()
        finally:
            tempfile.tempdir = previous
            os.close(descriptor)
    print(f'PostgreSQL {args.finding or "chunk two and scheduler (5 findings)"} regression: PASS')


if __name__ == '__main__':
    main()
