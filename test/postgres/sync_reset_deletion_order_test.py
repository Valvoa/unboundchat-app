#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Explicit PG16 transactions for admitted deletion and reset lock ordering."""

import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import contextlib
import io
import json
import re
import subprocess

from audit_sync_owner_admission_test import OwnerFixture, SERVICE
from postgres_migration_fixture import IDENTITY_RPC, PostgresMigrationFixture, current_identity_contract
from sync_reset_version_lock_test import (
    CONFIG, MIGRATION, MIGRATIONS, MINIMUM, RESET_CALLS, begin_deletion, invoke, request, seed,
)
from sync_old_build_wipe_completes_test import old_build_profile_patch
from sync_wipe_capability_and_cleanup_test import CAP, claim, initialize

DELETION_ERROR = ("PT423", "sync_reset_account_deleting")
LEASE = "dddddddd-dddd-4ddd-8ddd-dddddddddddd"
HEADER = request(str(MINIMUM))
OWNER_FENCE = "unboundchat.sync-owner-admission-v1:owner:"
CALLS = {
    "wipe_own_sync_data": f"'{CAP}'",
    "wipe_own_sync_data_v2": RESET_CALLS["wipe_own_sync_data_v2"],
    "erase_own_sync_data": RESET_CALLS["erase_own_sync_data"],
}
V2 = invoke("wipe_own_sync_data_v2", CALLS["wipe_own_sync_data_v2"])
def entry_calls(owner, user):
    return {name: invoke(name, args) for name, args in CALLS.items()} | {
        "claim_own_retired_sync_blob_cleanup": claim(),
        IDENTITY_RPC: initialize(owner=owner, user=user),
    }



@contextlib.contextmanager
def transaction(fixture, sql, *, commit=False):
    """Signal only after the holder has executed its SQL inside the transaction."""
    process = subprocess.Popen(
        fixture.args, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
        stderr=subprocess.PIPE, text=True,
    )
    try:
        process.stdin.write("SET statement_timeout='2s'; BEGIN; " + sql + "\n\\echo held\n")
        process.stdin.flush()
        while True:
            line = process.stdout.readline()
            assert line, process.stderr.read()
            if line.strip() == "held":
                break
        yield
        if commit:
            process.stdin.write("COMMIT;\n")
    finally:
        # EOF closes only this owned connection and rolls back its transaction.
        process.stdin.close()
        assert process.wait(timeout=5) == 0, process.stderr.read()
        process.stdout.close()
        process.stderr.close()


def elapsed(fixture, prefix, sql, expected):
    out, error = fixture.run(
        prefix + "\n\\set ON_ERROR_STOP off\n\\timing on\n" + sql
    )
    time_line = re.search(r"^Time: ([0-9.]+) ms", out, re.MULTILINE)
    assert time_line, (out, error)
    ms = float(time_line.group(1))
    if expected:
        state, message = expected
        assert f"ERROR:  {state}: {message}" in error, (expected, error, out)
    else:
        assert not error, error
    return ms


def set_minimum(fixture):
    # Allow the exact same test to run red against the unmodified chain.
    fixture.run(f"""
        DO $$ BEGIN
          IF to_regclass('{CONFIG}') IS NOT NULL THEN
            UPDATE {CONFIG} SET minimum_build={MINIMUM} WHERE singleton;
          END IF;
        END $$;
    """)


def owner_fence(user):
    return f"SELECT pg_advisory_xact_lock(hashtextextended('{OWNER_FENCE}{user}',0));"


def account_tombstone(user):
    return (
        "INSERT INTO public.account_deletion_tombstones"
        "(user_id,operation_id,capability_hash,caller_kind,actor_user_id) "
        f"VALUES('{user}',gen_random_uuid(),repeat('f',64),'self','{user}');"
    )


def admitted_first(owner):
    fixture = owner.fixture
    failures = []
    for admission in ("receipt", "tombstone", "cloud tombstone"):
        user, _, auth = seed(owner)
        fixture.run(auth + HEADER + V2)
        if admission == "receipt":
            fixture.run(SERVICE + begin_deletion(user))
        elif admission == "tombstone":
            fixture.run(account_tombstone(user))
        else:
            fixture.run(f"INSERT INTO public.cloud_account_tombstones(account_id) VALUES('{user}');")
        with transaction(fixture, owner_fence(user)):
            for name, sql in entry_calls(owner, user).items():
                try:
                    # Deletion wins even when the caller omits the build header.
                    ms = elapsed(fixture, auth + "SET statement_timeout='50ms';",
                                 sql, DELETION_ERROR)
                    print(f"P2 {admission} {name} {ms:.3f} ms")
                except AssertionError as error:
                    failures.append(f"{admission} {name}: {error.args[0]}")
    assert not failures, failures


def auth_contention(owner, *, baseline=False):
    fixture = owner.fixture
    if not baseline:
        user, _, auth = owner.seed(initialize=False)
        auth_row = f"SELECT id FROM auth.users WHERE id='{user}' FOR UPDATE;"
        with transaction(fixture, auth_row):
            ms = elapsed(fixture, auth + HEADER + "SET statement_timeout='1s';",
                         V2, ("55P03", "canceling statement due to lock timeout"))
            print(f"P1 reverse Auth key-share lock budget {ms:.3f} ms")
        fixture.run(auth + HEADER + V2)

    user, _, auth = owner.seed(initialize=False)
    delete_user = f"DELETE FROM auth.users WHERE id='{user}';"
    with transaction(fixture, auth + HEADER + V2):
        # This guard is intentionally ABOVE the owner's bound. It measures
        # the unchanged Auth DELETE defect, with the reset still uncommitted.
        ms = elapsed(fixture, "SET lock_timeout='325ms';", delete_user,
                     ("55P03", "canceling statement due to lock timeout"))
        assert ms > 250, ms
        print(f"OPEN Auth DELETE exceeds 250 ms after reset statement {ms:.3f} ms")
    fixture.run(delete_user)
    assert fixture.run(f"SELECT count(*) FROM auth.users WHERE id='{user}';")[0] == "0"


