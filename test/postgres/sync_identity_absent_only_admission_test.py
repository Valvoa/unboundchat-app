#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Exercise the absent-only first identity endpoint in an owned fixture."""

import argparse
import contextlib
import io
from concurrent.futures import ThreadPoolExecutor

from audit_sync_owner_admission_test import HeldTransaction, OwnerFixture
from postgres_migration_fixture import (
    IDENTITY_CUTOFF, IDENTITY_ENDPOINT, PostgresMigrationFixture,
)
from sync_identity_denial_reasons_test import lapse
from sync_identity_expected_owner_test import (
    NONCE, PROFILES, ROLES, SALT, apply, call as v3_call, denied_without_effect,
    set_legacy_flag,
)
from sync_pending_reset_status_test import SNAPSHOT
from sync_wipe_capability_and_cleanup_test import CAP


MIGRATION = "20261212140000_sync_identity_absent_only_admission.sql"
RPC = "admit_first_sync_encryption_identity"
SIGNATURE = f"public.{RPC}(uuid,text,text,text)"
OTHER = "AQAAAAAAAAAAAAAAAAAAAA=="
GUARDS = "public.sync_encryption_reset_guards"
IDENTITY = (
    "encryption_salt,verifier_ciphertext,verifier_nonce,is_deleted,sync_version,"
    "reset_generation,failed_decryption_attempts"
)
WAITER = "absent_only_second_caller"


def admit(owner, verifier=SALT):
    return f"SELECT public.{RPC}({owner},'{SALT}','{verifier}','{NONCE}');"


def identity(fixture, user):
    return fixture.run(f"SELECT {IDENTITY} FROM {PROFILES} WHERE id='{user}';")[0]


def bindings(fixture, user):
    return fixture.run(
        f"SELECT count(*) FROM public.sync_session_reset_generations WHERE user_id='{user}';"
    )[0]


def already_exists_without_effect(fixture, auth, user):
    before = fixture.run(SNAPSHOT)[0]
    assert fixture.run(auth + admit(f"'{user}'", OTHER))[0] == "already_exists"
    assert fixture.run(SNAPSHOT)[0] == before


def wait_for_owner_key(fixture):
    # Returns once the second caller really waits on the owner key.
    fixture.run(f"""
        SET statement_timeout='1s';
        DO $$ BEGIN
          LOOP
            PERFORM pg_stat_clear_snapshot();
            EXIT WHEN EXISTS (
              SELECT 1 FROM pg_stat_activity
              WHERE application_name='{WAITER}'
                AND wait_event_type='Lock' AND wait_event='advisory'
            );
            PERFORM pg_sleep(0.001);
          END LOOP;
        END $$;
    """)


def grants(fixture):
    for role in ROLES:
        assert fixture.run(
            f"SELECT has_function_privilege('{role}','{SIGNATURE}','EXECUTE');"
        )[0] == ("t" if role == "authenticated" else "f"), role
    assert fixture.run(
        "SELECT count(*) FROM pg_proc p, aclexplode(p.proacl) a "
        f"WHERE p.oid='{SIGNATURE}'::regprocedure AND a.grantee=0;"
    )[0] == "0"
    assert fixture.run(
        "SELECT prosecdef AND proconfig = ARRAY['search_path=\"\"'] "
        f"FROM pg_proc WHERE oid='{SIGNATURE}'::regprocedure;"
    )[0] == "t"


