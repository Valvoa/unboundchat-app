#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Build admission for the destructive reset RPCs on the real PG migration chain."""

import argparse
import contextlib
import io
import json
from pathlib import Path

from audit_sync_owner_admission_test import OwnerFixture, SERVICE
from postgres_migration_fixture import PostgresMigrationFixture
from sync_wipe_capability_and_cleanup_test import CAP

MIGRATION = "20261124100000_sync_reset_version_lock_and_deletion_order.sql"
MIGRATIONS = Path(__file__).resolve().parents[2] / "supabase" / "migrations"
HEADER = "x-unbound-app-build"
MINIMUM = 638
CONFIG = "private.sync_reset_build_config"
RESET_CALLS = {
    "wipe_own_sync_data": "NULL::text",
    "wipe_own_sync_data_v2": f"0,'{CAP}'",
    "erase_own_sync_data": f"0,'{CAP}'",
}
UPDATE_REQUIRED = ("PT426", "sync_reset_update_required")


def request(build=None):
    headers = {} if build is None else {HEADER: build}
    return "SET request.headers='" + json.dumps(headers).replace("'", "''") + "';"


def invoke(name, arguments):
    return f"SELECT public.{name}({arguments});"


def assert_error(fixture, sql, expected):
    _, diagnostics = fixture.run("\\set ON_ERROR_STOP off\n" + sql + "\n\\echo :SQLSTATE\n")
    state, message = expected
    assert f"ERROR:  {state}: {message}" in diagnostics, (expected, diagnostics)


def begin_deletion(user):
    return (
        "SELECT count(*) FROM public.begin_account_deletion("
        f"'{user}',md5('{user}')||md5('{user}'),'self','{user}','required','https://relay.fixture.test','fixture');"
    )


def seed(owner):
    user, session, auth = owner.seed()
    owner.run(f"INSERT INTO public.sync_reset_qa_users(user_id) VALUES('{user}');")
    owner.run(auth + folder_write(user))
    return user, session, auth


def folder_write(user):
    return (
        "INSERT INTO public.sync_folders(user_id,sync_id,encrypted_data,nonce) "
        f"VALUES('{user}','fixture','opaque','opaque');"
    )


def snapshot(fixture, user):
    return fixture.run(
        "SELECT profile.reset_generation, profile.is_deleted,"
        f"(SELECT count(*) FROM public.sync_folders WHERE user_id='{user}'),"
        f"(SELECT count(*) FROM public.sync_encryption_reset_guards WHERE user_id='{user}') "
        f"FROM public.user_sync_profiles AS profile WHERE id='{user}';"
    )[0]


def assert_build_refused(owner, user, auth, name, arguments, build):
    call = invoke(name, arguments)
    # Preserve the seeded owner even on a negative control that admits reset.
    try:
        assert_error(owner.fixture, auth + request(build) + "BEGIN;" + call + "ROLLBACK;",
                     UPDATE_REQUIRED)
    except AssertionError as error:
        raise AssertionError(f"{name} admitted or returned the wrong code for {build!r}") from error
    assert snapshot(owner.fixture, user) == "0|f|1|0"


def assert_non_reset(owner):
    for build in (None, "637"):
        user, _, auth = owner.seed()
        header = request(build)
        for path, query, expected in (
            ("/sync_folders", folder_write(user), ""),
            ("/rpc/can_user_sync", f"SELECT public.can_user_sync('{user}');", "t"),
        ):
            out, _ = owner.run(
                "BEGIN;SET LOCAL statement_timeout='2s';SET LOCAL lock_timeout='1s';"
                + auth + header + f"SET request.path='{path}';"
                "SELECT public.require_live_auth_session();" + query +
                "SELECT current_setting('statement_timeout'),current_setting('lock_timeout');COMMIT;"
            )
            assert out.split() == ([expected] if expected else []) + ["2s|1s"]
        assert owner.run(
            "BEGIN;SET LOCAL statement_timeout='2s';SET LOCAL lock_timeout='1s';"
            + SERVICE + header + "SET request.path='/rpc/begin_account_deletion';"
            "SELECT public.require_live_auth_session();" + begin_deletion(user)
            + "SELECT current_setting('statement_timeout'),current_setting('lock_timeout');COMMIT;"
        )[0].split() == ["1", "2s|1s"]



def assert_malformed_envelopes(owner):
    cases = {
        "duplicate JSON key": '{"x-unbound-app-build":"1","x-unbound-app-build":"638"}',
        "case-folded duplicate": '{"X-Unbound-App-Build":"1","x-unbound-app-build":"638"}',
        "repeated envelope key": '{"x-unbound-app-build":"638","other":"a","other":"b"}',
        "non-string header": '{"x-unbound-app-build":"638","other":2}',
        "comma-joined duplicate": '{"x-unbound-app-build":"638, 638"}',
        "malformed JSON": '{"x-unbound-app-build":"638"',
        "decoded NUL": r'{"x-unbound-app-build":"638","other":"\u0000"}',
        "unpaired surrogate": r'{"x-unbound-app-build":"638","other":"\uDC00"}',
        "numeric overflow": '{"x-unbound-app-build":"638","other":1e1000000}',
        "non-object envelope": '["638"]',
    }
    user, _, auth = seed(owner)
    call = invoke("wipe_own_sync_data_v2", RESET_CALLS["wipe_own_sync_data_v2"])
    for label, envelope in cases.items():
        setting = f"SET LOCAL request.headers = $headers${envelope}$headers$;"
        try:
            assert_error(
                owner.fixture,
                "BEGIN;" + auth + setting + "SET LOCAL request.method='POST';"
                "SET LOCAL request.path='/rpc/wipe_own_sync_data_v2';"
                "SELECT public.require_live_auth_session();" + call + "ROLLBACK;",
                UPDATE_REQUIRED,
            )
        except AssertionError as error:
            raise AssertionError(f"{label} envelope must return PT426: {error}") from error
        assert snapshot(owner.fixture, user) == "0|f|1|0"