def sweep_contention(owner, *, baseline=False):
    fixture = owner.fixture
    user, _, auth = seed(owner)
    receipt = (
        "INSERT INTO public.account_deletion_receipts"
        "(user_id,capability_hash,caller_kind,actor_user_id,status,quiesce_until,lease_token,lease_expires_at) "
        f"VALUES('{user}',repeat('b',64),'self','{user}','relational',now(),'{LEASE}','infinity') "
        "RETURNING operation_id;"
    )
    with transaction(fixture, auth + HEADER + V2, commit=True):
        operation, _ = fixture.run("SET statement_timeout='250ms';" + receipt)
        sweep = f"SELECT public.delete_account_relational_data('{operation}','{LEASE}');"
        ms = elapsed(fixture, SERVICE + "SET statement_timeout='250ms';",
                     sweep, ("55P03", "sync_owner_busy"))
        print(f"P1 sweep first attempt busy {ms:.3f} ms")
    if not baseline:
        with transaction(fixture, SERVICE + sweep):
            ms = elapsed(fixture, auth + HEADER + "SET statement_timeout='50ms';",
                         V2, DELETION_ERROR)
            print(f"P1 reverse sweep reset refusal {ms:.3f} ms")
    result, _ = fixture.run(SERVICE + sweep)
    assert json.loads(result)["complete"] is True
    print("P1 sweep next attempt completed")
    with transaction(fixture, "SELECT 1 FROM public.account_deletion_receipts "
                     f"WHERE operation_id='{operation}' FOR UPDATE;"):
        ms = elapsed(fixture, SERVICE + "SET lock_timeout='325ms';", sweep,
                     ("55P03", "canceling statement due to lock timeout"))
        assert ms > 250, ms
        print(f"OPEN sweep receipt row exceeds 250 ms {ms:.3f} ms")
    result, _ = fixture.run(SERVICE + sweep)
    assert json.loads(result)["complete"] is True


def build_precedes_owner_fence(owner):
    fixture = owner.fixture
    user, _, auth = seed(owner)
    with transaction(fixture, owner_fence(user)):
        for name, args in RESET_CALLS.items():
            elapsed(fixture, auth + request("637") + "SET statement_timeout='50ms';",
                    invoke(name, args), ("PT426", "sync_reset_update_required"))


def receipt_contention(owner, *, baseline):
    fixture = owner.fixture
    user, _, auth = seed(owner)
    reset = (
        auth + HEADER + "SET request.path='/rpc/wipe_own_sync_data_v2';"
        "SET request.method='POST';SELECT public.require_live_auth_session();" + V2
    )
    with transaction(fixture, reset, commit=True):
        state, error = fixture.run(
            SERVICE + "SET statement_timeout='250ms';"
            "\n\\set ON_ERROR_STOP off\n\\timing on\n"
            + begin_deletion(user) + "\n\\echo :SQLSTATE"
        )
        *rows, sqlstate = state.splitlines()
        measured = next(row for row in rows if row.startswith("Time: "))
        print(f"Open reset Begin probe {measured}")
        admitted_before_commit = sqlstate == "00000"
        if admitted_before_commit:
            assert state.splitlines()[0] == "1" and not error, (state, error)
        else:
            assert sqlstate == "57014" and "statement timeout" in error, (state, error)
    if not admitted_before_commit:
        assert fixture.run(SERVICE + begin_deletion(user))[0] == "1"
    assert fixture.run(
        f"SELECT count(*) FROM public.sync_encryption_reset_guards WHERE user_id='{user}';"
    )[0] == "1", "reset did not commit after receipt"
    if admitted_before_commit:
        print("Observed reset committing after receipt admission")
    if not baseline:
        ms = elapsed(fixture, auth + HEADER + "SET statement_timeout='50ms';", V2, DELETION_ERROR)
        print(f"Later reset refused after receipt admission in {ms:.3f} ms")

    user, _, _ = owner.seed()
    cloud_fence = f"SELECT pg_advisory_xact_lock(hashtextextended('cloud-account:{user}',0));"
    with transaction(fixture, cloud_fence):
        ms = elapsed(fixture, SERVICE + "SET lock_timeout='325ms';", begin_deletion(user),
                     ("55P03", "canceling statement due to lock timeout"))
        assert ms > 250, ms
        print(f"OPEN begin receipt cloud trigger exceeds 250 ms {ms:.3f} ms")
    assert fixture.run(SERVICE + begin_deletion(user))[0] == "1"
    with transaction(fixture, "SELECT 1 FROM public.account_deletion_receipts "
                     f"WHERE user_id='{user}' FOR UPDATE;"):
        begin_legacy = begin_deletion(user).replace(",'required','https://relay.fixture.test','fixture'", "")
        ms = elapsed(fixture, SERVICE + "SET lock_timeout='325ms';", begin_legacy,
                     ("55P03", "canceling statement due to lock timeout"))
        print(f"OPEN legacy Begin receipt row wait {ms:.3f} ms")


