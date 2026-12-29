#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Guard origins and closed wipe-state proof on the real PG16 migration chain."""

import argparse
import contextlib
import io
import json
import os
from pathlib import Path
from itertools import product

from audit_sync_owner_admission_test import OwnerFixture
from postgres_migration_fixture import PostgresMigrationFixture
from sync_old_build_wipe_completes_test import old_build_profile_patch
from sync_reset_deletion_order_test import (
    LEASE, V2, account_tombstone, owner_fence, transaction,
)
from sync_reset_version_lock_test import (
    CONFIG, MIGRATION, MIGRATIONS, MINIMUM, UPDATE_REQUIRED, assert_error,
    begin_deletion, request, seed,
)
from sync_wipe_capability_and_cleanup_test import CAP, WRONG, claim, initialize

PROVENANCE = "20261125090000_sync_guard_provenance.sql"
GUARDS = "public.sync_encryption_reset_guards"
PROFILES = "public.user_sync_profiles"
BINDINGS = "public.sync_session_reset_generations"
FINISH_GATE = "20261124110500_sync_reset_finish_build_gate.sql"
V1 = "SELECT public.wipe_own_sync_data();"
ERASE = f"SELECT public.erase_own_sync_data(0,'{CAP}');"
WRONG_CAPABILITY = ("P0001", "Reset capability does not match the pending wipe")
READ = "SELECT public.get_own_sync_wipe_state();"
BUILD = request(str(MINIMUM))
ROLES = ("anon", "authenticated", "service_role", "authenticator")
SERVICE_RPC = ("SET SESSION AUTHORIZATION authenticator; SET ROLE service_role;"
               "SET request.jwt.claim.role='service_role';")
DENIED = ("42501", "permission denied")
FLOOR_REFUSAL = "ERROR:  P0001: sync_guard_provenance_requires_dark_build_floor"


class PlatformDefaultsFixture(PostgresMigrationFixture):
    def _bootstrap_platform(self):
        super()._bootstrap_platform()
        self.run("""
            ALTER ROLE authenticator NOINHERIT;
            GRANT anon, authenticated, service_role TO authenticator;
            ALTER ROLE service_role BYPASSRLS;
            ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO service_role;
            CREATE ROLE supabase_auth_admin;
            GRANT USAGE ON SCHEMA auth TO supabase_auth_admin;
            GRANT SELECT, DELETE ON auth.users TO supabase_auth_admin;
            ALTER TABLE auth.sessions DROP CONSTRAINT sessions_user_id_fkey,
                ADD FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;
        """)


@contextlib.contextmanager
def baseline(args, *, cutoff=PROVENANCE):
    exclusions = [path.name for path in MIGRATIONS.glob("*.sql") if path.name >= cutoff]
    with contextlib.redirect_stdout(io.StringIO()):
        fixture = PlatformDefaultsFixture(args.pg_bin, args.psql, exclude_migrations=exclusions)
        fixture.__enter__()
    try:
        yield fixture
    finally:
        fixture.close()


def apply(fixture):
    return fixture.run((MIGRATIONS / PROVENANCE).read_text())


def minimum(fixture, value):
    fixture.run(f"UPDATE {CONFIG} SET minimum_build={value} WHERE singleton;")


def guard(fixture, user):
    return fixture.run(f"SELECT to_jsonb(g) FROM {GUARDS} g WHERE user_id='{user}';")[0]


def origin(fixture, user):
    return json.loads(guard(fixture, user))["origin"]


def wipe_state(fixture, auth):
    return fixture.run("BEGIN READ ONLY;SET LOCAL statement_timeout='2s';"
                       "SET LOCAL lock_timeout='200ms';" + auth + READ + "COMMIT;")[0]


def provenance_objects(fixture):
    return fixture.run(f"""
        SELECT to_regprocedure('public.get_own_sync_wipe_state()') IS NOT NULL,
               EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid='{GUARDS}'::regclass
                       AND attname='origin' AND NOT attisdropped);
    """)[0]


def entry_requires_singleton(fixture, forward):
    fixture.run(f"DELETE FROM {CONFIG} WHERE singleton;")
    _, diagnostics = fixture.run(forward, expected=3)
    assert FLOOR_REFUSAL in diagnostics, diagnostics
    assert provenance_objects(fixture) == "f|f"
    assert fixture.run(f"SELECT count(*) FROM {CONFIG};")[0] == "0"
    fixture.run(f"INSERT INTO {CONFIG}(singleton) VALUES(TRUE);")
    print("PASS entry refuses a missing floor singleton and leaves no provenance objects")


