#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Exercise exact cleanup receipts on the owned, socket-only PG16 fixture.

--baseline-only runs the old 0/0 behavioral witness without the new migration.
"""

import argparse
from contextlib import contextmanager, redirect_stdout
import io
import json

from audit_sync_owner_admission_test import HeldTransaction, OwnerFixture, SERVICE
from postgres_migration_fixture import PostgresMigrationFixture
from sync_reset_version_lock_test import seed as seed_reset
from sync_wipe_capability_and_cleanup_test import CAP, initialize

MIGRATION = "20261202130000_sync_blob_exact_deletion_receipt.sql"
RPC = "public.claim_own_sync_blob_deletion_exact"
LEDGER = "public.sync_blob_upload_reservations"
JOBS = "public.sync_blob_cleanup_jobs"
BINDINGS = "public.sync_session_reset_generations"
EVIDENCE_ERROR = ("P0001", "sync_blob_cleanup_evidence_inconsistent")
STALE = ("PT409", "stale_reset_generation")
DENIED = ("42501", "sync_blob_cleanup_denied")


def literal(value):
    return "'" + value.replace("'", "''") + "'"


def exact(key, generation=0):
    key_sql = "NULL" if key is None else literal(key)
    generation_sql = "NULL" if generation is None else str(generation)
    return f"SELECT {RPC}({key_sql}, {generation_sql});"


def scope(user, key):
    return f"user_id='{user}' AND storage_key={literal(key)}"


def ledger_state(owner, user, key):
    return owner.run(
        "SELECT claimed_at IS NOT NULL, settled_at IS NOT NULL "
        f"FROM {LEDGER} WHERE {scope(user, key)};"
    )[0]


def job_count(owner, user, key):
    return owner.run(f"SELECT count(*) FROM {JOBS} WHERE {scope(user, key)};")[0]


def assert_absent(owner, user, key):
    assert ledger_state(owner, user, key) == ""
    assert job_count(owner, user, key) == "0"


def assert_error(owner, auth, sql, expected):
    out, error = owner.run(auth + sql, 3)
    state, message = expected
    assert out == "", (out, error)
    assert f"ERROR:  {state}: {message}" in error, error


def assert_receipt(owner, auth, key, state, generation=0):
    delete_required, pending = {
        "live": (False, 0), "deferred": (False, 1), "fenced": (True, 1), "settled": (False, 0),
    }[state]
    out, error = owner.run(auth + exact(key, generation))
    receipt = json.loads(out)
    assert not error, error
    assert receipt == {
        "key": key, "resetGeneration": str(generation), "store": "s3",
        "state": state, "deleteRequired": delete_required, "pending": pending,
    }, receipt
    assert type(receipt["deleteRequired"]) is bool and type(receipt["pending"]) is int


def lease_job(owner, user, key, *, late):
    if late:
        # Age the issued capability. The actual worker lease and recorder
        # enforce the conservative signed-PUT horizon against this fixture.
        owner.run(
            f"UPDATE {LEDGER} SET signed_until=now()-interval '2 days',"
            f"put_horizon=now()-interval '2 days' WHERE {scope(user, key)};"
        )
    owner.run(
        f"UPDATE {JOBS} SET next_attempt=now()-interval '3 days' WHERE {scope(user, key)};"
    )
    lease = owner.run(
        SERVICE + "SELECT lease FROM public.claim_sync_blob_cleanup_jobs(100) "
        f"WHERE {scope(user, key)};"
    )[0]
    assert lease, "the target never acquired a worker lease"
    return lease


def record_success(user, key, lease):
    return (
        "SELECT public.record_sync_blob_cleanup_attempt("
        f"'{user}',{literal(key)},'{lease}',TRUE);"
    )


def baseline(owner):
    user, _, auth = owner.seed()
    live = owner.capability(user, auth, "old-live")
    owner.run(auth + owner.publication(user, live, "old-live"))
    retired = f"{user}/old-retired/1.blob"

    def old_claim(key):
        sql = f"SELECT public.claim_own_sync_blob_deletion(ARRAY[{literal(key)}]);"
        return json.loads(owner.run(auth + sql)[0])

    assert old_claim(retired) == {"keys": [retired], "pending": 1}
    lease = lease_job(owner, user, retired, late=True)
    assert owner.run(SERVICE + record_success(user, retired, lease))[0] == "t"
    assert ledger_state(owner, user, live) == "f|f"
    assert ledger_state(owner, user, retired) == "t|t"
    assert owner.run(
        "SELECT count(*) FROM public.sync_workspace_files "
        f"WHERE user_id='{user}' AND blob_path={literal(live)} AND NOT is_deleted;"
    )[0] == "1"
    assert old_claim(live) == old_claim(retired) == {"keys": [], "pending": 0}
    assert job_count(owner, user, retired) == "0"
    print("PASS old singleton 0/0 for distinct live and worker-settled keys")
    return auth, live, retired


def positive_receipts(owner, old_keys):
    auth, live, settled = old_keys
    assert_receipt(owner, auth, live, "live")
    assert_receipt(owner, auth, settled, "settled")

    user, _, auth = owner.seed()
    # Simulate the NULL-generation row backfilled for an old pointer. Publish
    # the attachment through the real authenticated metadata path.
    attachment = f"{user}/attachment/1.blob"
    owner.run(
        f"INSERT INTO {LEDGER}(user_id,storage_key,logical_key,signed_until,put_horizon) "
        f"VALUES('{user}','{attachment}','{attachment}',now(),now());"
    )
    owner.run(auth + f"""
        INSERT INTO public.sync_conversations(user_id,sync_id,encrypted_data,nonce)
        VALUES('{user}','conversation','opaque','nonce');
        INSERT INTO public.sync_messages(user_id,sync_id,conversation_sync_id,encrypted_data,nonce)
        VALUES('{user}','message','conversation','opaque','nonce');
        INSERT INTO public.sync_attachments(
          user_id,sync_id,message_sync_id,encrypted_metadata,nonce,storage_path
        ) VALUES('{user}','attachment','message','opaque','nonce','{attachment}');
    """)
    assert owner.run(
        f"SELECT reset_generation IS NULL AND published_at IS NOT NULL FROM {LEDGER} "
        f"WHERE {scope(user, attachment)};"
    )[0] == "t"
    assert_receipt(owner, auth, attachment, "live")
    assert ledger_state(owner, user, attachment) == "f|f"

    deferred = owner.capability(user, auth, "deferred")
    assert_receipt(owner, auth, deferred, "deferred")
    assert ledger_state(owner, user, deferred) == "f|f"
    assert job_count(owner, user, deferred) == "1"

    owner.run(f"DELETE FROM public.user_subscriptions WHERE user_id='{user}';")
    assert owner.run(auth + f"SELECT public.can_user_sync('{user}');")[0] == "f"
    unknown = f"{user}/.sync-generation/0/00000000-0000-4000-8000-000000000001/new/1.blob"
    assert_absent(owner, user, unknown)
    owner.run(auth + exact(unknown))  # Drop the response after the claim commits.
    claim_time = owner.run(f"SELECT claimed_at FROM {LEDGER} WHERE {scope(user, unknown)};")[0]
    assert claim_time and job_count(owner, user, unknown) == "1"
    assert_receipt(owner, auth, unknown, "fenced")
    assert owner.run(
        f"SELECT claimed_at FROM {LEDGER} WHERE {scope(user, unknown)};"
    )[0] == claim_time
    assert job_count(owner, user, unknown) == "1"

    early_lease = lease_job(owner, user, unknown, late=False)
    assert owner.run(SERVICE + record_success(user, unknown, early_lease))[0] == "t"
    assert ledger_state(owner, user, unknown) == "t|f"
    assert_receipt(owner, auth, unknown, "fenced")
    late_lease = lease_job(owner, user, unknown, late=True)
    assert owner.run(SERVICE + record_success(user, unknown, early_lease))[0] == "f"
    assert owner.run(SERVICE + record_success(user, unknown, late_lease))[0] == "t"
    for _ in range(2):
        assert_receipt(owner, auth, unknown, "settled")
        assert ledger_state(owner, user, unknown) == "t|t"
        assert job_count(owner, user, unknown) == "0"
    print("PASS exact live, deferred, fenced and settled receipts with replay and real lease checks")


def historical_key_receipts(owner):
    user, _, auth = owner.seed()
    live = f"{user}/workspace/legacy/old\ufffefile"
    owner.run(auth + owner.publication(user, live, "legacy"))
    assert_receipt(owner, auth, live, "live")

    for state in ("deferred", "settled"):
        key = f"{user}/{state}/old\ufffefile"
        stamp = "now()" if state == "settled" else "NULL"
        owner.run(
            f"INSERT INTO {LEDGER}(user_id,storage_key,logical_key,signed_until,put_horizon,"
            f"claimed_at,settled_at) VALUES('{user}','{key}','{key}',now(),"
            f"now()+interval '1 hour',{stamp},{stamp});"
        )
        assert_receipt(owner, auth, key, state)
        assert job_count(owner, user, key) == "0"


def inconsistent_evidence(owner):
    user, session, auth = owner.seed()
    lost_job = f"{user}/lost-job/1.blob"
    assert_receipt(owner, auth, lost_job, "fenced")
    owner.run(
        f"DELETE FROM {JOBS} WHERE {scope(user, lost_job)};"
        f"DELETE FROM {BINDINGS} WHERE session_id='{session}';"
    )
    assert_error(owner, auth, exact(lost_job), EVIDENCE_ERROR)
    assert ledger_state(owner, user, lost_job) == "t|f"
    assert job_count(owner, user, lost_job) == "0"
    assert owner.run(
        f"SELECT count(*) FROM {BINDINGS} WHERE session_id='{session}';"
    )[0] == "0"

    live = owner.capability(user, auth, "inconsistent-live")
    owner.run(auth + owner.publication(user, live, "inconsistent-live"))
    owner.run(f"UPDATE {LEDGER} SET claimed_at=now() WHERE {scope(user, live)};")
    assert_error(owner, auth, exact(live), EVIDENCE_ERROR)
    assert ledger_state(owner, user, live) == "t|f"
    assert job_count(owner, user, live) == "1"
    owner.run(
        f"DELETE FROM {JOBS} WHERE {scope(user, live)};"
        f"UPDATE {LEDGER} SET settled_at=now() WHERE {scope(user, live)};"
    )
    assert_error(owner, auth, exact(live), EVIDENCE_ERROR)
    assert ledger_state(owner, user, live) == "t|t"
    assert job_count(owner, user, live) == "0"

    qualified = owner.capability(user, auth, "inconsistent-generation")
    for value in ("NULL", "1"):
        owner.run(
            f"UPDATE {LEDGER} SET reset_generation={value} WHERE {scope(user, qualified)};"
        )
        assert_error(owner, auth, exact(qualified), EVIDENCE_ERROR)
        assert ledger_state(owner, user, qualified) == "f|f"
        assert job_count(owner, user, qualified) == "1"
    print("PASS contradictory evidence and historical missing jobs leave no proof or write")


def authority(owner):
    user, session, auth = owner.seed()
    other, _, other_auth = owner.seed()
    no_profile, _, no_profile_auth = owner.seed(initialize=False)
    key = f"{user}/authority/1.blob"
    assert_error(owner, auth, exact(key, 1), STALE)
    qualified = f"{user}/.sync-generation/1/00000000-0000-4000-8000-000000000001/1.blob"
    assert_error(owner, auth, exact(qualified), STALE)
    assert_absent(owner, user, qualified)
    assert_error(owner, no_profile_auth, exact(f"{no_profile}/x"), DENIED)
    assert_error(owner, other_auth, exact(key), DENIED)
    assert_absent(owner, other, key)
    assert_error(owner, "SET ROLE authenticated;", exact(key), DENIED)

    # Check the physical S3 limit in bytes, including the owner prefix.
    bounded = f"{user}/" + "é" * 493 + "x"
    assert len(bounded.encode("utf-8")) == 1024
    assert_receipt(owner, auth, bounded, "fenced")
    bad_keys = (bounded + "x", key + "\u0001x", key + "\ufffe", None, "", key + " ", key + "\t", " " + key, key + "\u00a0",
                key + "\ufeff", f"{user}/..", f"{user}/" + "x" * 1024)
    for bad_key in bad_keys:
        assert_error(owner, auth, exact(bad_key), ("22023", "sync_blob_key_invalid"))
        if bad_key:
            assert_absent(owner, user, bad_key)
    malformed_paths = (
        f"{user}/legacy/.sync-generation/0/stash",
        f"{user}/.sync-generation/00/00000000-0000-4000-8000-000000000001/1.blob",
    )
    for malformed in malformed_paths:
        assert_error(owner, auth, exact(malformed), ("22023", "invalid_upload_reference"))
        assert_absent(owner, user, malformed)
    for bad_generation in (None, -1):
        assert_error(owner, auth, exact(key, bad_generation), ("22023", "invalid_reset_generation"))

    missing_session = auth.replace(f'"session_id": "{session}"', '"session_id": null')
    assert_error(owner, missing_session, exact(key), DENIED)
    # A real session of this owner with a contradictory binding reaches the
    # generation function's NULL path. A request using it must roll back.
    owner.run(
        f"UPDATE {BINDINGS} SET user_id='{other}' WHERE session_id='{session}';"
    )
    assert owner.run(
        auth + f"SELECT public.is_current_sync_session_generation('{user}') IS NULL;"
    )[0] == "t"
    assert_error(owner, auth, exact(key), DENIED)
    assert owner.run(
        f"SELECT user_id FROM {BINDINGS} WHERE session_id='{session}';"
    )[0] == other
    assert_absent(owner, user, key)

    owner.run(f"DELETE FROM {BINDINGS} WHERE session_id='{session}';")
    assert_error(
        owner, "BEGIN;UPDATE public.sync_encryption_rollout_config "
        "SET argon2id_sync_writes_enabled=true;" + auth, exact(key), DENIED,
    )
    assert owner.run(f"SELECT count(*) FROM {BINDINGS} WHERE session_id='{session}';")[0] == "0"
    assert_absent(owner, user, key)
    assert_receipt(owner, auth, key, "fenced")
    assert owner.run(
        f"SELECT count(*) FROM {BINDINGS} "
        f"WHERE session_id='{session}' AND user_id='{user}' AND reset_generation=0;"
    )[0] == "1"
    # Interior whitespace and case are byte-exact legacy identity.
    distinct = f"{user}/Authority/a b.blob"
    assert_receipt(owner, auth, distinct, "fenced")
    assert job_count(owner, user, distinct) == "1"
    assert_absent(owner, user, distinct.replace("Authority", "authority"))
    assert_error(owner, auth, exact(distinct + " "), ("22023", "sync_blob_key_invalid"))
    assert_absent(owner, user, distinct + " ")
    assert job_count(owner, user, distinct) == "1"
    print("PASS exact identity, caller and format admission, transactional session binding")


def acl(owner):
    signature = f"{RPC}(text,bigint)"
    assert owner.run(f"SELECT has_function_privilege('authenticated','{signature}','EXECUTE');")[0] == "t"
    for role in ("anon", "service_role", "authenticator"):
        assert owner.run(f"SELECT has_function_privilege('{role}','{signature}','EXECUTE');")[0] == "f"
        assert_error(owner, f"SET ROLE {role};", exact("unused"), ("42501", "permission denied"))
    for role in ("anon", "authenticated", "service_role"):
        for table in (JOBS, LEDGER):
            assert_error(
                owner, f"SET ROLE {role};", f"SELECT * FROM {table};",
                ("42501", "permission denied"),
            )
            assert_error(
                owner, f"SET ROLE {role};", f"DELETE FROM {table};",
                ("42501", "permission denied"),
            )


def capacity(owner):
    user, _, auth = owner.seed()
    existing = f"{user}/at-capacity/1.blob"
    assert_receipt(owner, auth, existing, "fenced")
    owner.run(f"""
        INSERT INTO {LEDGER}(user_id,storage_key,logical_key,signed_until,put_horizon)
        SELECT '{user}', key, key, now(), now()
        FROM (SELECT '{user}/quota/' || n AS key FROM generate_series(1,4095) AS n) AS keys;
    """)
    refused = f"{user}/over-capacity/1.blob"
    assert_error(owner, auth, exact(refused), ("PT429", "sync_blob_cleanup_capacity"))
    assert_absent(owner, user, refused)
    assert_receipt(owner, auth, existing, "fenced")
    assert job_count(owner, user, existing) == "1"
    assert owner.run(
        f"SELECT count(*) FROM {LEDGER} WHERE user_id='{user}' AND settled_at IS NULL;"
    )[0] == "4096"
    print("PASS capacity refusal and same-key repetition at quota")


@contextmanager
def held(owner, auth, sql, *, commit=False):
    transaction = HeldTransaction(owner.fixture, sql, auth)
    try:
        yield
        if commit:
            transaction.commit()
    finally:
        transaction.close()
        transaction.process.stdout.close()
        transaction.process.stderr.close()


def second_session(owner, user, session, auth):
    other_session = session.replace("aaaaaaaa-", "bbbbbbbb-", 1)
    owner.run(f"INSERT INTO auth.sessions(id,user_id) VALUES('{other_session}','{user}');")
    return auth.replace(session, other_session)


def publication_races(owner):
    for commit in (False, True):
        user, session, auth = owner.seed()
        contender = second_session(owner, user, session, auth)
        key = owner.capability(user, auth)
        owner.due(user, key)
        publish = owner.publication(user, key)
        with held(owner, auth, publish, commit=commit):
            owner.busy(contender, exact(key))
            assert ledger_state(owner, user, key) == "f|f"
        if commit:
            assert_receipt(owner, contender, key, "live")
        else:
            assert_receipt(owner, contender, key, "fenced")
            assert_error(owner, auth, publish, ("PT409", "sync_blob_key_retired"))

    user, session, auth = owner.seed()
    contender = second_session(owner, user, session, auth)
    key = owner.capability(user, auth)
    owner.due(user, key)
    publish = owner.publication(user, key)
    with held(owner, auth, exact(key), commit=True):
        owner.busy(contender, publish)
        assert ledger_state(owner, user, key) == "f|f"
    assert_error(owner, contender, publish, ("PT409", "sync_blob_key_retired"))
    assert ledger_state(owner, user, key) == "t|f"
    assert job_count(owner, user, key) == "1"

    separate = f"{user}/row-lock/1.blob"
    with held(owner, "", f"SELECT 1 FROM public.user_sync_profiles WHERE id='{user}' FOR NO KEY UPDATE;"):
        owner.busy(auth, exact(separate))
        assert_absent(owner, user, separate)
    assert_receipt(owner, auth, separate, "fenced")
    print("PASS publication commit, rollback, reverse ordering and profile NOWAIT")


def settlement_races(owner):
    user, _, auth = owner.seed()
    key = f"{user}/settlement-race/1.blob"
    assert_receipt(owner, auth, key, "fenced")
    lease = lease_job(owner, user, key, late=True)
    record = record_success(user, key, lease)
    for commit in (False, True):
        with held(owner, SERVICE, record, commit=commit):
            owner.busy(auth, exact(key))
            assert ledger_state(owner, user, key) == "t|f"
            assert job_count(owner, user, key) == "1"
        assert_receipt(owner, auth, key, "settled" if commit else "fenced")
        assert job_count(owner, user, key) == ("0" if commit else "1")
    print("PASS settlement contention, rollback, commit and no job resurrection")


def reset_races(owner):
    owner.enable_reset_build()
    user, session, auth = seed_reset(owner)
    other_auth = second_session(owner, user, session, auth)

    # Retain this legacy reservation's non-NULL generation through reset and
    # settle it while leaving its historical generation intact.
    retained = f"{user}/retained/1.blob"
    owner.run(auth + f"SELECT public.reserve_own_sync_blob_upload('{retained}','{retained}');")
    owner.due(user, retained)
    assert_receipt(owner, auth, retained, "fenced")
    lease = lease_job(owner, user, retained, late=True)
    assert owner.run(SERVICE + record_success(user, retained, lease))[0] == "t"

    after = f"{user}/reset-race/1.blob"
    reset = f"SELECT public.wipe_own_sync_data_v2(0,'{CAP}');"
    with held(owner, auth, reset):
        owner.busy(other_auth, exact(after))
        assert_absent(owner, user, after)
    assert_receipt(owner, other_auth, retained, "settled")
    assert owner.run(f"SELECT reset_generation FROM public.user_sync_profiles WHERE id='{user}';")[0] == "0"

    with held(owner, auth, reset, commit=True):
        owner.busy(other_auth, exact(after))
        assert_absent(owner, user, after)
    assert_error(owner, other_auth, exact(after), STALE)
    assert_error(owner, other_auth, exact(after, 1), DENIED)
    assert_absent(owner, user, after)

    owner.run(auth + initialize(owner=owner, user=user))
    assert_error(owner, auth, exact(retained, 1), STALE)
    assert ledger_state(owner, user, retained) == "t|t"
    assert job_count(owner, user, retained) == "0"
    assert_receipt(owner, auth, after, "fenced", generation=1)
    assert owner.run(
        f"SELECT reset_generation IS NULL FROM {LEDGER} WHERE {scope(user, after)};"
    )[0] == "t"
    print("PASS reset contention, rollback, stale session and retained-generation refusal")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pg-bin", required=True)
    parser.add_argument("--psql", required=True)
    parser.add_argument("--baseline-only", action="store_true")
    args = parser.parse_args()
    excluded = (MIGRATION,) if args.baseline_only else ()
    with redirect_stdout(io.StringIO()):
        fixture = PostgresMigrationFixture(args.pg_bin, args.psql, exclude_migrations=excluded).__enter__()
    try:
        owner = OwnerFixture(fixture)
        old_keys = baseline(owner)
        if not args.baseline_only:
            positive_receipts(owner, old_keys)
            historical_key_receipts(owner)
            inconsistent_evidence(owner)
            authority(owner)
            acl(owner)
            capacity(owner)
            publication_races(owner)
            settlement_races(owner)
            reset_races(owner)
    finally:
        fixture.close()


if __name__ == "__main__":
    main()