def auth_trigger_contention(owner):
    fixture = owner.fixture
    for boundary in ("retirement", "binding cascade"):
        user, session, auth = seed(owner)
        fixture.run(auth + HEADER + V2)
        delete_user = f"DELETE FROM auth.users WHERE id='{user}';"
        hold = (auth + HEADER + V2 if boundary == "retirement" else
                "SELECT pg_advisory_xact_lock(hashtextextended("
                f"'unboundchat.sync-owner-admission-v1:session:{session}',0));")
        with transaction(fixture, hold):
            ms = elapsed(fixture, "SET statement_timeout='250ms';", delete_user,
                         ("55P03", "sync_owner_busy"))
            print(f"P1 Auth {boundary} one busy {ms:.3f} ms")
        with transaction(fixture, delete_user):
            ms = elapsed(fixture, auth + HEADER + "SET statement_timeout='250ms';",
                         V2, ("55P03", "sync_owner_busy"))
            print(f"P1 reverse Auth {boundary} reset busy {ms:.3f} ms")
        fixture.run(delete_user)
        assert fixture.run(f"SELECT count(*) FROM auth.users WHERE id='{user}';")[0] == "0"


def auth_before_key_share(owner):
    fixture = owner.fixture
    user, _, auth = owner.seed(initialize=False)
    barrier = 407361
    fixture.run(f"""
        CREATE FUNCTION public.pause_before_reset_key_share() RETURNS trigger
        LANGUAGE plpgsql AS $$
        DECLARE old_timeout TEXT := current_setting('lock_timeout');
        BEGIN
          -- The test latch spans two client statements. The real reset lock
          -- budget is covered separately with the Auth row held.
          PERFORM set_config('lock_timeout', '0', true);
          PERFORM pg_advisory_xact_lock({barrier});
          PERFORM set_config('lock_timeout', old_timeout, true);
          RETURN NEW;
        END $$;
        CREATE TRIGGER pause_before_reset_key_share
        BEFORE INSERT ON public.sync_session_reset_generations
        FOR EACH ROW WHEN (NEW.user_id = '{user}')
        EXECUTE FUNCTION public.pause_before_reset_key_share();
    """)
    delete_user = f"DELETE FROM auth.users WHERE id='{user}';"
    with ThreadPoolExecutor(max_workers=1) as worker:
        with transaction(fixture, f"SELECT pg_advisory_xact_lock({barrier});"):
            pending = worker.submit(
                fixture.run, auth + HEADER + "SET application_name='reset_fixture_key_share';"
                "SET statement_timeout='2s';" + V2
            )
            fixture.run("""
                SET statement_timeout='1s';
                DO $$ BEGIN
                  LOOP
                    PERFORM pg_stat_clear_snapshot();
                    EXIT WHEN EXISTS (
                      SELECT 1 FROM pg_stat_activity
                      WHERE application_name='reset_fixture_key_share'
                        AND wait_event_type='Lock' AND wait_event='advisory'
                    );
                    PERFORM pg_sleep(0.001);
                  END LOOP;
                END $$;
            """)
            ms = elapsed(fixture, "SET statement_timeout='250ms';", delete_user,
                         ("55P03", "sync_owner_busy"))
            print(f"P1 before reset Auth key-share: Auth delete one busy {ms:.3f} ms")
        assert json.loads(pending.result()[0])["reset_generation"] == 1
    fixture.run(delete_user)
    assert fixture.run(f"SELECT count(*) FROM auth.users WHERE id='{user}';")[0] == "0"
    fixture.run("DROP TRIGGER pause_before_reset_key_share ON public.sync_session_reset_generations;")


def device_revocation(owner, *, baseline=False):
    fixture = owner.fixture
    for reverse in ((False,) if baseline else (False, True)):
        user, session, auth = seed(owner)
        revoker = session.replace("aaaaaaaa-", "bbbbbbbb-", 1)
        fixture.run(f"INSERT INTO auth.sessions(id,user_id) VALUES('{revoker}','{user}');")
        revoker_auth = auth.replace(session, revoker)
        fixture.run(revoker_auth + "SELECT public.register_own_device_session('fixture','Fixture','linux');")
        fixture.run(auth + HEADER + V2)
        routine = IDENTITY_RPC if current_identity_contract(fixture) else "initialize_own_sync_encryption_v2"
        arguments = f"'{user}',1," if routine == IDENTITY_RPC else ""
        finish = (
            f"SET request.method='POST'; SELECT * FROM public.{routine}({arguments}"
            "'AAAAAAAAAAAAAAAAAAAAAA==','v3:AAAAAAAAAAAAAAAAAAAAAAA=',"
            f"'AAAAAAAAAAAAAAAA','{CAP}',1,'{CAP}');"
        )
        revoke = f"SELECT public.sign_out_own_device('session:{session}');"
        if reverse:
            with transaction(fixture, revoker_auth + revoke, commit=True):
                ms = elapsed(
                    fixture, auth + HEADER + "SET request.method='POST';SET statement_timeout='1s';",
                    finish.split(";", 1)[1], ("55P03", "canceling statement due to lock timeout"),
                )
                print(f"P1 reverse device revocation reset busy {ms:.3f} ms")
            elapsed(fixture, auth + HEADER + "SET request.method='POST';", finish.split(";", 1)[1],
                    ("PT401", "device_session_revoked"))
        else:
            with transaction(fixture, auth + HEADER + finish, commit=True):
                ms = elapsed(fixture, revoker_auth + "SET lock_timeout='325ms';", revoke,
                             ("55P03", "canceling statement due to lock timeout"))
                assert ms > 250, ms
                print(f"OPEN device revocation exceeds 250 ms at reset commit {ms:.3f} ms")
            assert fixture.run(revoker_auth + revoke)[0] == "t"
        assert fixture.run(f"SELECT count(*) FROM auth.sessions WHERE id='{session}';")[0] == "0"