def entry_waits_for_floor_writer(fixture, forward):
    for value in (MINIMUM, "NULL"):
        with transaction(fixture, f"""
            UPDATE {CONFIG} SET minimum_build={value} WHERE singleton;
        """, commit=True):
            _, diagnostics = fixture.run(forward, expected=3)
            assert "ERROR:  55P03: canceling statement due to lock timeout" in diagnostics, diagnostics
        assert provenance_objects(fixture) == "f|f"
        assert fixture.run(f"SELECT minimum_build FROM {CONFIG} WHERE singleton;")[0] == (
            "" if value == "NULL" else str(value)
        )
        if value == MINIMUM:
            _, diagnostics = fixture.run(forward, expected=3)
            assert FLOOR_REFUSAL in diagnostics, diagnostics
            assert provenance_objects(fixture) == "f|f"
        else:
            fixture.run(forward)
            assert provenance_objects(fixture) == "t|t"
            assert fixture.run(f"SELECT singleton, minimum_build FROM {CONFIG};")[0] == "t|"
    print("PASS entry waits for floor writes, refuses committed non-NULL and applies with NULL")


def entry_and_dark(fixture, owner):
    forward = Path(os.getenv("UNBOUND_PROVENANCE_MUTANT", MIGRATIONS / PROVENANCE)).read_text()
    missing = f"""
        SELECT to_regprocedure('public.get_own_sync_wipe_state()') IS NULL,
               NOT EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid='{GUARDS}'::regclass
                           AND attname='origin' AND NOT attisdropped),
               minimum_build
        FROM {CONFIG} WHERE singleton;
    """
    minimum(fixture, MINIMUM)
    assert_error(fixture, forward, ("P0001", "sync_guard_provenance_requires_dark_build_floor"))
    assert fixture.run(missing)[0] == f"t|t|{MINIMUM}"

    minimum(fixture, "NULL")
    entry_requires_singleton(fixture, forward)
    entry_waits_for_floor_writer(fixture, forward)
    assert fixture.run(missing)[0] == "f|f|"
    user, _, auth = owner.seed()
    assert_error(fixture, auth + BUILD + V2, UPDATE_REQUIRED)
    assert not guard(fixture, user)
    fixture.run(auth + request() + "SET request.path='/user_sync_profiles';"
                "SET request.method='PATCH'; SELECT public.require_live_auth_session();"
                + old_build_profile_patch(user))
    assert origin(fixture, user) == "legacy"
    assert wipe_state(fixture, auth) == "old_wipe"
    legacy_user = user
    minimum(fixture, MINIMUM)
    user, _, auth = owner.seed()
    assert json.loads(fixture.run(auth + BUILD + V2)[0])["reset_generation"] == 1
    assert origin(fixture, user) == "v2"
    print("PASS property 7: atomic refusal, dark apply, legacy PATCH and later activation")
    return legacy_user


def deny_guard_dml(fixture, user):
    insert = f"INSERT INTO {GUARDS}(user_id,reset_generation,nonce_hash,origin)"
    values = f" VALUES('{user}',1,decode(repeat('00',32),'hex'),'v2')"
    attempts = (
        f"SELECT origin FROM {GUARDS}",
        insert + values,
        f"UPDATE {GUARDS} SET origin='v2'",
        insert + values + " ON CONFLICT (user_id) DO UPDATE SET origin='v2'",
        insert + f" SELECT user_id,reset_generation,nonce_hash,'v2' FROM {GUARDS}",
        f"DELETE FROM {GUARDS}",
        f"TRUNCATE {GUARDS}",
    )
    for role in ROLES:
        for sql in attempts:
            assert_error(fixture, f"SET ROLE {role}; BEGIN; {sql}; ROLLBACK;", DENIED)
    # The authenticated path reaches the real definer trigger under RLS.
    assert origin(fixture, user) == "legacy"


