# SPDX-License-Identifier: MIT
"""Shipped-build replay rows for S1 (chatapp-td8zd): builds 238-243.

Builds 238-243 reach the sync identity server only through these wire shapes
(1.5.243 sources: encryption_identity_store.dart:345-354 initialize with and
without the reset pair, remote_data_wiper.dart:114-124 wipe_own_sync_data with
and without p_reset_nonce, decryption_lockout.dart:75,136 the profile counter,
the profile row read/write and bootstrap_sync_ciphertext_session_v3). Each
shape returns a content-free transcript: the step label, ok or the SQLSTATE
and message, and the normalized result. The qualification requires identical
transcripts on L, L+S1 and after the rollback. The build -> shape map
was checked against a recorded replay.
"""
import json
import re

from sync_session_passphrase_rebind_test import (
    CAP, SEED_SALT, SEED_VERIFIER, init, salt_for, verifier_for)

BUILDS = ('238', '239', '240', '241', '242', '243')
SHAPES = ('first_setup', 'profile_counter', 'v1_wipe_reinitialize', 'v1_wipe_retry',
          'direct_tombstone', 'v2_wipe_v1_initialize', 'idempotent_reinitialize')
# Every shipped build uses every shape (no shape was added or removed in
# 238-243 on the server side). Keep the map explicit so a later build can differ.
# Cross-checked 20. 11.: the td8zd-replay report shows 238-242 send the same
# (file, rpc) set (239-242 differ from 238 only by a +4 line shift), and
# `git diff 87d158a91af a08c96692fc -- lib/services/sync/` (242 -> 243) is
# empty, with no `.rpc(` line changed anywhere under lib/ from 238 to 243.
BUILD_SHAPES = {build: SHAPES for build in BUILDS}
PROFILE = ("SELECT encryption_salt||'|'||reset_generation||'|'||failed_decryption_attempts"
           "||'|'||coalesce(is_deleted,false) FROM public.user_sync_profiles;")
FOLDER = ("INSERT INTO public.sync_folders(user_id,sync_id,encrypted_data,nonce) "
          "VALUES('{user}','replay-{label}','opaque','opaque');")


class Transcript:
    def __init__(self, t, ids):
        self.t, self.ids, self.rows = t, list(ids), []

    def step(self, label, auth, sql):
        code, out, error = self.t.attempt(auth + sql)
        if code == 0:
            text = out
            try:
                value = json.loads(out)
            except ValueError:
                value = None
            if isinstance(value, dict):
                value.pop('reset_nonce', None)
                text = json.dumps(value, sort_keys=True)
            entry = f'{label} ok {text}'
        else:
            found = re.search(r'ERROR:\s+([0-9A-Z]{5}): ([^\n]*)', error)
            entry = f'{label} err ' + (f'{found.group(1)} {found.group(2)}' if found else 'unparsed')
        for index, value in enumerate(self.ids):
            entry = entry.replace(value, f'<id{index}>')
        self.rows.append(entry)
        return code, out


def first_setup(t):
    user, session, auth = t.seed(initialize=False)
    log = Transcript(t, [user, session])
    log.step('initialize3', auth, init(SEED_SALT, SEED_VERIFIER, v2=False))
    log.step('profile', auth, PROFILE)
    log.step('bootstrap_v3', auth, 'SELECT public.bootstrap_sync_ciphertext_session_v3();')
    log.step('folder', auth, FOLDER.format(user=user, label='a'))
    log.step('authorize0', auth, 'SELECT public.authorize_own_sync_blob_upload(0);')
    return log.rows


def profile_counter(t):
    user, session, auth = t.seed()
    log = Transcript(t, [user, session])
    for index in range(3):
        log.step(f'increment{index}', auth, 'SELECT public.increment_own_failed_decryption_attempts();')
    log.step('profile', auth, PROFILE)
    log.step('reset', auth, 'SELECT public.reset_own_failed_decryption_attempts();')
    log.step('profile_after', auth, PROFILE)
    return log.rows