def cleanup_contention(owner, *, baseline=False):
    fixture = owner.fixture
    boundaries = ("retirement claim", "ack", "maintenance claim", "reconcile")
    for boundary in (boundaries[:1] if baseline else boundaries):
        user, _, auth = seed(owner)
        key = owner.capability(user, auth)
        fixture.run(auth + HEADER + V2)
        fixture.run(f"UPDATE public.sync_blob_cleanup_jobs SET next_attempt=now() WHERE user_id='{user}';")
        if boundary == "retirement claim":
            step = auth + HEADER + claim(keys=[key])
        elif boundary == "ack":
            leases = json.loads(fixture.run(auth + HEADER + claim(keys=[key]))[0])["leases"]
            receipt = json.dumps([{
                "user_id": user, "storage_key": key, "lease": leases[0]["lease"],
            }])
            step = SERVICE + f"SELECT public.record_sync_blob_cleanup_attempts('{receipt}',true);"
        elif boundary == "maintenance claim":
            step = SERVICE + "SELECT count(*) FROM public.claim_sync_blob_cleanup_jobs(100);"
        else:
            fixture.run(f"DELETE FROM public.sync_blob_cleanup_jobs WHERE user_id='{user}';")
            step = "SELECT public.dispatch_sync_blob_cleanup();"
        with transaction(fixture, step):
            ms = elapsed(fixture, SERVICE + "SET statement_timeout='250ms';",
                         begin_deletion(user), None)
            print(f"P1 {boundary} in flight: receipt admitted in {ms:.3f} ms")
            operation, _ = fixture.run(
                "UPDATE public.account_deletion_receipts SET status='relational',"
                f"lease_token='{LEASE}',lease_expires_at='infinity' WHERE user_id='{user}' "
                "RETURNING operation_id;"
            )
            sweep = f"SELECT public.delete_account_relational_data('{operation}','{LEASE}');"
            ms = elapsed(fixture, SERVICE + "SET statement_timeout='250ms';",
                         sweep, ("55P03", "sync_owner_busy"))
            print(f"P1 {boundary} in flight: sweep one busy in {ms:.3f} ms")
        if not baseline:
            with transaction(fixture, owner_fence(user)):
                if boundary == "retirement claim":
                    elapsed(fixture, auth + "SET statement_timeout='50ms';",
                            claim(keys=[key]), DELETION_ERROR)
                elif boundary == "ack":
                    elapsed(fixture, "", step, ("55P03", "sync_owner_busy"))
                elif boundary == "maintenance claim":
                    query = ("SELECT count(*) FROM public.claim_sync_blob_cleanup_jobs(100) "
                             f"WHERE user_id='{user}';")
                    assert fixture.run(SERVICE + query)[0] == "0"
                else:
                    assert fixture.run(step)[0] == "unconfigured"
                    assert fixture.run(
                        f"SELECT count(*) FROM public.sync_blob_cleanup_jobs WHERE user_id='{user}';"
                    )[0] == "0"
        result, _ = fixture.run(SERVICE + sweep)
        assert json.loads(result)["complete"] is True
        print(f"P1 reverse {boundary} yields to admitted deletion, next sweep finishes")


def rpc_statement_budget(owner):
    fixture = owner.fixture
    # Use a lock-free test double for long SQL work after entry into the RPC.
    # The real pre-request hook must arm the subsequent top-level statement.
    fixture.run("""
        CREATE FUNCTION public.pause_reset_fixture() RETURNS trigger
        LANGUAGE plpgsql AS $$ BEGIN PERFORM pg_sleep(1); RETURN NEW; END $$;
        CREATE TRIGGER pause_reset_fixture BEFORE INSERT ON public.sync_encryption_reset_guards
        FOR EACH ROW EXECUTE FUNCTION public.pause_reset_fixture();
    """)
    try:
        for routine in ("wipe_own_sync_data_v2", "erase_own_sync_data"):
            _, _, auth = seed(owner)
            prefix = (
                "BEGIN;SET LOCAL statement_timeout='2s';" + auth + HEADER
                + f"SET request.path='/rpc/{routine}';SET request.method='POST';"
                "SELECT public.require_live_auth_session();"
            )
            ms = elapsed(fixture, prefix, invoke(routine, RESET_CALLS[routine]),
                         ("57014", "canceling statement due to statement timeout"))
            configured = fixture.run(prefix + "SHOW statement_timeout;ROLLBACK;")[0]
            assert configured == "250ms", (routine, "hook statement timeout", configured)
            print(f"{routine} statement canceled at the 250 ms budget: {ms:.3f} ms")
    finally:
        fixture.run("DROP TRIGGER pause_reset_fixture ON public.sync_encryption_reset_guards;"
                    "DROP FUNCTION public.pause_reset_fixture();")