def leased_service_sweep(fixture, owner):
    user, _, auth = owner.seed()
    fixture.run(auth + BUILD + V2)
    assert origin(fixture, user) == "v2"
    operation = fixture.run(SERVICE_RPC + "SELECT operation_id FROM public.begin_account_deletion("
                            f"'{user}',repeat('a',64),'self','{user}','required',"
                            "'https://relay.fixture.test','fixture');")[0]
    fixture.run("UPDATE public.account_deletion_receipts SET quiesce_until='-infinity' "
                f"WHERE operation_id='{operation}';")
    lease = f"'{operation}','{LEASE}'"
    fixture.run(SERVICE_RPC + f"SELECT public.acquire_account_deletion_lease({lease});")
    for before, after in (("quiescing", "external_storage"),
                          ("external_storage", "revenuecat"), ("revenuecat", "relational")):
        fixture.run(SERVICE_RPC + f"SELECT public.checkpoint_account_deletion("
                    f"{lease},'{before}','{after}','{{}}'::jsonb);")
    sweep = json.loads(fixture.run(SERVICE_RPC + f"SELECT public.delete_account_relational_data({lease});")[0])
    assert sweep["complete"] and all(count == 0 for count in sweep["residuals"].values()), sweep
    assert sweep["deleted"]["sync_encryption_reset_guards"] == 1
    assert not guard(fixture, user)


def auth_admin_cascade(fixture, owner):
    user, _, auth = owner.seed()
    fixture.run(auth + BUILD + V2)
    assert origin(fixture, user) == "v2"
    auth_admin = "SET SESSION AUTHORIZATION supabase_auth_admin;"
    assert_error(fixture, auth_admin + f"DELETE FROM {GUARDS} WHERE user_id='{user}';", DENIED)
    assert fixture.run(auth_admin + f"DELETE FROM auth.users WHERE id='{user}' RETURNING id;")[0] == user
    assert not guard(fixture, user)


def forgery_and_retained_writers(fixture, owner, legacy_user):
    deny_guard_dml(fixture, legacy_user)
    for transition in ("", "wipe", "initialize", "reset", "v2"):
        user, _, auth = owner.seed()
        state, _ = fixture.run(
            auth + f"SET unboundchat.sync_encryption_transition='{transition}';"
            "SET unboundchat.sync_guard_origin='v2';"
            "\n\\set ON_ERROR_STOP off\n" + old_build_profile_patch(user)
            + "\n\\echo :SQLSTATE\n"
        )
        if transition == "":
            assert state == "00000" and origin(fixture, user) == "legacy"
        else:
            assert state in ("00000", "P0001", "42501"), (transition, state)
            assert not guard(fixture, user)
    leased_service_sweep(fixture, owner)
    auth_admin_cascade(fixture, owner)
    print("PASS property 2: API-role DML denied, trigger cannot forge v2, both removers work")


def profile(fixture, user):
    return fixture.run(f"SELECT to_jsonb(p) FROM {PROFILES} p WHERE id='{user}';")[0]


def bindings(fixture, user):
    return fixture.run(f"SELECT to_jsonb(b) FROM {BINDINGS} b WHERE user_id='{user}' "
                       "ORDER BY session_id;")[0]


def state_rows(fixture, user):
    return profile(fixture, user), guard(fixture, user), bindings(fixture, user)


def producers(fixture, owner):
    user, _, auth = seed(owner)
    fixture.run(auth + old_build_profile_patch(user))
    assert origin(fixture, user) == "legacy" and wipe_state(fixture, auth) == "old_wipe"
    assert fixture.run(f"SELECT count(*) FROM public.sync_folders WHERE user_id='{user}';")[0] == "0"

    user, _, auth = seed(owner)
    receipt = json.loads(fixture.run(auth + BUILD + V1)[0])
    assert origin(fixture, user) == "v1" and wipe_state(fixture, auth) == "other"
    assert receipt["reset_generation"] == 1 and receipt["reset_nonce"]

    for has_profile, has_debt in product((False, True), repeat=2):
        user, _, auth = owner.seed(initialize=has_profile)
        key = f"{user}/legacy/nested/fixture.blob"
        if has_debt:
            fixture.run(f"INSERT INTO storage.objects(bucket_id,name) VALUES('sync-attachments','{key}');")
        receipt = json.loads(fixture.run(auth + BUILD + V2)[0])
        assert receipt["reset_generation"] == 1 and "reset_nonce" not in receipt
        assert origin(fixture, user) == "v2" and wipe_state(fixture, auth) == "fresh_reset_pending"
        debt = json.loads(fixture.run(auth + BUILD + claim())[0])
        assert debt["pending"] == int(has_debt) and debt["legacyKeys"] == ([key] if has_debt else [])

    user, _, auth = seed(owner)
    assert json.loads(fixture.run(auth + BUILD + ERASE)[0])["reset_generation"] == 1
    assert origin(fixture, user) == "v2" and wipe_state(fixture, auth) == "fresh_reset_pending"
    atomic_producer_failure(fixture, owner)
    atomic_legacy_failure_after_mark(fixture, owner)
    print("PASS property 1: direct, v1, raw v2 and erase origins; all producer failures atomic")