def pending_reset_snapshot(fixture, user):
    return fixture.run(
        "SELECT to_jsonb(profile), to_jsonb(guard),"
        f"(SELECT count(*) FROM public.sync_folders WHERE user_id='{user}') "
        "FROM public.user_sync_profiles AS profile "
        "JOIN public.sync_encryption_reset_guards AS guard ON guard.user_id=profile.id "
        f"WHERE profile.id='{user}';"
    )[0]


def assert_legacy_nonce_retry(owner):
    user, _, auth = seed(owner)
    name = "wipe_own_sync_data"
    result, _ = owner.run(auth + request(str(MINIMUM)) + invoke(name, ""))
    initial = json.loads(result)
    nonce = initial["reset_nonce"]
    assert isinstance(nonce, str) and nonce
    assert initial["reset_generation"] == 1
    assert snapshot(owner.fixture, user) == "1|t|0|1"

    nonce_literal = nonce.replace("'", "''")
    retry = invoke(name, f"p_reset_nonce => '{nonce_literal}'")
    for build in (MINIMUM, MINIMUM + 1):
        result, _ = owner.run(auth + request(str(build)) + retry)
        replay = json.loads(result)
        assert replay["reset_generation"] == initial["reset_generation"], build
        assert replay["reset_nonce"] == nonce, build

    pending = pending_reset_snapshot(owner.fixture, user)
    assert pending, "legacy retry must leave the reset pending"
    for floor, builds in (
        (str(MINIMUM), (None, str(MINIMUM - 1), "bad")),
        ("NULL", (str(MINIMUM), str(MINIMUM + 1), "9223372036854775807", None, "bad")),
    ):
        owner.run(f"UPDATE {CONFIG} SET minimum_build={floor} WHERE singleton;")
        for build in builds:
            try:
                assert_error(owner.fixture, auth + request(build) + retry, UPDATE_REQUIRED)
            except AssertionError as error:
                raise AssertionError(f"legacy nonce retry: floor {floor}, build {build!r}") from error
            assert pending_reset_snapshot(owner.fixture, user) == pending, (floor, build)
    print("PASS legacy wipe nonce retry: default closed, build header required, threshold inclusive")


def regression(fixture):
    owner = OwnerFixture(fixture)
    failures = []
    for name, arguments in RESET_CALLS.items():
        user, _, auth = seed(owner)
        for build in ("9223372036854775807", str(MINIMUM), None, "bad"):
            try:
                assert_build_refused(owner, user, auth, name, arguments, build)
            except AssertionError as error:
                failures.append(str(error))
                break
    assert not failures, failures

    assert_non_reset(owner)
    assert fixture.run(f"SELECT minimum_build IS NULL FROM {CONFIG};")[0] == "t"
    assert fixture.run("SELECT bool_and(NOT reset_enabled) FROM public.sync_reset_rollout_config;")[0] == "t"
    for role in ("anon", "authenticated", "service_role", "authenticator"):
        for query in (f"SELECT * FROM {CONFIG}", f"UPDATE {CONFIG} SET minimum_build=1"):
            assert_error(fixture, f"SET ROLE {role};{query};", ("42501", "permission denied"))
    fixture.run(f"UPDATE {CONFIG} SET minimum_build={MINIMUM} WHERE singleton;")
    assert_non_reset(owner)
    assert_malformed_envelopes(owner)

    for name, arguments in RESET_CALLS.items():
        user, _, auth = seed(owner)
        for build in (str(MINIMUM - 1), None, "", "638.0", "+638", " 638",
                      "638, 639", "9223372036854775808", "9" * 100, 638):
            assert_build_refused(owner, user, auth, name, arguments, build)
        for build in (MINIMUM, MINIMUM + 1):
            user, _, auth = seed(owner)
            call = invoke(name, arguments)
            result, _ = owner.run(auth + request(str(build)) + call)
            assert json.loads(result)["reset_generation"] == 1
            assert snapshot(fixture, user) == "1|t|0|1"
        print(f"PASS {name}: default closed, malformed closed, threshold inclusive")
    print("PASS sync write, can_user_sync and deletion admission at both config values and builds")
    assert_legacy_nonce_retry(owner)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pg-bin", required=True)
    parser.add_argument("--psql", required=True)
    args = parser.parse_args()
    with contextlib.redirect_stdout(io.StringIO()):
        fixture = PostgresMigrationFixture(args.pg_bin, args.psql).__enter__()
    try:
        regression(fixture)
    finally:
        fixture.close()


if __name__ == "__main__":
    main()