def profile_patch_contention(owner):
    user, _, auth = owner.seed()

    profile_row = f"SELECT id FROM public.user_sync_profiles WHERE id='{user}' FOR NO KEY UPDATE;"
    with transaction(owner.fixture, profile_row):
        wait = elapsed(
            owner.fixture, auth + request("434") + "SET lock_timeout='325ms';",
            old_build_profile_patch(user), ("55P03", "canceling statement due to lock timeout"),
        )
    print(f"Legacy PATCH still waits on an old profile tuple holder at {wait:.3f} ms")


def cloud_account_fence(user):
    return f"SELECT pg_advisory_xact_lock(hashtextextended('cloud-account:{user}',0));"


def candidate_admission_wait(owner, *, baseline):
    fixture = owner.fixture
    first, _, auth = seed(owner)
    other, _, _ = owner.seed()
    # Hold the exact existing Cloud retirement key in the real wipe transaction.
    # The candidate otherwise runs the same reset and the original Begin RPC.
    with ThreadPoolExecutor(max_workers=1) as worker:
        with transaction(fixture, cloud_account_fence(first) + auth + HEADER + V2):
            waiting = worker.submit(
                elapsed, fixture,
                SERVICE + "SET application_name='same_owner_begin';SET lock_timeout='2s';",
                begin_deletion(first), ("55P03", "canceling statement due to lock timeout"),
            )
            fixture.run("""
                SET statement_timeout='1s';
                DO $$ BEGIN
                  LOOP
                    PERFORM pg_stat_clear_snapshot();
                    EXIT WHEN EXISTS (
                      SELECT 1 FROM pg_stat_activity AS a JOIN pg_locks AS l ON a.pid=l.pid
                      WHERE a.application_name='same_owner_begin' AND a.wait_event='advisory'
                      AND l.relation='public.account_deletion_receipts'::regclass
                      AND l.mode='ShareRowExclusiveLock' AND l.granted
                    );
                    PERFORM pg_sleep(0.001);
                  END LOOP;
                END $$;
            """)
            other_ms = elapsed(
                fixture, SERVICE + "SET lock_timeout='325ms';", begin_deletion(other),
                ("55P03", "canceling statement due to lock timeout"),
            )
            same_ms = waiting.result()
    assert fixture.run(SERVICE + begin_deletion(first) + begin_deletion(other))[0] == "1\n1"
    print(f"{'BASE' if baseline else 'TREE'} candidate Cloud fence: same account timed out "
          f"at {same_ms:.3f} ms and unrelated Begin at {other_ms:.3f} ms")


def ordinary_initializers(owner, *, baseline):
    fixture = owner.fixture
    user, _, auth = seed(owner)
    fixture.run(auth + HEADER + V2)
    fixture.run(SERVICE + begin_deletion(user))
    # The prefix baseline compares the two signatures present in that release.
    routines = ("initialize_own_sync_encryption", "initialize_own_sync_encryption_v2") if baseline else (IDENTITY_RPC,)
    for routine in routines:
        path = f"SET request.path='/rpc/{routine}';"
        arguments = f"'{user}',1," if routine == IDENTITY_RPC else ""
        call = (f"SELECT * FROM public.{routine}({arguments}"
                "'AAAAAAAAAAAAAAAAAAAAAA==','AAAAAAAAAAAAAAAAAAAAAA==','AAAAAAAAAAAAAAAA');")
        setup = ("BEGIN;" + auth + path + "SET request.method='POST';"
                 "SET LOCAL statement_timeout='1s';SET LOCAL lock_timeout='325ms';"
                 "SELECT public.require_live_auth_session();")
        out, error = fixture.run(
            setup + "\n\\set ON_ERROR_STOP off\n" + call + "\n\\echo :SQLSTATE\nROLLBACK;"
        )
        assert out == "P0001" and "Reset capability does not match the pending wipe" in error, (
            "ordinary initializer changed master's refusal", routine, out, error,
        )
        with transaction(fixture, "SELECT 1 FROM public.sync_encryption_reset_guards "
                         f"WHERE user_id='{user}' FOR UPDATE;"):
            caller_deadline = ("55P03", "canceling statement due to lock timeout")
            # Both direct and hooked callers retain master's 325 ms lock deadline.
            ms = elapsed(fixture, setup.removesuffix("SELECT public.require_live_auth_session();"),
                         call, caller_deadline)
            print(f"{routine}: direct caller lock deadline {ms:.3f} ms")
            ms = elapsed(fixture, setup, call, caller_deadline)
            print(f"{'BASE' if baseline else 'TREE'} {routine}: caller lock deadline {ms:.3f} ms")
            if not baseline:
                assert fixture.run(
                    setup + "SELECT current_setting('statement_timeout'),current_setting('lock_timeout');"
                    "ROLLBACK;"
                )[0] == "1s|325ms"
                elapsed(fixture, setup.replace("325ms", "100ms"), call, caller_deadline)


def validation_before_owner_fence(owner):
    fixture = owner.fixture
    user, _, auth = owner.seed()
    checks = {
        "wipe_own_sync_data_v2": ("0,'!'", "P0001", "Reset capability does not match the pending wipe"),
        "erase_own_sync_data": (f"0,'{CAP}'", "42501", "sync_reset_unavailable"),
        "claim_own_retired_sync_blob_cleanup": (
            "1,'!',ARRAY[]::text[]", "42501", "sync_blob_cleanup_denied",
        ),
        IDENTITY_RPC: (
            f"'{user}',1,'salt','verifier','nonce','{CAP}',1,'!'", "P0001", "Invalid rebind verifier",
        ),
    }
    with transaction(fixture, owner_fence(user)):
        for name, (args, state, message) in checks.items():
            elapsed(fixture, auth + HEADER + "SET statement_timeout='250ms';",
                    invoke(name, args), (state, message))
    print("PASS owner fence is still after validation for wipe v2, erase, retirement and explicit identity initialization")