def atomic_producer_failure(fixture, owner):
    fixture.run("""
        CREATE FUNCTION public.fixture_abort_reset() RETURNS trigger LANGUAGE plpgsql
        AS $$ BEGIN RAISE EXCEPTION 'fixture_reset_abort'; END $$;
        CREATE TRIGGER fixture_abort_reset BEFORE DELETE ON public.sync_folders
        FOR EACH STATEMENT EXECUTE FUNCTION public.fixture_abort_reset();
    """)
    try:
        for sql in (V1, V2, ERASE, None):
            user, _, auth = seed(owner)
            fixture.run(auth + "INSERT INTO public.sync_conversations"
                        "(user_id,sync_id,encrypted_data,nonce) "
                        f"VALUES('{user}','fixture','opaque','nonce');")
            before = state_rows(fixture, user)
            assert_error(fixture, auth + BUILD + (sql or old_build_profile_patch(user)),
                         ("P0001", "fixture_reset_abort"))
            assert state_rows(fixture, user) == before
            assert fixture.run(
                f"SELECT (SELECT count(*) FROM public.sync_folders WHERE user_id='{user}'),"
                f"(SELECT count(*) FROM public.sync_conversations WHERE user_id='{user}');"
            )[0] == "1|1"
    finally:
        fixture.run("DROP TRIGGER fixture_abort_reset ON public.sync_folders;"
                    "DROP FUNCTION public.fixture_abort_reset();")


def atomic_legacy_failure_after_mark(fixture, owner):
    user, _, auth = seed(owner)
    fixture.run(auth + "INSERT INTO public.sync_conversations"
                "(user_id,sync_id,encrypted_data,nonce) "
                f"VALUES('{user}','fixture','opaque','nonce');")
    children = (
        f"SELECT (SELECT to_jsonb(f) FROM public.sync_folders f WHERE user_id='{user}'),"
        f"(SELECT to_jsonb(c) FROM public.sync_conversations c WHERE user_id='{user}');"
    )
    before = state_rows(fixture, user)
    before_children = fixture.run(children)[0]
    assert not before[1]

    fixture.run(f"""
        CREATE FUNCTION public.fixture_abort_legacy_patch() RETURNS trigger
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
        BEGIN
          IF NOT EXISTS (SELECT 1 FROM {GUARDS}
                         WHERE user_id=NEW.id AND origin='legacy') THEN
            RAISE EXCEPTION 'fixture_legacy_mark_missing';
          END IF;
          RAISE EXCEPTION 'fixture_legacy_abort_after_mark';
        END $$;
        CREATE TRIGGER fixture_abort_legacy_patch AFTER UPDATE ON {PROFILES}
        FOR EACH ROW WHEN (NEW.id='{user}' AND NEW.is_deleted)
        EXECUTE FUNCTION public.fixture_abort_legacy_patch();
    """)
    try:
        assert_error(fixture, auth + request() + old_build_profile_patch(user),
                     ("P0001", "fixture_legacy_abort_after_mark"))
        after = state_rows(fixture, user)
        assert not after[1], ("legacy mark survived failed PATCH", after[1])
        assert after == before
        assert fixture.run(children)[0] == before_children
    finally:
        fixture.run(f"DROP TRIGGER fixture_abort_legacy_patch ON {PROFILES};"
                    "DROP FUNCTION public.fixture_abort_legacy_patch();")
    print("PASS failed legacy PATCH rolls back the observed mark, profile, bindings and child rows")


def replay(fixture, user, auth, capability):
    v1 = f"SELECT public.wipe_own_sync_data('{capability}');"
    v2 = f"SELECT public.wipe_own_sync_data_v2(0,'{capability}');"
    result = json.loads(fixture.run(auth + BUILD + v1)[0])
    assert result["reset_generation"] == 1 and result["reset_nonce"] == capability
    assert json.loads(fixture.run(auth + BUILD + v2)[0]) == {"reset_generation": 1}
    before = state_rows(fixture, user)
    for call in (v1, v2):
        assert_error(fixture, auth + BUILD + call.replace(capability, WRONG), WRONG_CAPABILITY)
        assert state_rows(fixture, user) == before


