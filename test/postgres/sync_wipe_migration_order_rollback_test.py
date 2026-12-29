#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""PG16 catalog equality, real denial hints and staged rollback qualification.

Run directly; the existing CI registry is owned by the integration session.
All snapshots come from pg_get_functiondef, including PostgreSQL's normalized
signature, attributes and complete body, rather than substring comparisons.
"""
import contextlib
import io
import os
from pathlib import Path
import re
import sys

from audit_sync_owner_admission_test import OwnerFixture
import audit_sync_owner_admission_test as admission
from postgres_migration_fixture import PostgresMigrationFixture
from sync_identity_denial_reasons_test import regressions as denial_regressions
from sync_wipe_capability_and_cleanup_test import regression as wipe_regressions

ROOT = Path(__file__).resolve().parents[2]
ROLLBACKS = ROOT / 'supabase/rollbacks'
GAZZO = '20261115100941_sync_identity_denial_reasons.sql'
WIPE = '20261115130000_sync_wipe_capability_and_cleanup.sql'
OLD_INIT = '20261001130000_audit_sync_owner_admission.sql'
OLD_GUARD = '20261106180000_wipe_and_alert_regressions.sql'
INIT = 'initialize_own_sync_encryption'
GUARD = 'guard_sync_profile_encryption_identity'
SIGNATURES = {INIT: '(text,text,text,text,bigint)', GUARD: '()'}


class QualificationOwner(OwnerFixture):
    def busy(self, auth, sql):
        # SQLSTATE proves fail-fast admission; elapsed time cannot qualify it.
        _, error = self.run(auth + "SET statement_timeout='30s';" + sql, 3)
        assert '55P03' in error and '57014' not in error


def unrelated_owners(owner):
    _, _, auth = owner.seed()
    others = [owner.seed()[2] for _ in range(16)]
    held = admission.HeldTransaction(owner.fixture, admission.AUTHORIZE, auth)
    try:
        for other in others:
            assert owner.run(other + admission.AUTHORIZE)[0] == '0'
        owner.busy(auth, admission.AUTHORIZE)
    finally:
        held.close()
    print('PASS unrelated owners authorize while the original owner remains held')


def definition(migration, name):
    source = (ROOT / 'supabase/migrations' / migration).read_text()
    match = re.search(
        r'CREATE OR REPLACE FUNCTION public\.' + name
        + r'\s*\(.*?\bAS\s+(\$\w*\$).*?\1\s*;', source, re.S | re.I)
    assert match, (migration, name)
    return match.group(0)


def catalog(owner, name):
    return owner.run('SELECT pg_get_functiondef('
                     f"'public.{name}{SIGNATURES[name]}'::regprocedure);")[0]


def assert_definition(owner, name, migration):
    actual = catalog(owner, name)
    # Compile the source definition inside a rolled-back transaction: this
    # produces an independent expected pg_get_functiondef without persisting it.
    expected = owner.run('BEGIN;' + definition(migration, name)
                         + 'SELECT pg_get_functiondef('
                         f"'public.{name}{SIGNATURES[name]}'::regprocedure);"
                         + 'ROLLBACK;')[0]
    assert actual == expected, (name, migration)


def existing_regressions(owner):
    # Same owner-admission lifecycle coverage as the gate; activation stays last.
    admission.first_sync_write_sequences(owner)
    unrelated_owners(owner)
    admission.binding_and_initialization(owner)
    admission.wipe(owner)
    admission.publication_claim(owner)
    admission.publication_claim(owner, service=True)
    admission.direct_profile_transition(owner)
    admission.retirement(owner)
    admission.purge(owner)
    admission.helper_access_and_session_uniqueness(owner)
    from promo_grace_wipe_isolation_test import promo, wipe
    promo(owner)
    wipe(owner)
    from sweep_chunk4_regression_test import run_regressions
    assert not run_regressions(owner)
    admission.crypto_transition(owner)


def qualify(pg_bin, psql):
    # Qualify the historical baseline before this pair, not later replacements.
    later = [path.name for path in (ROOT / 'supabase/migrations').glob('*.sql')
             if path.name > WIPE]
    excluded = [GAZZO, WIPE] + later
    definitions = {}
    for path in sorted((ROOT / 'supabase/migrations').glob('*.sql')):
        if path.name in excluded:
            continue
        for name in SIGNATURES:
            if re.search(r'CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+public\.'
                         + name + r'\s*\(', path.read_text(), re.I):
                definitions[name] = path.name
    assert definitions == {INIT: OLD_INIT, GUARD: OLD_GUARD}, definitions
    print('PASS master function definition inventory: initializer=20261001130000 guard=20261106180000')

    with contextlib.redirect_stdout(io.StringIO()):
        fixture = PostgresMigrationFixture(pg_bin, psql,
                                           exclude_migrations=excluded)
        fixture.__enter__()
    try:
        owner = QualificationOwner(fixture)
        assert_definition(owner, INIT, OLD_INIT)
        assert_definition(owner, GUARD, OLD_GUARD)
        owner.run((ROOT / 'supabase/migrations' / GAZZO).read_text())
        assert_definition(owner, INIT, GAZZO)
        assert_definition(owner, GUARD, OLD_GUARD)
        denial_regressions(owner)
        print('PASS master -> gazzo only: exact catalog definitions and real 42501/HINT')
        owner.run((ROOT / 'supabase/migrations' / WIPE).read_text())
        for name in SIGNATURES:
            assert_definition(owner, name, WIPE)
        denial_regressions(owner)
        wipe_regressions(owner)
        print('PASS master -> gazzo -> wipe: exact catalog definitions and real 42501/HINT')
        owner.run((ROLLBACKS / WIPE.replace('.sql', '.rollback.sql')).read_text())
        assert_definition(owner, INIT, GAZZO)
        assert_definition(owner, GUARD, OLD_GUARD)
        for signature in ('wipe_own_sync_data_v2(bigint,text)',
                          'claim_own_retired_sync_blob_cleanup(bigint,text,text[])'):
            assert owner.run(f"SELECT to_regprocedure('public.{signature}') IS NULL;")[0] == 't'
        denial_regressions(owner)
        # Global activation is last; the next rollback gets a fresh database.
        existing_regressions(owner)
        print('PASS rollback-wipe: exact gazzo/earlier guard, dropped RPCs, existing regressions')
    finally:
        fixture.close()

    with contextlib.redirect_stdout(io.StringIO()):
        fixture = PostgresMigrationFixture(pg_bin, psql,
                                           exclude_migrations=[WIPE] + later)
        fixture.__enter__()
    try:
        owner = QualificationOwner(fixture)
        owner.run((ROLLBACKS / GAZZO.replace('.sql', '.rollback.sql')).read_text())
        assert_definition(owner, INIT, OLD_INIT)
        assert_definition(owner, GUARD, OLD_GUARD)
        existing_regressions(owner)
        print('PASS rollback-gazzo: exact earlier initializer/guard, existing regressions')
    finally:
        fixture.close()
    print('PostgreSQL wipe migration order and rollback regression: PASS')


if __name__ == '__main__':
    sys.path.insert(0, str(ROOT / 'tool/ci'))
    import run_postgres_tests as gate
    if '--pg-bin' in sys.argv:
        import argparse
        parser = argparse.ArgumentParser()
        parser.add_argument('--pg-bin', required=True)
        parser.add_argument('--psql', required=True)
        args = parser.parse_args()
        qualify(args.pg_bin, args.psql)
    else:
        tools = gate.pg16_tools(os.environ)
        assert tools, 'PG16 tools required'
        sys.exit(gate.run_suite(ROOT, tools, os.environ, sys.stdout,
                               tests=(Path(__file__).name,)))