ORIGIN = "https://relay.fixture.test"
BASELINE = "fixture"
CAPABILITY_HASH = "a" * 64

# These columns identify a run or record the instant an equivalent action occurred.
# Keep ids and payload values that are deterministic. In particular, keep progress.
RUN_SPECIFIC = {
    "public.account_deletion_receipts": {
        "operation_id", "created_at", "updated_at", "completed_at",
        "expires_at", "quiesce_until",
    },
    "public.account_deletion_tombstones": {"operation_id", "deleted_at"},
    "public.account_deletion_hermes_v2_proofs": {"operation_id", "proof_operation_id"},
    "public.cloud_account_tombstones": {"retired_at"},
    "public.sync_blob_upload_reservations": {
        "signed_until", "put_horizon",
        "finalized_at", "published_at", "claimed_at",
    },
    "public.sync_blob_cleanup_jobs": {"next_attempt"},
}


def rpc_json(fn, args):
    return f"SELECT to_jsonb(item) FROM public.{fn}({args}) AS item;"


def json_sql(data):
    return "'" + json.dumps(data, sort_keys=True).replace("'", "''") + "'::jsonb"


def sql_step(fixture, steps, name, sql, role=SERVICE):
    timeout = "250ms" if name == "begin" else "2s"
    out, error = fixture.run(
        f"SET statement_timeout='{timeout}';" + role
        + "\n\\set ON_ERROR_STOP off\n" + sql + "\n\\echo :SQLSTATE"
    )
    *rows, state = out.splitlines()
    assert state == "00000" and not error, (name, state, error)
    result = "\n".join(rows)
    steps.append((name, state, result))
    return result


def seed_account(owner):
    user, session, auth = seed(owner)
    published = owner.capability(user, auth, "published")
    owner.run(auth + owner.publication(user, published, "published"))
    debt = owner.capability(user, auth, "debt")
    owner.due(user, debt)
    claim = json.loads(owner.run(
        auth + f"SELECT public.claim_own_sync_blob_deletion(ARRAY['{debt}']);"
    )[0])
    assert claim["keys"] == [debt], claim
    # Leave an active second Auth session for the reset's binding inventory.
    second_session = session.replace("aaaaaaaa", "bbbbbbbb")
    owner.run(f"INSERT INTO auth.sessions(id,user_id) VALUES('{second_session}','{user}');")
    return user, auth, {published, debt}


def snapshot(fixture):
    names, _ = fixture.run("""
        SELECT format('%I.%I', n.nspname, c.relname)
        FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
        WHERE n.nspname IN ('public','private','auth','storage')
          AND c.relkind IN ('r','p') AND NOT c.relispartition
        ORDER BY 1;
    """)
    out, _ = fixture.run(
        "SET statement_timeout='2s';\n"
        + "\nUNION ALL\n".join(
            f"SELECT jsonb_build_array('{table}',coalesce(jsonb_agg(to_jsonb(row) "
            f"ORDER BY to_jsonb(row)::text),'[]'::jsonb)) FROM {table} AS row"
            for table in names.splitlines()
        ) + ";"
    )
    return dict(json.loads(line) for line in out.splitlines())


def split_rows(snapshot_rows, target):
    owned, other = {}, {}
    for name, rows in snapshot_rows.items():
        owned[name], other[name] = [], []
        for row in rows:
            (owned if target in json.dumps(row) else other)[name].append(row)
    return owned, other


RECEIPTS = "public.account_deletion_receipts"
SWEEP_COUNTS = "relational_rows_deleted"


def normalize_row(row, fields, operation):
    # Generated operation IDs must agree across all linked rows. Timestamps
    # compare by presence across runs, and by exact value for the control rows.
    row = row.copy()
    for field in fields:
        if field in ("operation_id", "proof_operation_id"):
            assert row[field] == operation, (field, row[field])
            row[field] = "operation"
        elif row[field] is not None:
            row[field] = "set"
    return row


def normalize_outcome(rows, operation):
    return {
        table: [normalize_row(row, RUN_SPECIFIC.get(table, ()), operation) for row in records]
        for table, records in rows.items()
    }


def normalize_steps(steps, operation):
    normalized = []
    for name, state, result in steps:
        if result.startswith("{"):
            result = json.loads(result)
            if "operation_id" in result:
                result = normalize_row(result, RUN_SPECIFIC[RECEIPTS] | {"lease_expires_at"}, operation)
                result["progress"].pop(SWEEP_COUNTS, None)
            elif name == "delete_account_relational_data":
                result.pop("deleted")
        normalized.append((name, state, result))
    return normalized


def differing_tables(left, right):
    assert left.keys() == right.keys()
    return [
        table for table in left
        if Counter(json.dumps(row, sort_keys=True) for row in left[table])
        != Counter(json.dumps(row, sort_keys=True) for row in right[table])
    ]


def preflight(fixture, steps, user, auth):
    assert sql_step(fixture, steps, "live caller",
                    "SELECT public.is_own_auth_session_live();", auth) == "t"
    sql_step(fixture, steps, "purge expired receipts",
             "SELECT public.purge_expired_account_deletion_receipts();")
    for field, value in (("capability_hash", CAPABILITY_HASH), ("user_id", user)):
        for table in ("account_deletion_receipts", "account_deletion_tombstones"):
            assert not sql_step(fixture, steps, f"lookup {table} by {field}",
                                f"SELECT * FROM public.{table} WHERE {field}='{value}';")