def replay_and_finish(fixture, owner):
    user, _, auth = owner.seed()
    receipt = json.loads(fixture.run(auth + BUILD + V1)[0])
    before = guard(fixture, user)
    replay(fixture, user, auth, receipt["reset_nonce"])
    assert origin(fixture, user) == "v1" and guard(fixture, user) == before
    fixture.run(auth + request() + initialize(capability=receipt["reset_nonce"]))
    assert not guard(fixture, user) and wipe_state(fixture, auth) == "active"

    user, _, auth = owner.seed()
    key = owner.capability(user, auth)
    fixture.run(auth + BUILD + V2)
    marked = guard(fixture, user)
    replay(fixture, user, auth, CAP)
    assert origin(fixture, user) == "v2" and guard(fixture, user) == marked
    # The cut 2 finisher waits for a live lease or legacy objects. Ordinary
    # claimed S3 debt can outlive initialization under the settlement worker.
    fixture.run("UPDATE public.sync_blob_upload_reservations "
                "SET signed_until=now()-interval '2 days',put_horizon=now()-interval '2 days' "
                f"WHERE user_id='{user}' AND storage_key='{key}';")
    selected = json.loads(fixture.run(auth + BUILD + claim())[0])
    assert selected["keys"] == [key] and selected["pending"] == 1
    lease = selected["leases"][0]["lease"]
    before = state_rows(fixture, user)
    assert_error(fixture, auth + initialize(), ("PT409", "sync_blob_cleanup_pending"))
    assert state_rows(fixture, user) == before

    assert fixture.run(SERVICE_RPC + "SELECT public.record_sync_blob_cleanup_attempt("
                       f"'{user}','{key}','{lease}',TRUE);")[0] == "t"
    assert json.loads(fixture.run(auth + BUILD + claim())[0])["pending"] == 0
    assert guard(fixture, user) == before[1]
    fixture.run(auth + initialize())
    assert not guard(fixture, user) and wipe_state(fixture, auth) == "active"

    # Build a mixed row pair so the direct PATCH reaches the conflict branch.
    user, _, auth = owner.seed()
    fixture.run(f"INSERT INTO {GUARDS}(user_id,reset_generation,nonce_hash,origin) "
                f"VALUES('{user}',1,decode(repeat('00',32),'hex'),'v2');")
    before = state_rows(fixture, user)
    assert_error(fixture, auth + old_build_profile_patch(user),
                 ("P0001", "A sync encryption reset is already pending"))
    assert state_rows(fixture, user) == before
    print("PASS property 3: replay, wrong nonce, conflict, settlement and atomic finish")


def historical_guards(args):
    with baseline(args, cutoff=MIGRATION) as fixture:
        owner = OwnerFixture(fixture)
        v2, _, v2_auth = owner.seed()
        fixture.run(v2_auth + V2)
        direct, _, direct_auth = owner.seed()
        fixture.run(direct_auth + old_build_profile_patch(direct))
        v1, _, v1_auth = owner.seed()
        receipt = json.loads(fixture.run(v1_auth + V1)[0])
        previous = {user: json.loads(guard(fixture, user)) for user in (v2, direct, v1)}

        for migration in (MIGRATION, FINISH_GATE):
            fixture.run((MIGRATIONS / migration).read_text())
        apply(fixture)

        for user, auth in ((v2, v2_auth), (direct, direct_auth), (v1, v1_auth)):
            assert json.loads(guard(fixture, user)) == previous[user] | {"origin": "unknown"}
            assert wipe_state(fixture, auth) == "other"
        for user, auth, nonce in ((v2, v2_auth, CAP), (v1, v1_auth, receipt["reset_nonce"])):
            fixture.run(auth + request() + initialize(capability=nonce))
            assert not guard(fixture, user) and wipe_state(fixture, auth) == "active"
        print("PASS property 4: actual pre-cut-2 guards are unknown; generation, digest and finish retained")


def state_after_fixture_write(fixture, auth, sql):
    # Trusted fixture-only writes exercise corrupted state combinations without
    # making a production trigger admit them. The probe runs under its normal role.
    return fixture.run("BEGIN; SET LOCAL statement_timeout='2s';"
                       "SET LOCAL session_replication_role=replica;" + sql
                       + "SET LOCAL session_replication_role=origin;" + auth + READ + "ROLLBACK;")[0]


