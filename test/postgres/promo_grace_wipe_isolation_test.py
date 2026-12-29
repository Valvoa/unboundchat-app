#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Full-chain PG16 regressions; --before-fix excludes only this lane's fix.

All files and socket-only synthetic database state stay inside the checkout.
"""
import argparse
import contextlib
import io
import os
from pathlib import Path
import shutil
import tempfile

from audit_sync_owner_admission_test import HeldTransaction, OwnerFixture, SERVICE
from postgres_migration_fixture import PostgresMigrationFixture

ROOT = Path(__file__).resolve().parents[2]
MIGRATION = '20261106150000_promo_grace_account_wipe.sql'
TABLES = ('sync_attachments', 'sync_tool_data', 'sync_agent_memories',
          'sync_agent_runs', 'sync_agent_skills', 'sync_agent_skill_files',
          'sync_conversation_preferences', 'sync_tasks', 'sync_workspace_files',
          'sync_cost_events', 'sync_messages', 'sync_conversations', 'sync_folders')


def promo(owner):
    user, _, auth = owner.seed()
    owner.run(f"""UPDATE public.user_subscriptions SET plan_id='free',is_pro=false,
      status='none',billing_source=NULL,billing_verified_at=NULL,
      subscription_expires_at=NULL,trial_started_at=NULL,trial_expires_at=NULL,
      has_promo_access=true,promo_access_expires_at=now()-interval '1 day'
      WHERE user_id='{user}';""")
    gate = auth + f"SELECT public.can_user_sync('{user}');"
    assert owner.run(auth + f"SELECT public.is_sync_write_format_compatible('{user}');")[0] == 't'
    owner.run(f"UPDATE public.user_subscriptions SET has_promo_access=false WHERE user_id='{user}';")
    assert owner.run(gate)[0] == 't', 'control expiry/false must grant grace'
    owner.run(f"UPDATE public.user_subscriptions SET has_promo_access=true WHERE user_id='{user}';")
    assert owner.run(gate)[0] == 't', 'ordinary expired promo flag TRUE denied recovery sync'
    owner.run(auth + folder(user, 'recovery'))
    for flag, expiry, expected in [(False, '-1 day', 't'), (True, '-8 days', 'f'),
                                    (False, '-8 days', 'f'), (False, '1 day', 'f')]:
        owner.run(f"UPDATE public.user_subscriptions SET has_promo_access={str(flag).lower()},"
                  f"promo_access_expires_at=now()+interval '{expiry}' WHERE user_id='{user}';")
        assert owner.run(gate)[0] == expected
    # Exactly seven days is closed, evaluated in one transaction/clock.
    for flag in ['true', 'false']:
        assert owner.run(f"BEGIN; UPDATE public.user_subscriptions SET has_promo_access={flag},promo_access_expires_at=now()-interval '7 days' WHERE user_id='{user}';" + auth + f"SELECT public.can_user_sync('{user}'); ROLLBACK;")[0] == 'f'
    # Revocation is service-only. NULL/future dates anchor at revocation;
    # already expired dates keep their original deadline. Repeats cannot renew.
    owner.run(f"UPDATE auth.users SET email='promo-fixture@example.invalid' WHERE id='{user}';")
    for revoke in [f"SELECT public.revoke_promo_access('{user}');",
                   "SELECT public.revoke_promo_access_by_email('promo-fixture@example.invalid');"]:
        for expiry in ["NULL", "now()+interval '30 days'", "now()-interval '8 days'"]:
            owner.run(f"UPDATE public.user_subscriptions SET has_promo_access=true,promo_access_expires_at={expiry} WHERE user_id='{user}';")
            owner.run(SERVICE + revoke)
            expected = 'f' if '8 days' in expiry else 't'
            assert owner.run(gate)[0] == expected
            anchor = owner.run(f"SELECT promo_access_expires_at FROM public.user_subscriptions WHERE user_id='{user}';")[0]
            assert anchor, 'revocation discarded recovery anchor'
            assert owner.run(f"SELECT NOT has_promo_access AND NOT is_pro AND promo_access_expires_at<=now() FROM public.user_subscriptions WHERE user_id='{user}';")[0] == 't'
            owner.run(SERVICE + revoke)
            assert owner.run(f"SELECT promo_access_expires_at FROM public.user_subscriptions WHERE user_id='{user}';")[0] == anchor
    # Revoking an account which never had a promo must not invent grace.
    owner.run(f"UPDATE public.user_subscriptions SET has_promo_access=false,promo_access_expires_at=NULL WHERE user_id='{user}';")
    owner.run(SERVICE + f"SELECT public.revoke_promo_access('{user}');")
    assert owner.run(gate)[0] == 'f'
    for role in ['anon', 'authenticated']:
        for routine in ['revoke_promo_access(uuid)', 'revoke_promo_access_by_email(text)']:
            assert owner.run(f"SELECT has_function_privilege('{role}','public.{routine}','EXECUTE');")[0] == 'f'
    print('PASS promo expiry, bounded revocation, repeat/no-promo safety and admin ACLs')


def folder(user, key):
    return ("INSERT INTO public.sync_folders(user_id,sync_id,encrypted_data,nonce)"
            f"VALUES('{user}','{key}','opaque','opaque');")


def wipe(owner):
    user, _, auth = owner.seed()
    other, _, other_auth = owner.seed()
    owner.run(auth + folder(user, 'original'))
    owner.run(other_auth + folder(other, 'original'))
    for direct in [False, True]:
        target, _, target_auth = owner.seed()
        operation = (f"UPDATE public.user_sync_profiles SET encryption_salt='DELETED',is_deleted=true,sync_version=0 WHERE id='{target}';"
                     if direct else "SELECT public.wipe_own_sync_data(NULL);")
        held = HeldTransaction(owner.fixture, operation, target_auth)
        try:
            # A native table lock timeout pinpoints the original defect.
            owner.run(other_auth + "SET lock_timeout='400ms';" + folder(other, 'parallel') +
                      f"UPDATE public.sync_folders SET encrypted_data='changed',base_revision=revision WHERE user_id='{other}' AND sync_id='original';"
                      f"DELETE FROM public.sync_folders WHERE user_id='{other}' AND sync_id='parallel';"
                      f"UPDATE public.user_sync_profiles SET last_sync_at=now() WHERE id='{other}';")
            another, _, another_auth = owner.seed()
            owner.run(another_auth + "SET lock_timeout='400ms'; SELECT public.wipe_own_sync_data(NULL);")
            owner.busy(target_auth, folder(target, 'refused'))
            # Privileged INSERT/UPDATE/DELETE also participate, independent of RLS.
            owner.busy('', folder(target, 'privileged'))
            held.commit()
            _, error = owner.run(target_auth + folder(target, 'stale'), 3)
            assert '42501' in error or 'PT409' in error, error
        finally:
            held.close()
    # The entire wipe (rows, profile, guard and generation) rolls back together.
    held = HeldTransaction(owner.fixture, "SELECT public.wipe_own_sync_data(NULL);", auth)
    try:
        assert owner.run(f"SELECT count(*) FROM public.sync_folders WHERE user_id='{user}';")[0] == '1'
        assert owner.run(f"SELECT reset_generation FROM public.user_sync_profiles WHERE id='{user}';")[0] == '0'
    finally:
        held.close()  # connection termination rolls back the open transaction
    assert owner.run(f"SELECT reset_generation FROM public.user_sync_profiles WHERE id='{user}';")[0] == '0'
    assert owner.run(f"SELECT count(*) FROM public.sync_encryption_reset_guards WHERE user_id='{user}';")[0] == '0'
    held = HeldTransaction(owner.fixture, f"SELECT private.try_sync_owner_admission(ARRAY['{user}'::uuid]);")
    try:
        # No target tuple is locked: these refusals prove that even privileged
        # UPDATE/DELETE writers observe the account fence before changing data.
        owner.busy('', f"UPDATE public.sync_folders SET encrypted_data='refused' WHERE user_id='{user}';")
        owner.busy('', f"DELETE FROM public.sync_folders WHERE user_id='{user}';")
    finally:
        held.close()
    # An admitted writer wins the opposite order: wipe must refuse, not remove
    # the writer's uncommitted row and then let it repopulate the account.
    held = HeldTransaction(owner.fixture, folder(user, 'committed-first'), auth)
    try:
        owner.busy(auth, "SELECT public.wipe_own_sync_data(NULL);")
        held.commit()
    finally:
        held.close()
    result = owner.run(auth + "SELECT public.wipe_own_sync_data(NULL)->>'reset_generation';")[0]
    assert result == '1'
    for table in TABLES:
        assert owner.run(f"SELECT count(*) FROM public.{table} WHERE user_id='{user}';")[0] == '0'
    # Every table in the current wipe inventory must fence all row mutations.
    for table in TABLES + ('user_sync_profiles', 'sync_encryption_reset_guards'):
        assert owner.run(f"SELECT count(*) FROM pg_trigger WHERE tgrelid='public.{table}'::regclass AND tgname='aa_sync_owner_write_admission' AND tgtype=31 AND tgenabled='O';")[0] == '1', table
    for role in ['anon', 'authenticated', 'service_role']:
        assert owner.run(f"SELECT has_function_privilege('{role}','private.guard_sync_owner_write_admission()','EXECUTE');")[0] == 'f'
    print('PASS cross-account writes/wipes, same-account fencing, privileged writers, atomic rollback and stale sessions')


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--finding', choices=['promo', 'wipe', 'all'], default='all')
    parser.add_argument('--before-fix', action='store_true')
    args = parser.parse_args()
    pg_bin = os.environ.get('UNBOUND_PG_BIN', str(Path.home() / '.local/opt/pgsql16/bin'))
    psql = os.environ.get('UNBOUND_PSQL') or shutil.which('psql')
    assert psql, 'PG16 psql required'
    build = ROOT / 'build'
    build.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='promo-wipe-pg.', dir=build) as directory:
        descriptor = os.open(directory, os.O_RDONLY)
        previous = tempfile.tempdir
        try:
            tempfile.tempdir = f'/proc/{os.getpid()}/fd/{descriptor}'
            with contextlib.redirect_stdout(io.StringIO()):
                fixture = PostgresMigrationFixture(pg_bin, psql, exclude_migrations=(MIGRATION,) if args.before_fix else ())
                fixture.__enter__()
            try:
                owner = OwnerFixture(fixture)
                owner.enable_reset_build()
                if args.finding in ['promo', 'all']:
                    promo(owner)
                if args.finding in ['wipe', 'all']:
                    wipe(owner)
            finally:
                fixture.close()
        finally:
            tempfile.tempdir = previous
            os.close(descriptor)
    print(f'PostgreSQL {args.finding} regression: PASS')


if __name__ == '__main__':
    main()