def delete_to_completion(fixture, steps, user, operation, keys):
    op_lease = f"'{operation}','{LEASE}'"

    def step(name, sql, role=SERVICE):
        return sql_step(fixture, steps, name, sql, role)

    def rpc(fn, args):
        return json.loads(step(fn, rpc_json(fn, args)))

    def heartbeat():
        assert step("renew_account_deletion_lease",
                    f"SELECT public.renew_account_deletion_lease({op_lease});") == "t"

    def provider_requests(count):
        for _ in range(count):
            heartbeat()
            heartbeat()

    def checkpoint(before, after, progress=None):
        row = rpc("checkpoint_account_deletion",
                  f"{op_lease},'{before}','{after}',{json_sql(progress or {})}")
        assert row["status"] == after, row
        return row

    # Advance only this fixture clock gate in place of waiting 18 minutes.
    fixture.run("UPDATE public.account_deletion_receipts "
                f"SET quiesce_until='-infinity' WHERE operation_id='{operation}';")
    acquired = rpc("acquire_account_deletion_lease", op_lease)
    assert acquired["status"] == "quiescing" and acquired["attempt_count"] == 1, acquired
    heartbeat()
    checkpoint("quiescing", "external_storage")
    heartbeat()
    # Provider success inputs are synthetic and identical in both runs. No worker
    # ack is injected. The saga itself removes the two objects by account prefix.
    provider_requests(6)  # Legacy list, S3 list and multipart, delete, S3 relist and multipart.
    checkpoint("external_storage", "revenuecat", {
        "s3_objects_deleted": len(keys), "legacy_storage_objects_deleted": 0,
        "legacy_storage_traversal": [],
    })
    heartbeat()
    heartbeat()
    stored = step("read user_subscriptions.revenuecat_app_user_id",
                  f"SELECT revenuecat_app_user_id FROM public.user_subscriptions WHERE user_id='{user}';")
    heartbeat()
    assert stored == user
    snap = rpc("snapshot_account_deletion_revenuecat_ids", f"{op_lease},ARRAY['{stored}']::text[]")
    assert snap["status"] == "revenuecat"
    heartbeat()
    provider_requests(1)  # RevenueCat DELETE.
    checkpoint("revenuecat", "relational", {"revenuecat_customers_deleted": 1})
    heartbeat()
    sweep = json.loads(step("delete_account_relational_data",
                            f"SELECT public.delete_account_relational_data({op_lease});"))
    assert sweep["complete"] and all(n == 0 for n in sweep["residuals"].values()), sweep
    checkpoint("relational", "hermes", {SWEEP_COUNTS: sweep["deleted"]})
    heartbeat()
    bound = rpc("bind_account_deletion_hermes_required",
                f"'{operation}','{user}','self','{user}','{LEASE}','{ORIGIN}','{BASELINE}'")
    assert bound["status"] == "hermes"
    heartbeat()
    heartbeat()
    proof = rpc("checkpoint_account_deletion_hermes",
                f"{op_lease},'{user}','{operation}','COMPLETED',true,2,0,0,1,2,'{BASELINE}',NULL")
    assert proof["status"] == "auth"
    heartbeat()
    heartbeat()
    step("assert_account_deletion_auth_ready",
         f"SELECT public.assert_account_deletion_auth_ready({op_lease});")
    assert step("Auth hard DELETE (fixture)", f"DELETE FROM auth.users WHERE id='{user}' RETURNING id;", "") == user
    heartbeat()
    checkpoint("auth", "verifying")
    heartbeat()
    heartbeat()
    residuals = json.loads(step("account_deletion_relational_residuals",
                                f"SELECT public.account_deletion_relational_residuals('{operation}');"))
    heartbeat()
    assert all(n == 0 for n in residuals.values()), residuals
    provider_requests(4)  # Legacy list, S3 list and multipart, RevenueCat DELETE.
    heartbeat()
    assert not step("Auth absence (fixture)", f"SELECT id FROM auth.users WHERE id='{user}';", "")
    heartbeat()
    completed = checkpoint("verifying", "completed")
    assert completed["last_error_code"] is None and completed["attempt_count"] == 1, completed
    assert completed["lease_token"] is None and completed["lease_expires_at"] is None, completed
    assert completed["progress"][SWEEP_COUNTS] == sweep["deleted"], completed