def closed_values(fixture, owner):
    active, _, active_auth = owner.seed()
    assert wipe_state(fixture, active_auth) == "active"
    _, _, empty_auth = owner.seed(initialize=False)
    assert wipe_state(fixture, empty_auth) == "other"

    user, _, auth = owner.seed()
    fixture.run(auth + BUILD + V2)
    assert wipe_state(fixture, auth) == "fresh_reset_pending"
    assert state_after_fixture_write(fixture, auth, f"DELETE FROM {PROFILES} WHERE id='{user}';") == "other"
    assert state_after_fixture_write(fixture, auth, f"DELETE FROM {GUARDS} WHERE user_id='{user}';") == "other"
    for mark in ("v1", "unknown", "legacy"):
        expected = "old_wipe" if mark == "legacy" else "other"
        assert state_after_fixture_write(fixture, auth,
            f"UPDATE {GUARDS} SET origin='{mark}' WHERE user_id='{user}';") == expected
    for field, value in (
        ("reset_generation", "2"), ("is_deleted", "FALSE"),
        ("encryption_salt", "'not-deleted'"), ("sync_version", "1"),
        ("failed_decryption_attempts", "1"), ("last_sync_at", "now()"),
        ("verifier_ciphertext", "'fixture'"), ("verifier_nonce", "'fixture'"),
        ("encrypted_api_keys", "'fixture'"), ("api_keys_nonce", "'fixture'"),
        ("encrypted_model_settings", "'fixture'"), ("model_settings_nonce", "'fixture'"),
        ("encrypted_web_search_settings", "'fixture'"), ("web_search_settings_nonce", "'fixture'"),
        ("encrypted_title_gen_settings", "'fixture'"), ("title_gen_settings_nonce", "'fixture'"),
        ("encrypted_system_prompts", "'fixture'"), ("system_prompts_nonce", "'fixture'"),
        ("encrypted_chat_retention_settings", "'fixture'"), ("chat_retention_settings_nonce", "'fixture'"),
    ):
        assert state_after_fixture_write(fixture, auth,
            f"UPDATE {PROFILES} SET {field}={value} WHERE id='{user}';") == "other", field
    for salt in ("", " ", " DELETED "):
        assert state_after_fixture_write(fixture, active_auth,
            f"UPDATE {PROFILES} SET encryption_salt='{salt}' WHERE id='{active}';") == "other", salt
    assert state_after_fixture_write(fixture, active_auth,
        f"INSERT INTO {GUARDS}(user_id,reset_generation,nonce_hash,origin) "
        f"VALUES('{active}',1,decode(repeat('00',32),'hex'),'v2');") == "other"

    deletion_markers(fixture, owner)
    print("PASS property 5: four values, partial tombstones, mixed state and each deletion marker")


def deletion_markers(fixture, owner):
    for marker in ("receipt", "account", "cloud"):
        user, _, auth = owner.seed()
        fixture.run(auth + BUILD + V2)
        assert wipe_state(fixture, auth) == "fresh_reset_pending"
        cloud = f"public.cloud_account_tombstones WHERE account_id='{user}'"
        if marker == "receipt":
            fixture.run(SERVICE_RPC + begin_deletion(user))
            # Admission normally adds a second marker. Isolate the receipt.
            fixture.run(f"DELETE FROM {cloud};")
        elif marker == "account":
            fixture.run(account_tombstone(user))
        else:
            fixture.run(f"INSERT INTO public.cloud_account_tombstones(account_id) VALUES('{user}');")
        presence = fixture.run(
            f"SELECT EXISTS (SELECT 1 FROM public.account_deletion_receipts WHERE user_id='{user}'),"
            f"EXISTS (SELECT 1 FROM public.account_deletion_tombstones WHERE user_id='{user}'),"
            f"EXISTS (SELECT 1 FROM {cloud});"
        )[0].split("|")
        assert presence == ["t" if item == marker else "f" for item in ("receipt", "account", "cloud")]
        assert wipe_state(fixture, auth) == "other", marker


