#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""PG16 order and rollback qualification for chatapp-td8zd S1 (N6).

One database walks L (master with S0, without S1) -> L+S1 -> rollback ->
L+S1 again -> rollback again; account deletion runs in each of the five
states. Checks:
- the catalog diff of L -> L+S1 is exactly the S1 objects, and the rollback
  returns every public/private function (definition and ACL) and table to L;
- the three deletion routines S1 replaces equal their source migrations
  byte-for-byte (pg_get_functiondef) before S1 and after the rollback, and
  equal S1's own text in between;
- the shipped-build replay (builds 238-243) gives identical transcripts in
  L, L+S1, after the rollback and after the re-apply;
- account deletion is complete with zero residuals in all five states;
- the N6 order matters: the old allowlist with a leftover user table fails.
"""
import argparse
import contextlib
import io
import os
from pathlib import Path
import re
import shutil
import sys

from audit_sync_owner_admission_test import OwnerFixture, SERVICE
from postgres_migration_fixture import PostgresMigrationFixture
from sync_session_passphrase_rebind_test import MIGRATION, Rebind, deletion_row
from sync_session_rebind_replay import replay

ROOT = Path(__file__).resolve().parents[2]
ROLLBACK = ROOT / 'supabase/rollbacks' / MIGRATION.replace('.sql', '.rollback.sql')
ALLOW_SRC = '20261103184244_hermes_binding_migrations.sql'
SWEEP_SRC = '20261106160000_deletion_conflicts_agent_run_reads.sql'
REPLACED = {
    'assert_account_deletion_catalog_allowlist': ('()', ALLOW_SRC),
    'delete_account_relational_data': ('(uuid,uuid)', SWEEP_SRC),
    'account_deletion_relational_residuals': ('(uuid)', ALLOW_SRC),
}
ADDED_FUNCTIONS = {
    'public.initialize_own_sync_encryption_v2(p_encryption_salt text, p_verifier_ciphertext text, p_verifier_nonce text, p_reset_nonce text, p_reset_generation bigint, p_rebind_verifier_hash text)',
    'public.confirm_own_sync_rebind_verifier(p_reset_generation bigint, p_proof text, p_encryption_salt text, p_verifier_ciphertext text, p_repair boolean)',
    'public.get_own_sync_rebind_parameters()',
    'public.rebind_own_sync_session(p_reset_generation bigint, p_proof text)',
    'public.erase_own_sync_data(p_expected_generation bigint, p_capability text)',
    'private.is_sync_reset_supported(p_user_id uuid)',
    'private.sync_rebind_proof_digest(p_proof text)',
    'private.sync_rebind_decode_hash(p_hash text)',
    'private.refuse_sync_rollback_preference()',
    'private.audit_sync_reset_rollout_flip()',
    'private.reject_sync_reset_rollout_change()',
}
ADDED_TABLES = {f'public.{name}' for name in (
    'sync_rebind_verifiers', 'sync_rebind_attempts', 'sync_rebind_floors',
    'sync_reset_qa_users', 'sync_reset_rollout_config', 'sync_reset_rollout_audit')}
FUNCTIONS = ("SELECT n.nspname||'.'||p.proname||'('||pg_get_function_identity_arguments(p.oid)||')'"
             "||chr(9)||md5(pg_get_functiondef(p.oid))||chr(9)||coalesce(p.proacl::text,'') "
             "FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace "
             "WHERE n.nspname IN ('public','private') AND p.prokind='f' ORDER BY 1;")
TABLES = ("SELECT n.nspname||'.'||c.relname||chr(9)||coalesce(c.relacl::text,'')||chr(9)||c.relrowsecurity "
          "FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace "
          "WHERE n.nspname IN ('public','private') AND c.relkind IN ('r','p') ORDER BY 1;")


def snapshot(owner):
    def rows(sql):
        return dict(line.split('\t', 1) for line in owner.run(sql)[0].splitlines())
    return rows(FUNCTIONS), rows(TABLES)


def source_definition(migration, name):
    source = (ROOT / 'supabase/migrations' / migration).read_text()
    found = re.search(r'CREATE OR REPLACE FUNCTION public\.' + name
                      + r'\s*\(.*?\bAS\s+(\$\w*\$).*?\1\s*;', source, re.S | re.I)
    assert found, (migration, name)
    return found.group(0)


def assert_definition(owner, name, migration):
    signature = REPLACED[name][0]
    actual = owner.run(f"SELECT pg_get_functiondef('public.{name}{signature}'::regprocedure);")[0]
    expected = owner.run('BEGIN;' + source_definition(migration, name)
                         + f"SELECT pg_get_functiondef('public.{name}{signature}'::regprocedure);"
                         + 'ROLLBACK;')[0]
    assert actual == expected, (name, migration)


def assert_pre_s1(owner):
    for name, (_, migration) in REPLACED.items():
        assert_definition(owner, name, migration)


def order_control(owner):
    # N6: a user table left behind with the old allowlist fails every deletion.
    _, error = owner.run('BEGIN; CREATE TABLE public.sync_rebind_probe(user_id UUID '
                         'REFERENCES auth.users(id) ON DELETE CASCADE);' + SERVICE
                         + 'SELECT public.assert_account_deletion_catalog_allowlist(); ROLLBACK;', 3)
    assert 'unallowlisted_user_table' in error, error
    print('PASS N6 control: the pre-S1 allowlist with a leftover user table refuses deletion, so tables go before it', flush=True)


def qualify(pg_bin, psql):
    later = [path.name for path in (ROOT / 'supabase/migrations').glob('*.sql')
             if path.name > MIGRATION]
    with contextlib.redirect_stdout(io.StringIO()):
        fixture = PostgresMigrationFixture(pg_bin, psql, exclude_migrations=[MIGRATION] + later)
        fixture.__enter__()
    try:
        owner = OwnerFixture(fixture)
        t = Rebind(owner)
        assert_pre_s1(owner)
        base_functions, base_tables = snapshot(owner)
        base_replay = replay(t, 'L')
        deletion_row(t, s1_applied=False)
        order_control(owner)
        print('PASS L: deletion routines equal their sources', flush=True)

        owner.run((ROOT / 'supabase/migrations' / MIGRATION).read_text())
        functions, tables = snapshot(owner)
        changed = {name for name in base_functions if functions.get(name) != base_functions[name]}
        assert changed == {f'public.{name}{arguments}' for name, arguments in (
            ('assert_account_deletion_catalog_allowlist', '()'),
            ('delete_account_relational_data', '(p_operation_id uuid, p_lease_token uuid)'),
            ('account_deletion_relational_residuals', '(p_operation_id uuid)'))}, changed
        assert set(functions) - set(base_functions) == ADDED_FUNCTIONS, set(functions) - set(base_functions)
        assert set(tables) - set(base_tables) == ADDED_TABLES, set(tables) - set(base_tables)
        assert all(tables[name] == base_tables[name] for name in base_tables)
        for name, (_, _) in REPLACED.items():
            assert_definition(owner, name, MIGRATION)
        s1_functions = functions
        assert replay(t, 'L+S1') == base_replay, 'shipped-build replay differs on L+S1'
        deletion_row(t, s1_applied=True)
        print('PASS L -> L+S1: only S1 objects change; v1 initialize, wipe_v2 and the guard are untouched; replay equal', flush=True)

        owner.run(ROLLBACK.read_text())
        functions, tables = snapshot(owner)
        assert functions == base_functions, sorted(
            name for name in set(functions) | set(base_functions)
            if functions.get(name) != base_functions.get(name))
        assert tables == base_tables
        assert_pre_s1(owner)
        assert replay(t, 'rollback') == base_replay, 'shipped-build replay differs after the rollback'
        deletion_row(t, s1_applied=False)
        print('PASS rollback: every function and table equals L byte-for-byte; replay equal; deletion complete', flush=True)

        owner.run((ROOT / 'supabase/migrations' / MIGRATION).read_text())
        assert snapshot(owner)[0] == s1_functions
        assert replay(t, 're-apply') == base_replay, 'shipped-build replay differs after the re-apply'
        deletion_row(t, s1_applied=True)
        owner.run(ROLLBACK.read_text())
        assert snapshot(owner) == (base_functions, base_tables)
        assert_pre_s1(owner)
        deletion_row(t, s1_applied=False)
        print('PASS re-apply and second rollback reach the same catalogs; replay equal and deletion '
              'complete with zero residuals after each', flush=True)
    finally:
        fixture.close()
    print('PostgreSQL passphrase rebind order and rollback regression: PASS')


if __name__ == '__main__':
    sys.path.insert(0, str(ROOT / 'tool/ci'))
    import run_postgres_tests as gate
    if '--pg-bin' in sys.argv:
        parser = argparse.ArgumentParser()
        parser.add_argument('--pg-bin', required=True)
        parser.add_argument('--psql', default=shutil.which('psql'))
        args = parser.parse_args()
        try:
            qualify(args.pg_bin, args.psql)
        except AssertionError:
            # Diagnostics can carry synthetic R/H. Publish a categorical verdict only.
            print('PostgreSQL passphrase rebind order and rollback regression: FAIL (reason=assertion)')
            sys.exit(1)
    else:
        tools = gate.pg16_tools(os.environ)
        assert tools, 'PG16 tools required'
        sys.exit(gate.run_suite(ROOT, tools, os.environ, sys.stdout,
                                tests=(Path(__file__).name,)))