def deletion_outcome(args, *, reset_in_flight):
    steps = []
    with contextlib.redirect_stdout(io.StringIO()):
        fixture = PostgresMigrationFixture(args.pg_bin, args.psql).__enter__()
    try:
        fixture.run("""
            ALTER ROLE service_role BYPASSRLS;
            ALTER TABLE auth.sessions DROP CONSTRAINT sessions_user_id_fkey,
              ADD FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;
        """)
        set_minimum(fixture)
        owner = OwnerFixture(fixture)
        user, auth, keys = seed_account(owner)
        control, _, _ = seed_account(owner)
        before, other_before = split_rows(snapshot(fixture), user)
        assert any(row["id"] == control for row in other_before["auth.users"])
        preflight(fixture, steps, user, auth)

        def begin():
            receipt = json.loads(sql_step(
                fixture, steps, "begin", rpc_json("begin_account_deletion",
                    f"'{user}','{CAPABILITY_HASH}','self','{user}','required','{ORIGIN}','{BASELINE}'")
            ))
            assert receipt["status"] == "quiescing"
            return receipt["operation_id"]

        profile = f"SELECT reset_generation FROM public.user_sync_profiles WHERE id='{user}';"
        guard = f"SELECT reset_generation FROM public.sync_encryption_reset_guards WHERE user_id='{user}';"
        assert fixture.run(profile)[0] == "0"
        if reset_in_flight:
            reset = (auth + HEADER + "SET request.path='/rpc/wipe_own_sync_data_v2';"
                     "SET request.method='POST';SELECT public.require_live_auth_session();" + V2)
            with transaction(fixture, reset, commit=True):
                operation = begin()
                assert fixture.run(
                    f"SELECT status FROM public.account_deletion_receipts WHERE operation_id='{operation}';"
                )[0] == "quiescing"
                assert fixture.run(profile)[0] == "0" and not fixture.run(guard)[0]
            assert fixture.run(profile)[0] == fixture.run(guard)[0] == "1"
        else:
            operation = begin()
            assert fixture.run(profile)[0] == "0" and not fixture.run(guard)[0]

        delete_to_completion(fixture, steps, user, operation, keys)
        after, other_after = split_rows(snapshot(fixture), user)
        differences = differing_tables(other_before, other_after)
        assert not differences, ("control and other non-target rows changed", differences)
        jobs = "public.sync_blob_cleanup_jobs"
        assert sorted(row["storage_key"] for row in after[jobs]) == sorted(keys)
        assert {
            row["storage_key"]: row["next_attempt"] for row in before[jobs]
        } == {
            row["storage_key"]: row["next_attempt"] for row in after[jobs]
        }
        assert all(row["claimed_at"] is not None and row["settled_at"] is None
                   for row in after["public.sync_blob_upload_reservations"])
        assert not after["auth.users"] and not after["auth.sessions"]
        assert not after["public.user_sync_profiles"] and not after["public.sync_encryption_reset_guards"]
        assert sql_step(fixture, steps, "departed session liveness",
                        "SELECT public.is_own_auth_session_live();", auth) == "f"
        return normalize_outcome(after, operation), normalize_steps(steps, operation)
    finally:
        fixture.close()


def assert_deletion_outcomes_equal(args):
    r0, r0_steps = deletion_outcome(args, reset_in_flight=False)
    r1, r1_steps = deletion_outcome(args, reset_in_flight=True)
    assert len(r1_steps) == len(r0_steps), (len(r0_steps), len(r1_steps))
    for r0_step, r1_step in zip(r0_steps, r1_steps):
        assert r1_step == r0_step, ("R1 deletion step differs from R0", r0_step, r1_step)
    assert len(r0[RECEIPTS]) == len(r1[RECEIPTS]) == 1
    assert r0[RECEIPTS][0]["status"] == r1[RECEIPTS][0]["status"] == "completed"
    # The sole excluded field after normalizing run-specific values.
    counts0 = r0[RECEIPTS][0]["progress"].pop(SWEEP_COUNTS)
    counts1 = r1[RECEIPTS][0]["progress"].pop(SWEEP_COUNTS)
    differences = differing_tables(r0, r1)
    assert not differences, ("R1 deletion end state differs from R0", differences)
    assert counts0.keys() == counts1.keys(), (counts0.keys(), counts1.keys())
    changed_counts = {
        table: (count, counts1[table])
        for table, count in counts0.items() if count != counts1[table]
    }
    assert changed_counts == {
        "sync_folders": (1, 0),
        "sync_workspace_files": (1, 0),
        "sync_encryption_reset_guards": (0, 1),
        "sync_session_reset_generations": (1, 2),
    }, ("unexpected relational_rows_deleted differences", changed_counts)
    print(f"PASS R1 and R0 complete with {len(r1_steps)} matching deletion responses "
          f"and equal end states across {len(r1)} tables outside the four sweep counts")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pg-bin", required=True)
    parser.add_argument("--psql", required=True)
    args = parser.parse_args()
    for baseline in (True, False):
        exclude = [path.name for path in MIGRATIONS.glob("*.sql") if path.name >= MIGRATION] if baseline else ()
        with contextlib.redirect_stdout(io.StringIO()):
            fixture = PostgresMigrationFixture(args.pg_bin, args.psql, exclude_migrations=exclude).__enter__()
        try:
            print("BASE" if baseline else "TREE")
            set_minimum(fixture)
            exercise(fixture, baseline=baseline)
        finally:
            fixture.close()
    assert_deletion_outcomes_equal(args)


def exercise(fixture, *, baseline=False):
    fixture.run("""
        ALTER TABLE auth.sessions DROP CONSTRAINT sessions_user_id_fkey,
          ADD FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;
    """)
    owner = OwnerFixture(fixture)
    sweep_contention(owner, baseline=baseline)
    auth_contention(owner, baseline=baseline)
    receipt_contention(owner, baseline=baseline)
    auth_trigger_contention(owner)
    auth_before_key_share(owner)
    device_revocation(owner, baseline=baseline)
    cleanup_contention(owner, baseline=baseline)
    profile_patch_contention(owner)
    if not baseline:
        rpc_statement_budget(owner)
    ordinary_initializers(owner, baseline=baseline)
    candidate_admission_wait(owner, baseline=baseline)
    if not baseline:
        admitted_first(owner)
        build_precedes_owner_fence(owner)
        validation_before_owner_fence(owner)


if __name__ == "__main__":
    main()