def read_authority(fixture, owner):
    user, session, auth = owner.seed()
    _, _, unrelated = owner.seed()
    unbound = session.replace("aaaaaaaa-", "bbbbbbbb-", 1)
    fixture.run(f"INSERT INTO auth.sessions(id,user_id) VALUES('{unbound}','{user}');")
    unbound_auth = auth.replace(session, unbound)
    before = state_rows(fixture, user)
    assert wipe_state(fixture, unbound_auth) == "active"
    assert state_rows(fixture, user) == before
    assert fixture.run(f"SELECT count(*) FROM {BINDINGS} WHERE session_id='{unbound}';")[0] == "0"

    foreign_user, _, _ = owner.seed()
    fixture.run(f"INSERT INTO {BINDINGS}(session_id,user_id,reset_generation) "
                f"VALUES('{unbound}','{foreign_user}',0);")
    before = bindings(fixture, foreign_user)
    assert_error(fixture, unbound_auth + READ, ("42501", "sync_wipe_state_denied"))
    assert bindings(fixture, foreign_user) == before

    fixture.run(f"UPDATE auth.sessions SET not_after=now()-interval '1 minute' WHERE id='{session}';")
    assert_error(fixture, auth + READ, ("PT401", "device_session_revoked"))
    assert_error(fixture, "SET ROLE authenticated;" + READ, ("42501", "sync_wipe_state_denied"))
    for role in ("anon", "service_role", "authenticator"):
        assert_error(fixture, f"SET ROLE {role};" + READ, DENIED)
    assert wipe_state(fixture, unrelated) == "active"
    assert fixture.run("""
        SELECT provolatile,prosecdef,proconfig = ARRAY['search_path=""']
        FROM pg_proc WHERE oid='public.get_own_sync_wipe_state()'::regprocedure;
    """)[0] == "s|t|t"


def committed_snapshots(fixture, owner):
    user, session, writer = owner.seed()
    observer_session = session.replace("aaaaaaaa-", "bbbbbbbb-", 1)
    fixture.run(f"INSERT INTO auth.sessions(id,user_id) VALUES('{observer_session}','{user}');")
    observer = writer.replace(session, observer_session)
    fixture.run(writer + BUILD + V2)
    before = state_rows(fixture, user)
    locks = (owner_fence(user) + f"SELECT 1 FROM {PROFILES} WHERE id='{user}' FOR UPDATE;"
             f"SELECT 1 FROM {GUARDS} WHERE user_id='{user}' FOR UPDATE;"
             f"SELECT 1 FROM {BINDINGS} WHERE session_id='{observer_session}' FOR UPDATE;")
    with transaction(fixture, locks):
        assert wipe_state(fixture, observer) == "fresh_reset_pending"
    assert state_rows(fixture, user) == before

    with transaction(fixture, writer + initialize(), commit=True):
        assert wipe_state(fixture, observer) == "fresh_reset_pending"
    before = state_rows(fixture, user)
    assert wipe_state(fixture, observer) == "active"
    assert state_rows(fixture, user) == before
    assert fixture.run(
        f"SELECT reset_generation FROM {BINDINGS} WHERE session_id='{observer_session}';"
    )[0] == "0"
    with transaction(fixture, writer + old_build_profile_patch(user), commit=True):
        assert wipe_state(fixture, observer) == "active"
    before = state_rows(fixture, user)
    assert wipe_state(fixture, observer) == "old_wipe"
    assert state_rows(fixture, user) == before
    print("PASS property 6: live/foreign/revoked role limits and committed snapshots under locks")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pg-bin", required=True)
    parser.add_argument("--psql", required=True)
    args = parser.parse_args()
    with baseline(args) as fixture:
        owner = OwnerFixture(fixture)
        for role in ROLES:
            fixture.run(f"GRANT SELECT (nonce_hash), UPDATE (reset_generation) ON {GUARDS} TO {role};")
        assert fixture.run(
            f"SELECT has_table_privilege('service_role','{GUARDS}','INSERT'),"
            f"has_column_privilege('anon','{GUARDS}','nonce_hash','SELECT');"
        )[0] == "t|t"
        fixture.run("ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT EXECUTE ON FUNCTIONS "
                    "TO anon, authenticated, service_role, authenticator;")
        legacy_user = entry_and_dark(fixture, owner)
        forgery_and_retained_writers(fixture, owner, legacy_user)
        producers(fixture, owner)
        replay_and_finish(fixture, owner)
        closed_values(fixture, owner)
        read_authority(fixture, owner)
        committed_snapshots(fixture, owner)
    historical_guards(args)


if __name__ == "__main__":
    main()
