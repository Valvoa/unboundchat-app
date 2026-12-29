#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Real PG16 rows for the passphrase-proof session rebind (chatapp-td8zd S1).

Every S1 rule is one row. --before-fix excludes S1 and later migrations; every
row then fails because the RPCs are absent (the red control). The in-run v1
controls (foreign-session rebind, idempotent replay, PT409 without a HINT)
stay red on purpose: v1 initialize is byte-equal for shipped builds 238-243.
R and H are synthetic. No hosted services.
"""
import argparse
import base64
import contextlib
import hashlib
import io
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

from audit_sync_owner_admission_test import HeldTransaction, OwnerFixture, SERVICE
from postgres_migration_fixture import IDENTITY_CUTOFF, IDENTITY_RPC, PostgresMigrationFixture, current_identity_contract

ROOT = Path(__file__).resolve().parents[2]
MIGRATION = '20261120115403_sync_session_passphrase_rebind.sql'
SEED_SALT = 'AAAAAAAAAAAAAAAAAAAAAA=='
SEED_VERIFIER = 'AAAAAAAAAAAAAAAAAAAAAA=='
NONCE = 'AAAAAAAAAAAAAAAA'
PARAMS = 'SELECT public.get_own_sync_rebind_parameters();'
NEW_TABLES = ('sync_rebind_verifiers', 'sync_rebind_attempts',
              'sync_rebind_floors', 'sync_reset_qa_users')
ALL_TABLES = NEW_TABLES + ('sync_reset_rollout_config', 'sync_reset_rollout_audit')
PUBLIC_RPCS = (
    'initialize_own_sync_encryption_v2(text,text,text,text,bigint,text)',
    'confirm_own_sync_rebind_verifier(bigint,text,text,text,boolean)',
    'get_own_sync_rebind_parameters()',
    'rebind_own_sync_session(bigint,text)',
    'erase_own_sync_data(bigint,text)',
)
PRIVATE_HELPERS = (
    'is_sync_reset_supported(uuid)', 'sync_rebind_proof_digest(text)',
    'sync_rebind_decode_hash(text)', 'refuse_sync_rollback_preference()',
    'audit_sync_reset_rollout_flip()',
    'reject_sync_reset_rollout_change()',
)


def b64(raw):
    return base64.b64encode(raw).decode()


CAP = b64(bytes(32))
CAP2 = b64(bytes([2]) * 32)
CAP3 = b64(bytes([3]) * 32)


def salt_for(generation):
    return b64(bytes([generation + 1]) * 32)


def verifier_for(generation):
    return b64(bytes([0x40 + generation]) * 28)


class Secret:
    """R for one (user, generation) and H = SHA-256(R), as the client derives them."""

    def __init__(self, label):
        self.raw = hashlib.sha256(b'unboundchat-test-R|' + label.encode()).digest()
        self.r = b64(self.raw)
        self.h_raw = hashlib.sha256(self.raw).digest()
        self.h = b64(self.h_raw)

    def needles(self):
        return [self.r, self.r.rstrip('='), self.raw.hex(),
                self.h, self.h.rstrip('='), self.h_raw.hex()]


def init(salt, verifier, capability=None, generation=None, h=None, v2=True, *, owner=None, expected=0):
    args = [f"p_encryption_salt=>'{salt}'", f"p_verifier_ciphertext=>'{verifier}'",
            f"p_verifier_nonce=>'{NONCE}'"]
    if capability is not None:
        args += [f"p_reset_nonce=>'{capability}'", f'p_reset_generation=>{generation}']
    if h is not None:
        args.append(f"p_rebind_verifier_hash=>'{h}'")
    if owner is None:
        # The S1 apply/rollback replay sends the original release wire shapes.
        name = 'initialize_own_sync_encryption_v2' if v2 else 'initialize_own_sync_encryption'
    else:
        name = IDENTITY_RPC
        args += [f"p_expected_owner=>'{owner}'", f"p_expected_generation=>{expected}"]
    return f"SELECT reset_generation FROM public.{name}({','.join(args)});"


def rebind(generation, proof):
    return f"SELECT public.rebind_own_sync_session({generation},'{proof}');"


def confirm(generation, proof, salt, verifier, repair=False):
    return (f"SELECT public.confirm_own_sync_rebind_verifier({generation},'{proof}',"
            f"'{salt}','{verifier}',{str(repair).lower()});")


def claim(generation, capability=CAP):
    return (f"SELECT public.claim_own_retired_sync_blob_cleanup({generation},"
            f"'{capability}',ARRAY[]::text[]);")


def current(user):
    return f"SELECT public.is_current_sync_session_generation('{user}');"


def binding(session):
    return ('SELECT reset_generation FROM public.sync_session_reset_generations '
            f"WHERE session_id='{session}';")


BOOTSTRAP = 'SELECT public.bootstrap_sync_ciphertext_session_v3();'


def folder_write(user, label):
    return ("INSERT INTO public.sync_folders(user_id,sync_id,encrypted_data,nonce) "
            f"VALUES('{user}','{label}','opaque','opaque');")


def headers(value):
    """request.headers exactly as PostgREST sets it (lower-cased keys, JSON)."""
    return f"SET request.headers='{value}';"


# Every spelling a client could send that PostgREST could read as a rollback,
# plus an unreadable value (refused: fail closed).
ROLLBACK_HEADERS = (
    '{"prefer":"tx=rollback"}',
    '{"accept":"application/json","prefer":"return=representation, tx=rollback"}',
    '{"prefer":"count=exact,tx=rollback,return=minimal"}',
    '{"Prefer":"TX = Rollback"}',
    '{"prefer":"tx=\\"rollback\\""}',
    '{"prefer":"return=minimal","prefer":"tx=rollback"}',
    'not-json',
)
# The normal path: no header, other headers, and the commit preference.
NORMAL_HEADERS = (None, '{}', '{"prefer":"tx=commit"}',
                  '{"prefer":"return=minimal","x-tx":"tx=rollback-not"}')


class Rebind:
    def __init__(self, owner):
        self.owner = owner
        self.fixture = owner.fixture
        self.sessions = 0

    def run(self, sql, expected=0):
        return self.owner.run(sql, expected)

    def attempt(self, sql):
        result = subprocess.run(self.fixture.args, input=sql, text=True,
                                capture_output=True, timeout=8)
        return result.returncode, result.stdout.strip(), result.stderr

    def json(self, auth, sql):
        return json.loads(self.run(auth + sql)[0])

    def refused(self, auth, sql, sqlstate, text=None):
        code, out, error = self.attempt(auth + sql)
        assert code == 3 and f'ERROR:  {sqlstate}:' in error, (sqlstate, error)
        assert text is None or text in error, (text, error)
        return out, error

    def seed(self, initialize=True):
        return self.owner.seed(initialize=initialize)

    def session(self, user, auth):
        """Another live Auth session of the same account."""
        self.sessions += 1
        sid = f'cccccccc-cccc-4ccc-8ccc-{self.sessions:012d}'
        self.run(f"INSERT INTO auth.sessions(id,user_id) VALUES('{sid}','{user}');")
        return sid, with_session(auth, sid)

    def initialize(self, auth, salt, verifier, capability=None, generation=None, h=None, *, expected=0):
        if not current_identity_contract(self.fixture):
            return init(salt, verifier, capability, generation, h)
        owner = re.search(r"request.jwt.claim.sub='([0-9a-f-]+)'", auth).group(1)
        return init(salt, verifier, capability, generation, h,
                    owner=owner, expected=generation if generation is not None else expected)

    def reset(self, auth, generation, h=None, capability=CAP, verifier=None, v2=True):
        """A 244 initiator: wipe_v2 with the capability first, then initialize."""
        self.run(auth + f"SELECT public.wipe_own_sync_data_v2({generation},'{capability}');")
        args = (salt_for(generation + 1), verifier or verifier_for(generation + 1),
                capability, generation + 1, h)
        if not v2 and not current_identity_contract(self.fixture):
            call = init(*args, v2=False)
        else:
            call = self.initialize(auth, *args)
        return self.run(auth + call)[0]

    def count(self, table, user):
        return int(self.run(f"SELECT count(*) FROM public.{table} WHERE user_id='{user}';")[0])

    def failures(self, user):
        out = self.run('SELECT coalesce(cardinality(failure_times),0) FROM '
                       f"public.sync_rebind_attempts WHERE user_id='{user}';")[0]
        return int(out or 0)


def with_session(auth, session):
    found = re.search(r'"session_id": "([0-9a-f-]+)"', auth).group(1)
    return auth.replace(found, session)


def session_of(auth):
    return re.search(r'"session_id": "([0-9a-f-]+)"', auth).group(1)


def proof_rows(t):
    user, _, auth = t.seed()
    pinned, pinned_auth = t.session(user, auth)
    thief, thief_auth = t.session(user, auth)
    other, other_auth = t.session(user, auth)
    secret = Secret('proof-' + user)
    assert t.reset(auth, 0, secret.h) == '1'
    for sid in (pinned, thief, other):
        assert t.run(binding(sid))[0] == '0'
    assert t.run(pinned_auth + current(user))[0] == 'f'
    params = t.json(pinned_auth, PARAMS)
    assert params == {'state': 'rebind_available', 'reset_generation': 1,
                      'encryption_salt': salt_for(1), 'remaining': 10,
                      'reset_supported': False, 'max_attempts': 10}, params
    assert t.json(auth, PARAMS)['state'] == 'current'
    print('PASS parameters: salt and G for a pinned session, never H; the initiator is current', flush=True)

    # A stolen token without the passphrase gets nothing.
    assert t.run(thief_auth + 'SELECT count(*) FROM public.user_sync_profiles;')[0] == '0'
    for table in ALL_TABLES:
        t.refused(thief_auth, f'SELECT count(*) FROM public.{table};', '42501')
    guess = Secret('guess-' + user)
    assert t.json(thief_auth, rebind(1, guess.r)) == {'status': 'wrong_passphrase', 'remaining': 9}
    # H alone cannot rebind: H sent as the proof is just a wrong guess.
    assert t.json(thief_auth, rebind(1, secret.h)) == {'status': 'wrong_passphrase', 'remaining': 8}
    assert t.run(thief_auth + current(user))[0] == 'f' and t.run(binding(thief))[0] == '0'
    assert t.failures(user) == 2
    print('PASS stolen token: no profile, no table access, guesses counted; H alone is refused', flush=True)

    # Before the rebind the pinned device can neither bootstrap nor write.
    assert t.run(pinned_auth + BOOTSTRAP)[0] == 'f'
    code, _, _ = t.attempt(pinned_auth + folder_write(user, 'pinned-before'))
    assert code != 0
    # The right proof rebinds only the calling session.
    assert t.json(pinned_auth, rebind(1, secret.r)) == {'status': 'rebound', 'reset_generation': 1}
    assert t.run(pinned_auth + current(user))[0] == 't'
    assert t.run(binding(other))[0] == '0' and t.run(binding(thief))[0] == '0'
    assert t.run(pinned_auth + 'SELECT count(*) FROM public.user_sync_profiles;')[0] == '1'
    # ... and the rebound device syncs again: bootstrap, then a sync write.
    assert t.run(pinned_auth + BOOTSTRAP)[0] == 't'
    t.run(pinned_auth + folder_write(user, 'pinned-after'))
    assert t.run(pinned_auth + "SELECT count(*) FROM public.sync_folders WHERE sync_id='pinned-after';")[0] == '1'
    assert t.run(other_auth + BOOTSTRAP)[0] == 'f'
    print('PASS after "rebound": bootstrap_sync_ciphertext_session_v3() is true and a sync write lands; '
          'before it, and for another pinned session, bootstrap is false and the write is refused', flush=True)
    # "Already current" comes before the counter; an older G is not counted.
    assert t.json(pinned_auth, rebind(1, guess.r)) == {'status': 'current', 'reset_generation': 1}
    assert t.json(other_auth, rebind(0, secret.r)) == {'status': 'stale_generation', 'reset_generation': 1}
    assert t.failures(user) == 2
    # C-c1: S1 never writes the shipped builds' profile counter.
    assert t.run(f"SELECT failed_decryption_attempts FROM public.user_sync_profiles WHERE id='{user}';")[0] == '0'
    print('PASS proof accepted for the calling session only; already-current and stale G never count; profile counter untouched', flush=True)


def prefer_rows(t):
    """PostgREST `Prefer: tx=rollback` is refused before any compare."""
    user, _, auth = t.seed()
    pinned, pinned_auth = t.session(user, auth)
    secret, wrong = Secret('prefer-' + user), Secret('prefer-wrong-' + user)
    assert t.reset(auth, 0, secret.h) == '1'
    t.run(f"INSERT INTO public.sync_reset_qa_users(user_id) VALUES('{user}');")
    args = (salt_for(1), verifier_for(1))
    anonymous = "SET request.jwt.claim.role='authenticated';SET ROLE authenticated;"
    erase = f"SELECT public.erase_own_sync_data(1,'{CAP2}');"

    def snapshot():
        return (t.failures(user), t.run(binding(pinned))[0],
                t.run("SELECT coalesce(string_agg(source||':'||reset_generation||':'||"
                      "encode(verifier_hash,'hex'),','),'') FROM public.sync_rebind_verifiers "
                      f"WHERE user_id='{user}';")[0],
                t.run(f"SELECT reset_generation||'|'||encryption_salt FROM public.user_sync_profiles WHERE id='{user}';")[0],
                t.count('sync_rebind_floors', user), t.count('sync_encryption_reset_guards', user))

    # The four S1 RPCs that write: each would answer while a rollback undoes
    # its write. The anonymous call shows the guard runs before the caller check.
    guarded = (
        ('rebind:right', pinned_auth, rebind(1, secret.r)),
        ('rebind:wrong', pinned_auth, rebind(1, wrong.r)),
        ('rebind:anonymous', anonymous, rebind(1, wrong.r)),
        ('confirm:matches', auth, confirm(1, secret.r, *args)),
        ('confirm:mismatch', auth, confirm(1, wrong.r, *args)),
        ('confirm:repair', auth, confirm(1, wrong.r, *args, repair=True)),
        ('initialize', auth, t.initialize(auth, *args, expected=1)),
        ('erase', auth, erase),
    )
    before = snapshot()
    refusals = 0
    for value in ROLLBACK_HEADERS:
        for label, prefix, sql in guarded:
            request_headers = value
            expected = 'ERROR:  PT400: sync_rollback_refused'
            if label == 'erase' and t.owner.reset_header:
                if value.startswith('{'):
                    request_headers = '{"x-unbound-app-build":"638",' + value[1:]
                if not value.startswith('{') or value.count('"prefer":') > 1:
                    expected = 'ERROR:  PT426: sync_reset_update_required'
            code, out, error = t.attempt(prefix + headers(request_headers) + sql)
            assert code == 3 and expected in error, (label, value, error)
            assert out == '' and 'DETAIL:' not in error and 'HINT:' not in error, (label, value)
            assert not any(needle in error for needle in secret.needles() + wrong.needles())
            refusals += 1
    # The PostgREST transaction shape: SET LOCAL inside the call's transaction.
    for label, prefix, sql in guarded:
        code, out, error = t.attempt('BEGIN;' + prefix + "SET LOCAL request.headers='{\"x-unbound-app-build\":\"638\",\"prefer\":\"tx=rollback\"}';"
                                     + sql + 'ROLLBACK;')
        assert code == 3 and 'ERROR:  PT400: sync_rollback_refused' in error and out == '', (label, error)
        refusals += 1
    assert snapshot() == before, (before, snapshot())
    # Reads have no write to undo: parameters still answer.
    assert t.json(pinned_auth + headers(ROLLBACK_HEADERS[0]), PARAMS)['state'] == 'rebind_available'
    print(f'PASS Prefer tx=rollback: rebind, confirm/repair, initialize_v2 and erase refused '
          f'with no detail ({refusals} calls, {len(ROLLBACK_HEADERS)} header forms); no verdict, '
          'no counter, H, binding or generation change; parameters (read-only) still answer', flush=True)

    # Why: without the guard a rolled-back call returns its verdict and the
    # count is undone (what tx=rollback would do if the override were on).
    code, out, _ = t.attempt('BEGIN;' + pinned_auth + rebind(1, wrong.r) + 'ROLLBACK;')
    assert code == 0 and json.loads(out) == {'status': 'wrong_passphrase', 'remaining': 9}, out
    assert t.failures(user) == 0
    # The normal path, with no header, other headers or tx=commit, is unchanged.
    for index, value in enumerate(NORMAL_HEADERS, start=1):
        prefix = headers(value) if value is not None else 'RESET request.headers;'
        assert t.json(pinned_auth + prefix, rebind(1, wrong.r)) == {
            'status': 'wrong_passphrase', 'remaining': 10 - index}, value
        assert t.json(auth + prefix, confirm(1, secret.r, *args)) == {'status': 'matches'}, value
        assert t.run(auth + prefix + t.initialize(auth, *args, expected=1))[0] == '1', value
    assert t.failures(user) == len(NORMAL_HEADERS)
    commit = headers(NORMAL_HEADERS[2])
    assert t.json(auth + commit, confirm(1, wrong.r, *args)) == {'status': 'mismatch'}
    t.refused(commit + anonymous, rebind(1, wrong.r), '42501', 'sync_rebind_denied')
    assert t.json(pinned_auth + commit, rebind(1, secret.r)) == {'status': 'rebound', 'reset_generation': 1}
    assert t.json(auth + headers('{"x-unbound-app-build":"638","prefer":"tx=commit"}'), erase)['reset_generation'] == 2
    assert t.count('sync_rebind_floors', user) == 1
    print('PASS without the rollback preference: guesses count, confirm answers, initialize_v2, rebind '
          'and erase run; control: a caller-rolled-back rebind answers and its count is undone', flush=True)
    return refusals


def assert_cutoff_v1_denial(t, auth, sid):
    signature = 'public.initialize_own_sync_encryption(text,text,text,text,bigint)'
    execute = t.run(f"SELECT has_function_privilege('authenticated','{signature}','EXECUTE');")[0]
    assert execute == 'f', 'cutoff must revoke the authenticated grant'
    row = f"SELECT to_jsonb(b)::text FROM public.sync_session_reset_generations b WHERE session_id='{sid}';"
    before = t.run(row)[0]
    assert before, 'fixture must contain a session binding'
    # Typed NULLs check the ACL independently of the initializer body.
    probe = 'SELECT public.initialize_own_sync_encryption(NULL::text,NULL::text,NULL::text,NULL::text,NULL::bigint);'
    t.refused(auth, probe, '42501', 'permission denied for function initialize_own_sync_encryption')
    assert t.run(row)[0] == before, 'denied v1 call changed the session binding'


def s10c_rows(t, *, cutoff):
    victim, victim_session, _ = t.seed()
    _, _, attacker_auth = t.seed(initialize=False)
    forged = with_session(attacker_auth, victim_session)
    t.refused(forged, t.initialize(forged, salt_for(0), verifier_for(0), h=Secret('s10c').h),
              'P0001', 'Stale sync reset generation')
    owner_sql = f"SELECT user_id FROM public.sync_session_reset_generations WHERE session_id='{victim_session}';"
    assert t.run(owner_sql)[0] == victim
    if cutoff:
        assert_cutoff_v1_denial(t, forged, victim_session)
    # Liveness comes first in the rebind, so a forged session id is PT401.
    t.refused(forged, rebind(0, Secret('s10c').r), 'PT401', 'device_session_revoked')
    print('PASS S10c: initialize_v2 never moves another account\'s session binding; rebind refuses it as not live', flush=True)


def idempotent_rows(t, *, cutoff):
    user, _, auth = t.seed()
    t.run(f"INSERT INTO public.sync_rebind_attempts(user_id,failure_times) VALUES('{user}',ARRAY[now()]);")
    h = Secret('idem-' + user)
    t.refused(auth, t.initialize(auth, SEED_SALT, SEED_VERIFIER, h=h.h), 'P0001',
              'Rebind verifier requires a reset or first setup')
    assert t.run(auth + t.initialize(auth, SEED_SALT, SEED_VERIFIER))[0] == '0'
    assert t.count('sync_rebind_verifiers', user) == 0
    assert t.failures(user) == 1
    print('PASS v1 idempotent branch through v2: an H is refused, none is written, no counter is cleared', flush=True)

    pinned, pinned_auth = t.session(user, auth)
    assert t.reset(auth, 0, h.h) == '1'
    assert t.count('sync_rebind_attempts', user) == 0
    assert t.run(f"SELECT source||':'||reset_generation||':'||encode(verifier_hash,'base64') FROM public.sync_rebind_verifiers WHERE user_id='{user}';")[0] == f'initialize:1:{h.h}'
    t.refused(pinned_auth, t.initialize(pinned_auth, salt_for(1), verifier_for(1), expected=1), 'P0001', 'Stale sync reset generation')
    assert t.run(binding(pinned))[0] == '0'
    if cutoff:
        assert_cutoff_v1_denial(t, pinned_auth, pinned)
    print('PASS capability branch writes H for G and clears the failures; a pinned session cannot take the idempotent branch', flush=True)
    fresh, _, fresh_auth = t.seed(initialize=False)
    first = Secret('first-' + fresh)
    t.run(f"INSERT INTO public.sync_rebind_attempts(user_id,failure_times) VALUES('{fresh}',ARRAY[now()]);")
    assert t.run(fresh_auth + t.initialize(fresh_auth, salt_for(0), verifier_for(0), h=first.h))[0] == '0'
    assert t.run(f"SELECT source||':'||reset_generation||':'||encode(verifier_hash,'base64') FROM public.sync_rebind_verifiers WHERE user_id='{fresh}';")[0] == f'initialize:0:{first.h}'
    assert t.count('sync_rebind_attempts', fresh) == 0
    t.refused(fresh_auth, t.initialize(fresh_auth, salt_for(0), verifier_for(0), h='bm90LTMyLWJ5dGVz'),
              'P0001', 'Invalid rebind verifier')
    print('PASS first setup writes H; a malformed H is refused', flush=True)


def backfill_rows(t):
    user, _, auth = t.seed()
    pinned, pinned_auth = t.session(user, auth)
    other, other_auth = t.session(user, auth)
    secret = Secret('backfill-' + user)
    # A generation set up without H (243-staged, or the PGRST202 v1 fallback).
    assert t.reset(auth, 0, v2=False) == '1'
    params = t.json(pinned_auth, PARAMS)
    assert params['state'] == 'rebind_unavailable' and params['reason'] == 'no_verifier', params
    assert 'encryption_salt' not in params
    assert t.json(pinned_auth, rebind(1, secret.r)) == {'status': 'rebind_unavailable', 'reason': 'no_verifier'}
    assert t.count('sync_rebind_attempts', user) == 0
    # Stale key: an older salt, another verifier, or another G change nothing.
    for g, salt, verifier in ((1, SEED_SALT, verifier_for(1)), (1, salt_for(1), SEED_VERIFIER),
                              (0, salt_for(1), verifier_for(1))):
        assert t.json(auth, confirm(g, secret.r, salt, verifier)) == {'status': 'stale'}
    assert t.count('sync_rebind_verifiers', user) == 0
    # Only a current session confirms.
    t.refused(pinned_auth, confirm(1, secret.r, salt_for(1), verifier_for(1)), 'P0001',
              'Stale sync reset generation')
    assert t.count('sync_rebind_verifiers', user) == 0
    print('PASS stale-key backfill refused (salt, verifier, G); pinned confirm refused; no H written', flush=True)

    args = (salt_for(1), verifier_for(1))
    assert t.json(auth, confirm(1, secret.r, *args)) == {'status': 'stored'}
    assert t.json(auth, confirm(1, secret.r, *args)) == {'status': 'matches'}
    wrong = Secret('backfill-wrong-' + user)
    assert t.json(auth, confirm(1, wrong.r, *args)) == {'status': 'mismatch'}
    stored = f"SELECT source||':'||encode(verifier_hash,'base64') FROM public.sync_rebind_verifiers WHERE user_id='{user}' AND reset_generation=1;"
    assert t.run(stored)[0] == f'confirm:{secret.h}'
    print('PASS backfill stores H once (set-once); a mismatch changes nothing', flush=True)
    # N8: the repair replaces H only under the backfill rule.
    t.refused(other_auth, confirm(1, wrong.r, *args, repair=True), 'P0001',
              'Stale sync reset generation')
    assert t.json(auth, confirm(1, wrong.r, *args, repair=True)) == {'status': 'repaired'}
    assert t.run(stored)[0] == f'repair:{wrong.h}'
    assert t.json(auth, confirm(1, secret.r, *args, repair=True)) == {'status': 'repaired'}
    assert t.json(pinned_auth, rebind(1, secret.r))['status'] == 'rebound'
    print('PASS N8 repair: only a current session with the current salt and verifier replaces H', flush=True)


def n5_rows(t):
    # N5: a pinned session reads no profile, whatever the verifier format.
    for label, prefix in (('v1', ''), ('v2', 'v2:'), ('v3', 'v3:')):
        user, _, auth = t.seed()
        pinned, pinned_auth = t.session(user, auth)
        assert t.reset(auth, 0, Secret('n5-' + user).h) == '1'
        if prefix:
            # Install the format directly; the row is about the read fence.
            t.run("SET session_replication_role=replica;"
                  f"UPDATE public.user_sync_profiles SET verifier_ciphertext='{prefix}'||verifier_ciphertext WHERE id='{user}';")
        else:
            assert t.run(auth + 'SELECT count(*) FROM public.user_sync_profiles;')[0] == '1'
        assert t.run(pinned_auth + 'SELECT count(*) FROM public.user_sync_profiles;')[0] == '0', label
        assert t.run(pinned_auth + f"SELECT public.is_sync_read_format_compatible('{user}');")[0] == 'f'
        params = t.json(pinned_auth, PARAMS)
        assert not any('verifier' in key for key in params), params
    print('PASS N5: a pinned session cannot SELECT the profile with v1, v2: or v3: material; no verifier in parameters', flush=True)


def lockout_rows(t):
    user, _, auth = t.seed()
    secret = Secret('lock-' + user)
    (b, b_auth), (_, c_auth), (_, d_auth) = [t.session(user, auth) for _ in range(3)]
    assert t.reset(auth, 0, secret.h) == '1'
    for attempt in range(1, 10):
        assert t.json(c_auth, rebind(1, Secret(f'lock-wrong-{attempt}-{user}').r)) == {
            'status': 'wrong_passphrase', 'remaining': 10 - attempt}
    assert t.json(c_auth, rebind(1, Secret('lock-wrong-10-' + user).r)) == {
        'status': 'locked', 'remaining': 0, 'retry_after_s': 86400}
    locked = t.json(b_auth, rebind(1, secret.r))
    assert locked['status'] == 'locked' and 86000 < locked['retry_after_s'] <= 86400, locked
    assert t.run(binding(b))[0] == '0'
    params = t.json(b_auth, PARAMS)
    assert params['state'] == 'locked' and 'encryption_salt' not in params, params
    print('PASS lockout: the 10th failure locks for 24 h; the right proof is refused while locked', flush=True)

    until = f"SELECT locked_until FROM public.sync_rebind_attempts WHERE user_id='{user}';"
    before = t.run(until)[0]
    # Flat (N4): a synced device clears nothing.
    assert t.json(auth, confirm(1, secret.r, salt_for(1), verifier_for(1)))['status'] in ('matches', 'stored')
    assert t.run(auth + t.initialize(auth, salt_for(1), verifier_for(1), expected=1))[0] == '1'
    t.run(auth + 'SELECT public.increment_own_failed_decryption_attempts();'
          'SELECT public.reset_own_failed_decryption_attempts();')
    assert t.run(until)[0] == before
    print('PASS flat lockout: confirm, idempotent initialize and the profile counter RPCs leave it', flush=True)

    # 24 h later the counter starts again at 0.
    t.run(f"UPDATE public.sync_rebind_attempts SET locked_until=now()-interval '1 second' WHERE user_id='{user}';")
    assert t.json(d_auth, rebind(1, Secret('lock-after-' + user).r)) == {
        'status': 'wrong_passphrase', 'remaining': 9}
    # Sliding window: failures older than 24 h fall out.
    t.run("UPDATE public.sync_rebind_attempts SET failure_times=ARRAY(SELECT now()-interval '25 hours' "
          f"FROM generate_series(1,9)) WHERE user_id='{user}';")
    assert t.json(d_auth, rebind(1, Secret('lock-window-' + user).r)) == {
        'status': 'wrong_passphrase', 'remaining': 9}
    assert t.json(b_auth, rebind(1, secret.r))['status'] == 'rebound'
    # A new reset by the initiator clears the failures (H10).
    assert t.reset(auth, 1, Secret('lock-next-' + user).h, capability=CAP2) == '2'
    assert t.count('sync_rebind_attempts', user) == 0
    print('PASS after 24 h the window restarts at 0; old failures slide out; a new reset clears them', flush=True)


def floor_rows(t):
    user, _, auth = t.seed()
    survivor, survivor_auth = t.session(user, auth)
    secret = Secret('erase-' + user)
    erase = f"SELECT public.erase_own_sync_data(0,'{CAP}');"
    # N7: the server refuses the erase while the reset is hidden for this account.
    t.refused(auth, erase, '42501', 'sync_reset_unavailable')
    assert t.run(f"SELECT reset_generation FROM public.user_sync_profiles WHERE id='{user}';")[0] == '0'
    assert t.json(auth, PARAMS)['reset_supported'] is False
    t.run(f"INSERT INTO public.sync_reset_qa_users(user_id) VALUES('{user}');")
    assert t.json(auth, PARAMS)['reset_supported'] is True
    assert t.json(auth, erase)['reset_generation'] == 1
    assert t.json(auth, erase) == {'reset_generation': 1}   # receipt retry
    assert t.run(f"SELECT floor_generation FROM public.sync_rebind_floors WHERE user_id='{user}';")[0] == '1'
    assert t.run(auth + t.initialize(auth, salt_for(1), verifier_for(1), CAP, 1, secret.h))[0] == '1'
    params = t.json(survivor_auth, PARAMS)
    assert params['state'] == 'rebind_unavailable' and params['reason'] == 'erased', params
    assert t.json(survivor_auth, rebind(1, secret.r)) == {'status': 'rebind_unavailable', 'reason': 'erased'}
    assert t.run(binding(survivor))[0] == '0' and t.failures(user) == 0
    print('PASS privacy-erase floor: refused while hidden; QA account erases; a surviving session never rebinds', flush=True)
    # Sessions first seen after the erase sit at the floor; a later reset rebinds them.
    _, fresh_auth = t.session(user, auth)
    assert t.run(fresh_auth + current(user))[0] == 't'
    later = Secret('erase-later-' + user)
    assert t.reset(auth, 1, later.h, capability=CAP2) == '2'
    assert t.json(fresh_auth, rebind(2, later.r))['status'] == 'rebound'
    assert t.json(survivor_auth, rebind(2, later.r)) == {'status': 'rebind_unavailable', 'reason': 'erased'}
    assert t.count('sync_rebind_verifiers', user) == 1
    print('PASS a session above the floor rebinds after a later reset; the survivor still cannot', flush=True)


def flag_rows(t):
    audit = ("SELECT string_agg(coalesce(from_enabled::text,'null')||'>'||to_enabled||'@'||"
             "changed_by_session_role,',' ORDER BY id) FROM public.sync_reset_rollout_audit;")
    start = t.run(audit)[0]
    assert start.startswith('null>false@'), start
    user, _, auth = t.seed()
    assert t.json(auth, PARAMS)['reset_supported'] is False
    t.run('UPDATE public.sync_reset_rollout_config SET reset_enabled=TRUE WHERE singleton;')
    t.run('UPDATE public.sync_reset_rollout_config SET reset_enabled=TRUE WHERE singleton;')
    assert t.json(auth, PARAMS)['reset_supported'] is True
    t.run('UPDATE public.sync_reset_rollout_config SET reset_enabled=FALSE WHERE singleton;')
    assert t.json(auth, PARAMS)['reset_supported'] is False
    rows = t.run(audit)[0].split(',')
    assert rows[-2:] == ['false>true@synthetic_owner', 'true>false@synthetic_owner'], rows
    assert len(rows) == len(start.split(',')) + 2
    t.refused('', 'UPDATE public.sync_reset_rollout_audit SET to_enabled=TRUE;', '42501')
    t.refused('', 'DELETE FROM public.sync_reset_rollout_audit;', '42501')
    t.refused('', 'TRUNCATE public.sync_reset_rollout_audit;', '42501')
    t.refused('', 'DELETE FROM public.sync_reset_rollout_config;', '42501')
    print('PASS flag: off by default, one audit row per real flip (who, from, to), audit append-only, row kept', flush=True)


def cleanup_hint_rows(t):
    user, _, auth = t.seed()
    t.owner.capability(user, auth)
    t.run(auth + f"SELECT public.wipe_own_sync_data_v2(0,'{CAP}');")
    t.run(auth + claim(1))
    _, error = t.refused(auth, t.initialize(auth, salt_for(1), verifier_for(1), CAP, 1, Secret('hint-' + user).h),
                         'PT409', 'sync_blob_cleanup_pending')
    assert 'HINT:  SYNC_CLEANUP_LEASES' in error, error
    assert t.count('sync_rebind_verifiers', user) == 0
    user, _, auth = t.seed()
    t.run(f"INSERT INTO storage.objects(bucket_id,name) VALUES('sync-attachments','{user}/legacy/file.bin');")
    t.run(auth + f"SELECT public.wipe_own_sync_data_v2(0,'{CAP}');")
    _, error = t.refused(auth, t.initialize(auth, salt_for(1), verifier_for(1), CAP, 1, Secret('hint2-' + user).h),
                         'PT409', 'sync_blob_cleanup_pending')
    assert 'HINT:  SYNC_CLEANUP_LEGACY_OBJECTS' in error, error
    assert t.count('sync_encryption_reset_guards', user) == 1 and t.count('sync_rebind_verifiers', user) == 0
    print('PASS PT409 HINT tells leases from legacy objects and nothing is written', flush=True)


# 34 first-version paths + no_verifier, confirm stored, the 10th-failure
# lock, erased (and its parameters) + the two Prefer refusals.
LEAK_PATHS = 41


def leak_rows(t):
    user, _, auth = t.seed()
    pinned, pinned_auth = t.session(user, auth)
    secret, wrong = Secret('leak-' + user), Secret('leak-wrong-' + user)
    needles = secret.needles() + wrong.needles()
    outputs = []
    paths = 0

    def call(prefix, sql, sqlstate=None):
        nonlocal paths
        code, out, error = t.attempt(prefix + sql)
        if sqlstate:
            assert code == 3 and f'ERROR:  {sqlstate}:' in error, (sqlstate, error)
        else:
            assert code == 0, error
        outputs.append(out + '\n' + error)
        paths += 1
        return out

    anonymous = "SET request.jwt.claim.role='authenticated';SET ROLE authenticated;"
    args = (salt_for(1), verifier_for(1))
    call(anonymous, rebind(1, wrong.r), '42501')
    call(anonymous, confirm(1, wrong.r, *args), '42501')
    no_profile_user, _, no_profile_auth = t.seed(initialize=False)
    call(no_profile_auth, rebind(0, wrong.r))
    t.run(auth + f"SELECT public.wipe_own_sync_data_v2(0,'{CAP}');")
    call(pinned_auth, rebind(1, wrong.r))                                 # reset_pending
    t.run(auth + t.initialize(auth, *args, CAP, 1, secret.h))
    _, revoked_auth = t.session(user, auth)
    t.run(f"UPDATE auth.sessions SET not_after=now()-interval '1 second' WHERE id='{session_of(revoked_auth)}';")
    call(revoked_auth, rebind(1, wrong.r), 'PT401')
    call(revoked_auth, confirm(1, wrong.r, *args), 'PT401')
    for proof in (wrong.r + '!', wrong.r[:-4], b64(wrong.raw[:31]), b64(wrong.raw + b'x')):
        call(pinned_auth, rebind(1, proof), '22023')
        call(auth, confirm(1, proof, *args), '22023')
    call(pinned_auth, rebind(-1, wrong.r), '22023')
    call(pinned_auth, 'SELECT public.rebind_own_sync_session(1,NULL);', '22023')
    held = HeldTransaction(t.fixture, f"SELECT private.try_sync_owner_admission(ARRAY['{user}'::uuid]);")
    try:
        call(pinned_auth, rebind(1, wrong.r), '55P03')
        call(auth, confirm(1, wrong.r, *args), '55P03')
    finally:
        held.close()
    other, _, _ = t.seed()
    foreign_sid, foreign_auth = t.session(user, auth)
    t.run('INSERT INTO public.sync_session_reset_generations(session_id,user_id,reset_generation) '
          f"VALUES('{foreign_sid}','{other}',0);")
    call(foreign_auth, rebind(1, wrong.r), '42501')
    call(pinned_auth, confirm(1, wrong.r, *args), 'P0001')                # pinned confirm
    call(pinned_auth, PARAMS)
    call(pinned_auth, rebind(1, wrong.r))                                 # wrong_passphrase
    call(pinned_auth, rebind(0, secret.r))                                # stale_generation
    call(auth, confirm(1, secret.r, SEED_SALT, args[1]))                  # stale
    call(auth, confirm(1, secret.r, *args))                               # matches
    call(auth, confirm(1, wrong.r, *args))                                # mismatch
    call(auth, confirm(1, wrong.r, *args, repair=True))                   # repaired
    call(auth, confirm(1, secret.r, *args, repair=True))                  # repaired back
    call(pinned_auth, rebind(1, secret.r))                                # rebound
    call(pinned_auth, rebind(1, wrong.r))                                 # current
    call(auth, t.initialize(auth, *args, h=wrong.h, expected=1), 'P0001')                           # idempotent + H
    call(auth, t.initialize(auth, *args, h=wrong.h + '!', expected=1), 'P0001')                     # malformed H
    t.run(f"UPDATE public.sync_rebind_attempts SET locked_until=now()+interval '1 hour' WHERE user_id='{user}';")
    _, locked_auth = t.session(user, auth)
    t.run(f"INSERT INTO public.sync_session_reset_generations(session_id,user_id,reset_generation) VALUES('{session_of(locked_auth)}','{user}',0);")
    call(locked_auth, rebind(1, secret.r))                                # locked
    call(locked_auth, PARAMS)
    call(pinned_auth + headers(ROLLBACK_HEADERS[0]), rebind(1, secret.r), 'PT400')   # Prefer refused
    call(auth + headers(ROLLBACK_HEADERS[0]), confirm(1, secret.r, *args), 'PT400')

    # The paths the first version of this row missed (review P3): no_verifier,
    # confirm stored, the 10th-failure lock and erased, on a second account.
    user2, _, auth2 = t.seed()
    _, pinned2_auth = t.session(user2, auth2)
    secret2, wrong2 = Secret('leak2-' + user2), Secret('leak2-wrong-' + user2)
    needles += secret2.needles() + wrong2.needles()
    assert t.reset(auth2, 0, v2=False) == '1'                             # a generation without H
    assert json.loads(call(pinned2_auth, rebind(1, wrong2.r))) == {
        'status': 'rebind_unavailable', 'reason': 'no_verifier'}
    assert json.loads(call(auth2, confirm(1, secret2.r, *args))) == {'status': 'stored'}
    for attempt in range(9):
        code, out, error = t.attempt(pinned2_auth + rebind(1, Secret(f'leak2-{attempt}-{user2}').r))
        assert code == 0 and json.loads(out)['status'] == 'wrong_passphrase', error
        outputs.append(out + '\n' + error)
    assert json.loads(call(pinned2_auth, rebind(1, wrong2.r))) == {        # the 10th failure locks
        'status': 'locked', 'remaining': 0, 'retry_after_s': 86400}
    t.run(f"UPDATE public.sync_rebind_attempts SET locked_until=NULL WHERE user_id='{user2}';"
          f"INSERT INTO public.sync_reset_qa_users(user_id) VALUES('{user2}');")
    t.json(auth2, f"SELECT public.erase_own_sync_data(1,'{CAP2}');")
    assert t.run(auth2 + t.initialize(auth2, salt_for(2), verifier_for(2), CAP2, 2, secret2.h))[0] == '2'
    assert json.loads(call(pinned2_auth, rebind(2, secret2.r))) == {        # erased
        'status': 'rebind_unavailable', 'reason': 'erased'}
    call(pinned2_auth, PARAMS)
    for text in outputs:
        for needle in needles:
            assert needle not in text, 'R or H reached an error field or return value'
    assert paths == LEAK_PATHS, paths
    print(f'PASS no R or H in any message, detail, hint, context or return value ({paths} paths)', flush=True)
    return paths


def guard_block(name):
    text = (ROOT / 'supabase/migrations' / MIGRATION).read_text()
    return re.search(rf'-- guard:{name}:begin\n(.*?)-- guard:{name}:end', text, re.S).group(1)


def guard_rows(t):
    c1, log = guard_block('s0-c1'), guard_block('log')
    t.run(c1)
    v1 = 'public.initialize_own_sync_encryption(text,text,text,text,bigint)'
    for role in ('anon', 'service_role', 'public'):
        t.refused('', f'BEGIN; GRANT EXECUTE ON FUNCTION {v1} TO {role};' + c1 + 'ROLLBACK;',
                  'P0001', 'C1:')
    assert t.run(f"SELECT has_function_privilege('anon','{v1}','EXECUTE');")[0] == 'f'
    print('PASS C1 guard: applies on the fixture ACL; stops when anon, service_role or PUBLIC can execute v1', flush=True)
    roles = t.run("SELECT string_agg(r.rolname||'='||coalesce((SELECT string_agg(s,';') FROM "
                  "pg_db_role_setting d, unnest(d.setconfig) s WHERE d.setrole=r.oid AND "
                  "s LIKE 'statement_timeout=%'),'unset'),',' ORDER BY r.rolname) FROM pg_roles r "
                  "WHERE r.rolname IN ('anon','authenticated','authenticator');")[0]
    print(f'INFO fixture PostgREST role statement_timeout: {roles}', flush=True)
    production = ("ALTER ROLE authenticated SET statement_timeout='8s';"
                  "ALTER ROLE authenticator SET statement_timeout='8s';")
    t.run(log)
    t.run('BEGIN;' + production + "SET LOCAL auto_explain.log_min_duration='10s';" + log + 'ROLLBACK;')
    t.run('BEGIN;' + production + "SET LOCAL auto_explain.log_min_duration='-1';" + log + 'ROLLBACK;')
    t.refused('', "BEGIN; ALTER ROLE authenticated SET statement_timeout='8s';"
              "ALTER ROLE authenticator SET statement_timeout='12s';"
              "SET LOCAL auto_explain.log_min_duration='10s';" + log + 'ROLLBACK;',
              'P0001', 'the authenticator statement_timeout must stay below')
    t.refused('', "BEGIN; SET LOCAL auto_explain.log_min_duration='10000';" + log + 'ROLLBACK;',
              'P0001', 'the authenticated statement_timeout must stay below')
    t.refused('', 'BEGIN;' + production + "ALTER ROLE authenticator SET auto_explain.log_min_duration='5s';"
              + log + 'ROLLBACK;', 'P0001', 'must stay below')
    assert t.run("SELECT count(*) FROM pg_db_role_setting d, unnest(d.setconfig) s WHERE s LIKE 'statement_timeout=%';")[0] == '0'
    print('PASS log guard: passes with production values (8 s < 10 s), stops at 12 s, unset, or a role override', flush=True)


def acl_rows(t):
    for routine in PUBLIC_RPCS:
        name = 'public.' + routine
        for role, expected in (('anon', 'f'), ('service_role', 'f'), ('authenticated', 't')):
            assert t.run(f"SELECT has_function_privilege('{role}','{name}','EXECUTE');")[0] == expected, (routine, role)
        wider = t.run("SELECT count(*) FROM pg_proc p, aclexplode(p.proacl) a WHERE "
                      f"p.oid='{name}'::regprocedure AND a.grantee<>p.proowner AND "
                      "a.grantee<>(SELECT oid FROM pg_roles WHERE rolname='authenticated');")[0]
        assert wider == '0', routine
    for routine in PRIVATE_HELPERS:
        for role in ('anon', 'authenticated', 'service_role'):
            assert t.run(f"SELECT has_function_privilege('{role}','private.{routine}','EXECUTE');")[0] == 'f'
    for table in ALL_TABLES:
        for role in ('anon', 'authenticated', 'service_role'):
            assert t.run(f"SELECT has_table_privilege('{role}','public.{table}','SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER');")[0] == 'f', (table, role)
        assert t.run(f"SELECT relrowsecurity FROM pg_class WHERE oid='public.{table}'::regclass;")[0] == 't'
        assert t.run(f"SELECT count(*) FROM pg_policies WHERE schemaname='public' AND tablename='{table}';")[0] == '0'
    for table in NEW_TABLES:
        assert t.run("SELECT confdeltype FROM pg_constraint WHERE contype='f' AND "
                     f"conrelid='public.{table}'::regclass AND confrelid='auth.users'::regclass;")[0] == 'c'
    # No function-level SET statement_timeout: the PG16 proof
    # (sync_rebind_statement_timeout_proof.py) shows it does not cut a running call.
    assert t.run("SELECT cardinality(proconfig)||':'||count(*) FILTER (WHERE setting LIKE 'statement_timeout=%') "
                 "FROM pg_proc, unnest(proconfig) AS setting "
                 "WHERE oid='public.rebind_own_sync_session(bigint,text)'::regprocedure GROUP BY proconfig;")[0] == '1:0'
    print('PASS ACLs: RPCs {owner, authenticated}; helpers and tables closed to API roles; RLS without policies; cascades; no timeout SET (proof: it would not cut a running call)', flush=True)


def purge(t, user):
    operation = t.run(SERVICE + "SELECT operation_id FROM public.begin_account_deletion("
                      f"'{user}',md5('{user}')||md5('{user}'),'self','{user}','required',"
                      "'https://relay.fixture.test','fixture');")[0]
    lease = 'dddddddd-dddd-4ddd-8ddd-dddddddddddd'
    t.run(SERVICE + f"SELECT operation_id FROM public.acquire_account_deletion_lease('{operation}','{lease}');")
    for old, new in [('quiescing', 'external_storage'), ('external_storage', 'revenuecat'),
                     ('revenuecat', 'relational')]:
        t.run(SERVICE + f"SELECT operation_id FROM public.checkpoint_account_deletion('{operation}','{lease}','{old}','{new}','{{}}');")
    result = json.loads(t.run(SERVICE + f"SELECT public.delete_account_relational_data('{operation}','{lease}');")[0])
    residuals = json.loads(t.run(SERVICE + f"SELECT public.account_deletion_relational_residuals('{operation}');")[0])
    return result, residuals


def deletion_row(t, s1_applied=True):
    """N6: account deletion works and leaves zero residuals."""
    user, _, auth = t.seed()
    if s1_applied:
        t.run(f"INSERT INTO public.sync_reset_qa_users(user_id) VALUES('{user}');")
        t.json(auth, f"SELECT public.erase_own_sync_data(0,'{CAP}');")
        t.run(auth + t.initialize(auth, salt_for(1), verifier_for(1), CAP, 1, Secret('delete-' + user).h))
        t.run(f"INSERT INTO public.sync_rebind_attempts(user_id,failure_times) VALUES('{user}',ARRAY[now()]);")
        for table in NEW_TABLES:
            assert t.count(table, user) == 1, table
    result, residuals = purge(t, user)
    assert result['complete'] is True, result
    assert all(value == 0 for value in residuals.values()), residuals
    for table in NEW_TABLES:
        assert (table in residuals) is s1_applied, table
        if s1_applied:
            assert result['deleted'][table] == 1 and t.count(table, user) == 0, table
    print(f'PASS account deletion with S1 {"applied" if s1_applied else "absent"}: complete, zero residuals'
          + (', the four rebind tables swept (QA entry removed)' if s1_applied else ''), flush=True)



def pre_cutoff_compatibility(t):
    # Existing historical comparisons require the release ACLs. Current cases
    # run below after the cutoff closes both older signatures.
    guard_rows(t)
    acl_rows(t)
    user, _, auth = t.seed()
    t.owner.capability(user, auth)
    t.run(auth + f"SELECT public.wipe_own_sync_data_v2(0,'{CAP}');")
    t.run(auth + claim(1))
    _, error = t.refused(auth, init(salt_for(1), verifier_for(1), CAP, 1, v2=False), 'PT409')
    assert 'HINT:' not in error


def regression(owner, *, cutoff):
    t = Rebind(owner)
    proof_rows(t)
    prefer_rows(t)
    s10c_rows(t, cutoff=cutoff)
    idempotent_rows(t, cutoff=cutoff)
    backfill_rows(t)
    n5_rows(t)
    lockout_rows(t)
    floor_rows(t)
    cleanup_hint_rows(t)
    leak_rows(t)
    deletion_row(t)
    # The flag flips globally; keep it last and leave it off.
    flag_rows(t)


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
    excluded = [MIGRATION] + [
        path.name for path in (ROOT / 'supabase/migrations').glob('*.sql')
        if path.name > MIGRATION] if args.before_fix else []
    with contextlib.redirect_stdout(io.StringIO()):
        fixture = PostgresMigrationFixture(args.pg_bin, args.psql,
                                           exclude_migrations=(*excluded, IDENTITY_CUTOFF))
        fixture.__enter__()
    try:
        owner = OwnerFixture(fixture)
        owner.enable_reset_build()
        if not args.before_fix:
            pre_cutoff_compatibility(Rebind(owner))
            fixture.run((ROOT / 'supabase/migrations' / IDENTITY_CUTOFF).read_text())
        else:
            guard_rows(Rebind(owner))
            acl_rows(Rebind(owner))
        regression(owner, cutoff=not args.before_fix)
    finally:
        fixture.close()
    print('PostgreSQL passphrase rebind regression: PASS')
    return 0


if __name__ == '__main__':
    try:
        sys.exit(main())
    except AssertionError as error:
        # SQL diagnostics can carry synthetic R/H. Publish a categorical verdict only.
        reason = 'rebind_function_missing' if '42883' in str(error) else 'assertion'
        print(f'PostgreSQL passphrase rebind regression: FAIL (reason={reason})')
        sys.exit(1)