def exercise(fixture):
    owner = OwnerFixture(fixture)
    owner.enable_reset_build()
    grants(fixture)

    # (a) No profile and no reset guard: the first identity is written, with
    # the same stored values as an identity created through v3.
    user, _, auth = owner.seed(initialize=False)
    reference, _, reference_auth = owner.seed()
    assert fixture.run(auth + admit(f"'{user}'"))[0] == "admitted"
    assert identity(fixture, user) == f"{SALT}|{SALT}|{NONCE}|f|1|0|0"
    assert identity(fixture, user) == identity(fixture, reference)
    assert bindings(fixture, user) == bindings(fixture, reference) == "1"
    already_exists_without_effect(fixture, auth, user)

    # (b) A legacy same-salt profile without a verifier already exists. v3
    # would have updated this row with the caller's verifier, as the control
    # below shows. The absent-only endpoint leaves it byte-identical.
    owner.run(
        "BEGIN; SET LOCAL session_replication_role=replica;"
        f"UPDATE {PROFILES} SET verifier_ciphertext=NULL,verifier_nonce=NULL WHERE id='{reference}';"
        "COMMIT;"
    )
    already_exists_without_effect(fixture, reference_auth, reference)
    assert identity(fixture, reference) == f"{SALT}|||f|1|0|0"
    assert fixture.run(reference_auth + v3_call(f"'{reference}'"))[0] == f"{SALT}|f|0"
    assert identity(fixture, reference) == f"{SALT}|{SALT}|{NONCE}|f|1|0|0"

    # A legacy profile row with a blank salt is a row too. v3 would set it up
    # as a first identity; this endpoint reports it and writes nothing.
    for blank_salt in ("''", "'  '"):
        blank, _, blank_auth = owner.seed(initialize=False)
        owner.run(
            "BEGIN; SET LOCAL session_replication_role=replica;"
            f"INSERT INTO {PROFILES}(id,encryption_salt) VALUES('{blank}',{blank_salt});"
            "COMMIT;"
        )
        already_exists_without_effect(fixture, blank_auth, blank)

    # (c) A pending reset is not a first setup: with the tombstone and with
    # only the reset guard row, nothing is written.
    reset_user, _, reset_auth = owner.seed(initialize=False)
    fixture.run(reset_auth + f"SELECT public.wipe_own_sync_data_v2(0,'{CAP}');")
    assert fixture.run(
        f"SELECT encryption_salt,is_deleted,reset_generation FROM {PROFILES} WHERE id='{reset_user}';"
    )[0] == "DELETED|t|1"
    already_exists_without_effect(fixture, reset_auth, reset_user)
    owner.run(
        "BEGIN; SET LOCAL session_replication_role=replica;"
        f"DELETE FROM {PROFILES} WHERE id='{reset_user}';"
        "COMMIT;"
    )
    assert fixture.run(f"SELECT count(*) FROM {GUARDS} WHERE user_id='{reset_user}';")[0] == "1"
    already_exists_without_effect(fixture, reset_auth, reset_user)
    assert identity(fixture, reset_user) == ""

    # (d) Two overlapping callers: the first holds the owner admission until
    # it commits. The second waits for it, then reports the committed
    # identity as already existing and does not replace it.
    racer, _, racer_auth = owner.seed(initialize=False)
    held = HeldTransaction(fixture, admit(f"'{racer}'"), racer_auth)
    try:
        with ThreadPoolExecutor(max_workers=1) as worker:
            second = worker.submit(
                fixture.run,
                racer_auth + f"SET application_name='{WAITER}';" + admit(f"'{racer}'", OTHER),
            )
            wait_for_owner_key(fixture)
            held.commit()
            assert second.result()[0] == "already_exists"
    finally:
        held.close()
    assert identity(fixture, racer) == f"{SALT}|{SALT}|{NONCE}|f|1|0|0"
    already_exists_without_effect(fixture, racer_auth, racer)
    assert fixture.run(f"SELECT count(*) FROM {PROFILES} WHERE id='{racer}';")[0] == "1"

    # (e) Only the expected owner, with a session, is admitted.
    stranger, _, stranger_auth = owner.seed(initialize=False)
    for expected in ("NULL", f"'{user}'"):
        denied_without_effect(
            fixture, stranger_auth, admit(expected), "42501", "sync_identity_owner_mismatch",
        )
    denied_without_effect(
        fixture, "SET ROLE authenticated;", admit(f"'{stranger}'"),
        "42501", "sync_identity_owner_mismatch",
    )
    denied_without_effect(
        fixture,
        f"SET request.jwt.claim.sub='{stranger}';SET request.jwt.claim.role='authenticated';"
        f"""SET request.jwt.claims='{{"sub":"{stranger}","role":"authenticated"}}';"""
        "SET ROLE authenticated;",
        admit(f"'{stranger}'"), "P0001", "Stale sync reset generation",
    )

    # (f) Other API roles cannot execute the endpoint.
    denied_without_effect(
        fixture, "SET ROLE anon;", admit(f"'{stranger}'"),
        "42501", f"permission denied for function {RPC}",
    )

    # First setup keeps the entitlement refusal of the v3 request path.
    lapse(owner, stranger)
    before = fixture.run(SNAPSHOT)[0]
    _, error = fixture.run(stranger_auth + admit(f"'{stranger}'"), 3)
    assert "42501" in error and "SYNC_SUBSCRIPTION_REQUIRED" in error, error
    assert fixture.run(SNAPSHOT)[0] == before

    # The operational pause closes this endpoint too, for absent and present
    # identities. Reapplying the v3 endpoint resumes it.
    paused, _, paused_auth = owner.seed(initialize=False)
    apply(fixture, IDENTITY_ENDPOINT, rollback=True)
    for candidate, candidate_auth in ((paused, paused_auth), (user, auth)):
        denied_without_effect(
            fixture, candidate_auth, admit(f"'{candidate}'"),
            "PT503", "sync_identity_initialization_paused",
        )
    apply(fixture, IDENTITY_ENDPOINT)
    assert fixture.run(paused_auth + admit(f"'{paused}'"))[0] == "admitted"

    # The rollback drops only this endpoint, and the migration restores it.
    apply(fixture, MIGRATION, rollback=True)
    assert fixture.run(f"SELECT to_regprocedure('{SIGNATURE}') IS NULL;")[0] == "t"
    assert fixture.run(reference_auth + v3_call(f"'{reference}'"))[0] == f"{SALT}|f|0"
    assert identity(fixture, paused) == f"{SALT}|{SALT}|{NONCE}|f|1|0|0"
    apply(fixture, MIGRATION)
    grants(fixture)
    already_exists_without_effect(fixture, paused_auth, paused)

    # A held first setup turns away the other writers of the owner's profile:
    # a v3 call and, with direct initialization open, a direct profile insert
    # are refused as busy until it commits. Its row is the one that stays.
    apply(fixture, IDENTITY_CUTOFF, rollback=True)
    apply(fixture, IDENTITY_ENDPOINT)
    set_legacy_flag(fixture, True)
    writer, _, writer_auth = owner.seed(initialize=False)
    held = HeldTransaction(fixture, admit(f"'{writer}'"), writer_auth)
    try:
        owner.busy(writer_auth, v3_call(f"'{writer}'"))
        owner.busy(
            writer_auth,
            f"INSERT INTO {PROFILES}(id,encryption_salt) VALUES('{writer}','{OTHER}');",
        )
        held.commit()
    finally:
        held.close()
    assert identity(fixture, writer) == f"{SALT}|{SALT}|{NONCE}|f|1|0|0"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pg-bin", required=True)
    parser.add_argument("--psql", required=True)
    args = parser.parse_args()
    with contextlib.redirect_stdout(io.StringIO()):
        fixture = PostgresMigrationFixture(args.pg_bin, args.psql).__enter__()
    try:
        exercise(fixture)
        print("PASS absent-only admission, existing identity, reset guard, overlap, owner, grants and pause")
    finally:
        fixture.close()


if __name__ == "__main__":
    main()
