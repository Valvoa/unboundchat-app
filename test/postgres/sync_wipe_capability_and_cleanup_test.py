#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Real PG16 same-session wipe/cleanup regressions. No hosted services.

--before-fix excludes the new migration and later migrations; --gate uses the bounded CI harness
for this file without changing its centrally owned native-test registry.
"""
import argparse
import contextlib
import io
import json
import os
from pathlib import Path
import sys
import shutil

from audit_sync_owner_admission_test import HeldTransaction, OwnerFixture, SERVICE
from postgres_migration_fixture import IDENTITY_RPC, PostgresMigrationFixture, current_identity_contract

ROOT = Path(__file__).resolve().parents[2]
MIGRATION = '20261115130000_sync_wipe_capability_and_cleanup.sql'
CAP = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA='
WRONG = 'AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE='


def deny(owner, auth, sql):
    _, error = owner.run(auth + sql, 3)
    assert '42501' in error or 'P0001' in error or 'PT409' in error, error


def claim(generation=1, capability=CAP, keys=()):
    array = 'ARRAY[' + ','.join("'" + key + "'" for key in keys) + ']::text[]'
    return (f"SELECT public.claim_own_retired_sync_blob_cleanup({generation},"
            f"'{capability}',{array});")


def initialize(capability=CAP, generation=1, *, owner=None, user=None):
    if owner is not None and current_identity_contract(owner.fixture):
        prefix = f"SELECT * FROM public.{IDENTITY_RPC}('{user}',{generation},"
    else:
        # The provenance and rollback fixtures pin schemas before the new RPC.
        prefix = "SELECT * FROM public.initialize_own_sync_encryption("
    return (prefix + "'AAAAAAAAAAAAAAAAAAAAAA==','AAAAAAAAAAAAAAAAAAAAAA==',"
            f"'AAAAAAAAAAAAAAAA','{capability}',{generation});")


def frozen_sessions_regression(owner, has_profile):
    # Missing bindings must be frozen before the new identity is installed.
    user, session, auth = owner.seed(initialize=has_profile)
    other = session.replace('aaaaaaaa-', 'bbbbbbbb-', 1)
    owner.run(f"INSERT INTO auth.sessions(id,user_id) VALUES('{other}','{user}');")
    other_auth = auth.replace(session, other)
    assert owner.run(f"SELECT count(*) FROM public.sync_session_reset_generations WHERE session_id='{other}';")[0] == '0'
    owner.run(auth + f"SELECT public.wipe_own_sync_data_v2(0,'{CAP}');")
    bindings = [owner.run(f"SELECT reset_generation FROM public.sync_session_reset_generations WHERE session_id='{existing}';")[0] for existing in (session, other)]
    owner.run(auth + initialize(owner=owner, user=user))
    assert owner.run(auth + f"SELECT public.is_current_sync_session_generation('{user}');")[0] == 't'
    assert owner.run(other_auth + f"SELECT public.is_current_sync_session_generation('{user}');")[0] == 'f'
    assert bindings == ['0', '0']
    deny(owner, other_auth, 'SELECT public.authorize_own_sync_blob_upload(1);')
    deny(owner, other_auth, f"INSERT INTO public.sync_folders(user_id,sync_id,encrypted_data,nonce) VALUES('{user}','stale','opaque','opaque');")
    deny(owner, other_auth, 'SELECT public.wipe_own_sync_data();')
    deny(owner, other_auth, f"SELECT public.wipe_own_sync_data_v2(1,'{WRONG}');")
    assert owner.run(f"SELECT reset_generation FROM public.user_sync_profiles WHERE id='{user}';")[0] == '1'
    print(f'PASS v2 freezes unbound existing sessions; profile={has_profile}; stale session cannot sync or wipe', flush=True)



def regression(owner):
    failures = 0
    for has_profile in (True, False):
        try:
            frozen_sessions_regression(owner, has_profile)
        except AssertionError:
            failures += 1
            print(f'FAIL v2 existing-session freeze; profile={has_profile}', flush=True)
    assert failures == 0, 'existing_session_freeze'

    # Pin the old security boundary: all of these still refuse the SAME session.
    user, session, auth = owner.seed()
    key = owner.capability(user, auth)
    result = json.loads(owner.run(auth + 'SELECT public.wipe_own_sync_data();')[0])
    nonce = result['reset_nonce']
    assert owner.run(auth + f"SELECT public.is_sync_read_format_compatible('{user}');")[0] == 'f'
    assert owner.run(auth + f"SELECT public.is_current_sync_session_generation('{user}');")[0] == 'f'
    deny(owner, auth, f"SELECT public.claim_own_sync_blob_deletion(ARRAY['{key}']);")
    deny(owner, auth, 'SELECT public.get_own_sync_blob_cleanup_status();')
    deny(owner, auth, 'SELECT public.authorize_own_sync_blob_upload(1);')
    print('PASS old list/delete/status and upload paths deny the wiping session at G', flush=True)
    # Red on the base: function is absent. No session switching or rebinding.
    out = json.loads(owner.run(auth + claim(capability=nonce, keys=[key]))[0])
    assert out['keys'] == [key] and out['pending'] == 1
    assert owner.run(f"SELECT reset_generation FROM public.sync_session_reset_generations WHERE session_id='{session}';")[0] == '0'
    for secret in (WRONG, ''):
        deny(owner, auth, claim(capability=secret))
    deny(owner, auth, claim(generation=0, capability=nonce))
    _, _, other_auth = owner.seed()
    deny(owner, other_auth, claim(capability=nonce, keys=[key]))
    deny(owner, auth, claim(capability=nonce, keys=[key.replace('/0/', '/1/')]))
    # Missing jobs cannot erase debt. Empty inventory is not settlement.
    owner.run(f"DELETE FROM public.sync_blob_cleanup_jobs WHERE user_id='{user}';")
    assert json.loads(owner.run(auth + claim(capability=nonce))[0])['pending'] == 1
    print('PASS capability-only same-session cleanup; wrong/absent/foreign/old authority refused; missing job stays pending', flush=True)

    # v2 receipt retries do not repeat deletion (a trigger would fail if they did).
    user, session, auth = owner.seed()
    owner.run(auth + f"INSERT INTO public.sync_folders(user_id,sync_id,encrypted_data,nonce) VALUES('{user}','fixture','opaque','opaque');")
    first = json.loads(owner.run(auth + f"SELECT public.wipe_own_sync_data_v2(0,'{CAP}');")[0])
    assert first['reset_generation'] == 1 and 'reset_nonce' not in first
    owner.run("CREATE FUNCTION public.reject_repeat_delete() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'unexpected repeat deletion'; END $$;"
              "CREATE TRIGGER reject_repeat_delete BEFORE DELETE ON public.sync_folders FOR EACH STATEMENT EXECUTE FUNCTION public.reject_repeat_delete();")
    retry = json.loads(owner.run(auth + f"SELECT public.wipe_own_sync_data_v2(0,'{CAP}');")[0])
    assert retry == {'reset_generation': 1}
    owner.run('DROP TRIGGER reject_repeat_delete ON public.sync_folders; DROP FUNCTION public.reject_repeat_delete();')
    deny(owner, auth, f"SELECT public.wipe_own_sync_data_v2(1,'{CAP}');")
    deny(owner, auth, f"SELECT public.wipe_own_sync_data_v2(0,'{WRONG}');")
    assert json.loads(owner.run(auth + claim())[0])['pending'] == 0
    owner.run(f"UPDATE public.user_subscriptions SET is_pro=false,status='none',billing_source=NULL,has_promo_access=false,promo_access_expires_at=NULL,trial_started_at=NULL,trial_expires_at=NULL,subscription_expires_at=now()-interval '30 days' WHERE user_id='{user}';")
    # The later wipe migration must preserve the earlier entitlement hint.
    _, error = owner.run(auth + initialize(owner=owner, user=user), 3)
    assert '42501' in error, 'entitlement must still refuse'
    assert 'Sync profile creation requires an active subscription' in error
    assert 'HINT:  SYNC_SUBSCRIPTION_REQUIRED' in error, 'entitlement hint missing'
    print('PASS full-chain post-wipe entitlement refusal retains message, 42501 and subscription hint', flush=True)
    assert owner.run(f"SELECT reset_generation FROM public.sync_session_reset_generations WHERE session_id='{session}';")[0] == '0'
    owner.run(f"UPDATE public.user_subscriptions SET is_pro=true,status='active',billing_source='revenuecat',subscription_expires_at=now()+interval '30 days' WHERE user_id='{user}';")
    owner.run(auth + initialize(owner=owner, user=user))
    deny(owner, auth, f"SELECT public.wipe_own_sync_data_v2(0,'{CAP}');")
    deny(owner, auth, claim())
    assert owner.run(f"SELECT reset_generation FROM public.user_sync_profiles WHERE id='{user}';")[0] == '1'
    print('PASS v2 idempotent receipt, client-held initialization, consumed replay refusal', flush=True)

    # SQL discovers legacy nested objects without stale-session Storage RLS.
    user, _, auth = owner.seed()
    legacy = user + '/legacy/nested/file.bin'
    owner.run(f"INSERT INTO storage.objects(bucket_id,name) VALUES('sync-attachments','{legacy}');")
    owner.run(auth + f"SELECT public.wipe_own_sync_data_v2(0,'{CAP}');")
    held = HeldTransaction(owner.fixture, claim(), auth)
    try:
        owner.busy(auth, initialize(owner=owner, user=user))
    finally:
        held.close()
    selected = json.loads(owner.run(auth + claim())[0])
    assert selected['legacyKeys'] == [legacy] and selected['pending'] == 1
    deny(owner, auth, initialize(owner=owner, user=user))
    repeated = json.loads(owner.run(auth + claim())[0])
    assert repeated['keys'] == [] and repeated['pending'] == 1
    assert owner.run(f"SELECT lease_until>now() FROM public.sync_blob_cleanup_jobs WHERE user_id='{user}';")[0] == 't'
    # Simulate Storage removal; it does not settle issued-capability debt.
    owner.run(f"DELETE FROM storage.objects WHERE name='{legacy}';")
    assert json.loads(owner.run(auth + claim())[0])['pending'] == 1
    deny(owner, auth, initialize(owner=owner, user=user))
    # Existing service worker is the settlement authority, after the lease and
    # conservative late-PUT horizon. Native SQL exercises its real receipt path.
    owner.run(f"UPDATE public.sync_blob_upload_reservations SET signed_until=now()-interval '2 days',put_horizon=now()-interval '2 days' WHERE user_id='{user}';"
              f"UPDATE public.sync_blob_cleanup_jobs SET lease_until=now()-interval '1 second',next_attempt=now()-interval '1 second' WHERE user_id='{user}';")
    leases = json.loads(owner.run(SERVICE + 'SELECT coalesce(jsonb_agg(t),\'[]\') FROM public.claim_sync_blob_cleanup_jobs(100) t;')[0])
    for lease in leases:
        if lease['user_id'] == user:
            owner.run(SERVICE + f"SELECT public.record_sync_blob_cleanup_attempt('{user}','{legacy}','{lease['lease']}',TRUE);")
    assert json.loads(owner.run(auth + claim())[0])['pending'] == 0
    owner.run(auth + initialize(owner=owner, user=user))
    print('PASS legacy inventory, owner fence, in-flight lease, settlement then initialization', flush=True)

    # The Edge may record its own successful late delete with the exact lease;
    # no worker dispatch or visible object listing is required to settle it.
    user, _, auth = owner.seed()
    key = owner.capability(user, auth)
    owner.run(auth + f"SELECT public.wipe_own_sync_data_v2(0,'{CAP}');")
    owner.run(f"UPDATE public.sync_blob_upload_reservations SET signed_until=now()-interval '2 days',put_horizon=now()-interval '2 days' WHERE user_id='{user}';")
    selected = json.loads(owner.run(auth + claim())[0])
    assert selected['keys'] == [key] and len(selected['leases']) == 1
    assert CAP not in json.dumps(selected) and 'nonce_hash' not in selected
    lease = selected['leases'][0]
    assert 'lease_until' in lease
    repeated = json.loads(owner.run(auth + claim())[0])
    assert repeated['keys'] == [] and repeated['pending'] == 1
    # Authenticated clients cannot assert their own delete receipts.
    deny(owner, auth, f"SELECT public.record_sync_blob_cleanup_attempt('{user}','{key}','{lease['lease']}',TRUE);")
    owner.run(SERVICE + f"SELECT public.record_sync_blob_cleanup_attempt('{user}','{key}','{lease['lease']}',TRUE);")
    assert json.loads(owner.run(auth + claim())[0])['pending'] == 0
    owner.run(auth + initialize(owner=owner, user=user))
    print('PASS unlisted issued inventory, exclusive leases and Edge late-success settlement without worker', flush=True)

    # Future wipes must also work for accounts that never configured sync.
    user, _, auth = owner.seed(initialize=False)
    owner.run(auth + f"SELECT public.wipe_own_sync_data_v2(0,'{CAP}');")
    assert json.loads(owner.run(auth + claim())[0])['pending'] == 0
    owner.run(auth + initialize(owner=owner, user=user))
    for routine in ('wipe_own_sync_data_v2(bigint,text)',
                    'claim_own_retired_sync_blob_cleanup(bigint,text,text[])'):
        for role in ('anon', 'service_role'):
            assert owner.run(f"SELECT has_function_privilege('{role}','public.{routine}','EXECUTE');")[0] == 'f'
    assert owner.run("SELECT to_regprocedure('public.get_own_sync_retirement_status()') IS NULL;")[0] == 't'
    print('PASS no-profile wipe, function ACLs; deferred C remains absent', flush=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--before-fix', action='store_true')
    parser.add_argument('--gate', action='store_true')
    parser.add_argument('--pg-bin', required=True)
    parser.add_argument('--psql', default=shutil.which('psql'))
    args = parser.parse_args()
    if args.gate:
        sys.path.insert(0, str(ROOT / 'tool/ci'))
        import run_postgres_tests as gate
        tools = gate.pg16_tools(os.environ)
        assert tools, 'PG16 tools required'
        return gate.run_suite(ROOT, tools, os.environ, sys.stdout, tests=(Path(__file__).name,))
    # Later replacements must not repair the historical before-fix control.
    excluded = [MIGRATION] + [
        path.name for path in (ROOT / 'supabase/migrations').glob('*.sql')
        if path.name > MIGRATION] if args.before_fix else []
    with contextlib.redirect_stdout(io.StringIO()):
        fixture = PostgresMigrationFixture(args.pg_bin, args.psql,
            exclude_migrations=excluded)
        fixture.__enter__()
    try:
        owner = OwnerFixture(fixture)
        owner.enable_reset_build()
        regression(owner)
    finally:
        fixture.close()
    print('PostgreSQL wipe capability regression: PASS')
    return 0


if __name__ == '__main__':
    try:
        sys.exit(main())
    except AssertionError as error:
        # SQL diagnostics can include the synthetic capability passed in a
        # statement. Publish only a categorical control/failure verdict.
        reason = 'capability_function_missing' if '42883' in str(error) else 'assertion'
        print(f'PostgreSQL wipe capability regression: FAIL (reason={reason})')
        sys.exit(1)
