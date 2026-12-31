# SPDX-License-Identifier: MIT
"""Check boolean and reason admission from identical PostgreSQL snapshots."""
import argparse
from contextlib import closing
import shutil

from audit_sync_owner_admission_test import HeldTransaction, OwnerFixture
from postgres_migration_fixture import PostgresMigrationFixture
from sync_session_passphrase_rebind_test import BOOTSTRAP, Rebind

REASON = 'SELECT public.bootstrap_sync_ciphertext_session_v4();'

# These defensive branches are unreachable under the current constraints.
# Only replace a helper inside the rolled-back transaction for that case.
NO_CAPABILITY = """
CREATE OR REPLACE FUNCTION public.register_sync_ciphertext_capability(
  check_user_id uuid, format_version integer
) RETURNS uuid LANGUAGE sql AS $$ SELECT NULL::uuid $$;
"""
UNSUPPORTED = """
CREATE OR REPLACE FUNCTION public.sync_session_supports_ciphertext_format(
  check_user_id uuid, required_version integer
) RETURNS boolean LANGUAGE sql AS $$ SELECT false $$;
"""


def exercise(t, legacy_only):
    def check(auth, reason, setup='', observation='', expected_state=None):
        expected = ['t' if reason == 'ok' else 'f']
        if expected_state is not None:
            expected.append(expected_state)
        sql = f'BEGIN;{setup}{auth} SAVEPOINT initial;{BOOTSTRAP}{observation}'
        if not legacy_only:
            sql += f'ROLLBACK TO initial;{REASON}{observation}'
            expected.extend([reason, *expected[1:]])
        actual = t.run(sql + 'ROLLBACK;')[0].splitlines()
        assert actual == expected, (reason, actual, expected)
        print('PASS', reason, actual)

    check('SET ROLE authenticated;', 'no_uid')
    t.refused('SET ROLE anon;', BOOTSTRAP, '42501')
    if not legacy_only:
        t.refused('SET ROLE anon;', REASON, '42501')
        assert t.run("""SELECT v4.prosecdef AND v4.provolatile = 'v'
              AND v4.proconfig = v3.proconfig AND v4.proacl = v3.proacl
              AND v4.prorettype = 'text'::regtype
            FROM pg_proc v3, pg_proc v4
            WHERE v3.oid = 'public.bootstrap_sync_ciphertext_session_v3()'::regprocedure
              AND v4.oid = 'public.bootstrap_sync_ciphertext_session_v4()'::regprocedure;
        """)[0] == 't'
    for profile in (False, True):
        user, sid, auth = t.seed(profile)
        # Hold only the account lock on another connection. With no profile,
        # the generation check cannot mask a missing bootstrap lock.
        lock = f"SELECT private.try_sync_owner_admission(ARRAY['{user}'::uuid]);"
        with closing(HeldTransaction(t.fixture, lock)):
            t.owner.busy(auth, BOOTSTRAP)
            if not legacy_only:
                t.owner.busy(auth, REASON)
        print('PASS account lock 55P03', 'profile' if profile else 'no profile')
        check(auth, 'ok')
        for bad in ('', 'bad'):
            check(auth.replace(sid, bad), 'invalid_session')
        check(auth, 'capability_missing', NO_CAPABILITY)

    user, _, auth = t.seed()
    _, prior = t.session(user, auth)
    assert t.reset(auth, 0) == '1'
    check(prior, 'stale_generation')
    check(auth, 'ok')
    check(t.session(user, auth)[1], 'ok')

    for version in (1, 2):
        user, sid, auth = t.seed()
        other_sid, other = t.session(user, auth)
        t.run(f"""INSERT INTO public.sync_account_ciphertext_epochs
          (user_id,ciphertext_version,migration_state,migration_session_id,migration_started_at)
          VALUES('{user}',{version},'migrating','{sid}',now()-interval '29 min')
          ON CONFLICT(user_id) DO UPDATE SET ciphertext_version={version},
          migration_state='migrating',migration_session_id='{sid}',
          migration_started_at=excluded.migration_started_at;""")

        def age(interval):
            return f"""UPDATE public.sync_account_ciphertext_epochs
              SET migration_started_at=now()-interval '{interval}' WHERE user_id='{user}';"""

        def held_by(session):
            return f"""RESET ROLE; SELECT migration_session_id='{session}'
              FROM public.sync_account_ciphertext_epochs WHERE user_id='{user}';"""

        check(auth, 'ok')
        check(other, 'lease_busy', age('30 min'), held_by(sid), 't')
        check(other, 'lease_future', age('-21 days'), held_by(sid), 't')
        check(other, 'expired_unsupported', age('31 min') + UNSUPPORTED, held_by(sid), 't')
        # now() is fixed for the transaction. Observe each takeover before
        # check() rolls back its changes, independently of the next begin RPC.
        renewed = f"""RESET ROLE; SELECT migration_session_id='{other_sid}'
              AND migration_started_at=now()
              FROM public.sync_account_ciphertext_epochs WHERE user_id='{user}';"""
        check(other, 'ok', age('31 min'), renewed, 't')
        begin = ('begin_argon2id_sync_ciphertext_migration_v3' if version == 1
                 else 'begin_aad_sync_ciphertext_migration')
        assert t.json(auth, f'SELECT public.{begin}();')['status'] == 'migrate'
        assert t.run(f"""SELECT migration_started_at > now()-interval '1 minute'
          FROM public.sync_account_ciphertext_epochs WHERE user_id='{user}';""")[0] == 't'
        check(other, 'lease_busy', observation=held_by(sid), expected_state='t')


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--pg-bin', required=True)
    parser.add_argument('--psql', default=shutil.which('psql'))
    parser.add_argument('--legacy-only', action='store_true', help='Characterize released v3 alone')
    args = parser.parse_args()
    with PostgresMigrationFixture(args.pg_bin, args.psql) as fixture:
        owner = OwnerFixture(fixture)
        owner.enable_reset_build()
        exercise(Rebind(owner), args.legacy_only)