def v1_wipe_reinitialize(t):
    user, session, auth = t.seed()
    pinned, pinned_auth = t.session(user, auth)
    log = Transcript(t, [user, session, pinned])
    code, out = log.step('wipe', auth, 'SELECT public.wipe_own_sync_data();')
    nonce = json.loads(out)['reset_nonce'] if code == 0 else 'missing'
    log.step('initialize5', auth, init(salt_for(1), verifier_for(1), nonce, 1, v2=False))
    log.step('profile', auth, PROFILE)
    log.step('current', auth, f"SELECT public.is_current_sync_session_generation('{user}');")
    log.step('pinned_profile', pinned_auth, 'SELECT count(*) FROM public.user_sync_profiles;')
    log.step('pinned_bootstrap_v3', pinned_auth, 'SELECT public.bootstrap_sync_ciphertext_session_v3();')
    log.step('pinned_folder', pinned_auth, FOLDER.format(user=user, label='b'))
    log.step('pinned_counter', pinned_auth, 'SELECT public.increment_own_failed_decryption_attempts();')
    log.step('profile_after', auth, PROFILE)
    return log.rows


def v1_wipe_retry(t):
    user, session, auth = t.seed()
    log = Transcript(t, [user, session])
    code, out = log.step('wipe', auth, 'SELECT public.wipe_own_sync_data();')
    nonce = json.loads(out)['reset_nonce'] if code == 0 else 'missing'
    log.step('wipe_retry', auth, f"SELECT public.wipe_own_sync_data('{nonce}');")
    log.step('wipe_wrong', auth, f"SELECT public.wipe_own_sync_data('{CAP}');")
    log.step('initialize3_refused', auth, init(salt_for(1), verifier_for(1), v2=False))
    log.step('profile', auth, PROFILE)
    return log.rows


def direct_tombstone(t):
    user, session, auth = t.seed()
    log = Transcript(t, [user, session])
    log.step('tombstone', auth, "UPDATE public.user_sync_profiles SET encryption_salt='DELETED',"
             f"is_deleted=true,sync_version=0 WHERE id='{user}';")
    log.step('profile', auth, PROFILE)
    log.step('initialize3_refused', auth, init(salt_for(1), verifier_for(1), v2=False))
    log.step('authorize1', auth, 'SELECT public.authorize_own_sync_blob_upload(1);')
    return log.rows


def v2_wipe_v1_initialize(t):
    # A 244 device falling back to v1 after PGRST202, and the S0-only path.
    user, session, auth = t.seed()
    pinned, pinned_auth = t.session(user, auth)
    log = Transcript(t, [user, session, pinned])
    log.step('wipe_v2', auth, f"SELECT public.wipe_own_sync_data_v2(0,'{CAP}');")
    log.step('claim', auth, f"SELECT public.claim_own_retired_sync_blob_cleanup(1,'{CAP}',ARRAY[]::text[]);")
    log.step('initialize5', auth, init(salt_for(1), verifier_for(1), CAP, 1, v2=False))
    log.step('profile', auth, PROFILE)
    log.step('pinned_profile', pinned_auth, 'SELECT count(*) FROM public.user_sync_profiles;')
    log.step('pinned_wipe_v1', pinned_auth, 'SELECT public.wipe_own_sync_data();')
    return log.rows


def idempotent_reinitialize(t):
    user, session, auth = t.seed()
    other, other_auth = t.session(user, auth)
    log = Transcript(t, [user, session, other])
    log.step('initialize3_same', auth, init(SEED_SALT, SEED_VERIFIER, v2=False))
    log.step('initialize3_other_session', other_auth, init(SEED_SALT, SEED_VERIFIER, v2=False))
    log.step('initialize3_new_salt', auth, init(salt_for(4), verifier_for(4), v2=False))
    log.step('profile', auth, PROFILE)
    return log.rows


def replay(t, state):
    """Run every shape once and return {shape: transcript}."""
    transcripts = {}
    for shape in SHAPES:
        transcripts[shape] = globals()[shape](t)
    for build in BUILDS:
        rows = sum(len(transcripts[shape]) for shape in BUILD_SHAPES[build])
        print(f'REPLAY state={state} build={build} shapes={len(BUILD_SHAPES[build])} rows={rows}', flush=True)
    return transcripts
