#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Exercise the owner-bound initializer and its release grants in an owned fixture."""

import argparse
import contextlib
import io
from pathlib import Path

from audit_sync_owner_admission_test import OwnerFixture
from postgres_migration_fixture import (
    IDENTITY_CUTOFF, IDENTITY_ENDPOINT, IDENTITY_RPC, PostgresMigrationFixture,
)
from sync_identity_denial_reasons_test import lapse
from sync_pending_reset_status_test import SNAPSHOT
from sync_wipe_capability_and_cleanup_test import CAP, initialize


SUPABASE = Path(__file__).resolve().parents[2] / "supabase"
NEW = f"public.{IDENTITY_RPC}(uuid,bigint,text,text,text,text,bigint,text)"
LEGACY = (
    "public.initialize_own_sync_encryption(text,text,text,text,bigint)",
    "public.initialize_own_sync_encryption_v2(text,text,text,text,bigint,text)",
)
ROLES = ("anon", "authenticated", "authenticator", "service_role")
SALT = "AAAAAAAAAAAAAAAAAAAAAA=="
NONCE = "AAAAAAAAAAAAAAAA"
PROFILES = "public.user_sync_profiles"
CONFIG = "public.sync_encryption_rollout_config"
FLAG = "legacy_profile_initialization_enabled"


def apply(fixture, name, rollback=False):
    if rollback:
        path = SUPABASE / "rollbacks" / name.replace(".sql", ".rollback.sql")
    else:
        path = SUPABASE / "migrations" / name
    fixture.run(path.read_text())


def call(owner, generation=0):
    return (
        f"SELECT * FROM public.{IDENTITY_RPC}({owner},{generation},"
        f"'{SALT}','{SALT}','{NONCE}');"
    )


def grants(fixture, legacy_enabled):
    for routine in (NEW, *LEGACY):
        for role in ROLES:
            expected = role == "authenticated" and (routine == NEW or legacy_enabled)
            assert fixture.run(
                f"SELECT has_function_privilege('{role}','{routine}','EXECUTE');"
            )[0] == ("t" if expected else "f"), (routine, role)
        assert fixture.run(
            "SELECT count(*) FROM pg_proc p, aclexplode(p.proacl) a "
            f"WHERE p.oid='{routine}'::regprocedure AND a.grantee=0;"
        )[0] == "0"


def denied_without_effect(fixture, auth, sql, state, message):
    before = fixture.run(SNAPSHOT)[0]
    _, error = fixture.run(auth + sql, 3)
    assert f"ERROR:  {state}: {message}" in error, error
    assert fixture.run(SNAPSHOT)[0] == before


def assert_legacy_rpc_denials(fixture, auth):
    grants(fixture, legacy_enabled=False)
    for signature, last_argument in zip(LEGACY, ("", ",NULL"), strict=True):
        routine = signature.split("(", 1)[0]
        denied_without_effect(
            fixture, auth,
            f"SELECT * FROM {routine}('{SALT}','{SALT}','{NONCE}',NULL,NULL{last_argument});",
            "42501", f"permission denied for function {routine.removeprefix('public.')}",
        )


def legacy_flag(fixture):
    return fixture.run(f"SELECT {FLAG} FROM {CONFIG} WHERE singleton;")[0]


def set_legacy_flag(fixture, value):
    fixture.run(f"UPDATE {CONFIG} SET {FLAG} = {value} WHERE singleton;")


def profile_initialization_attempts(owner):
    user, _, auth = owner.seed(initialize=False)
    attempts = [(auth, f"INSERT INTO {PROFILES}(id,encryption_salt) VALUES('{user}','{SALT}');")]
    for empty_salt in ("NULL", "'  '"):
        user, _, auth = owner.seed(initialize=False)
        # Model preexisting NULL/blank profiles in this owned fixture. Normal
        # triggers and RLS still govern the authenticated initialization attempt.
        owner.run(
            "BEGIN; SET LOCAL session_replication_role=replica;"
            f"INSERT INTO {PROFILES}(id,encryption_salt) VALUES('{user}',{empty_salt});"
            "COMMIT;"
        )
        attempts.append((auth, f"UPDATE {PROFILES} SET encryption_salt='{SALT}' WHERE id='{user}';"))
    return attempts


def assert_direct_initialization_denied(fixture, attempts):
    for auth, sql in attempts:
        denied_without_effect(
            fixture, auth, sql, "P0001", "Legacy encryption initialization is disabled"
        )


def assert_profile_updates(owner, user, auth, version, previous_revision):
    # A same-owner legacy profile can still acquire its first verifier. The
    # fixture resets the verifier only so each stage exercises the real write.
    owner.run(
        "BEGIN; SET LOCAL session_replication_role=replica;"
        f"UPDATE {PROFILES} SET verifier_ciphertext=NULL,verifier_nonce=NULL WHERE id='{user}';"
        "COMMIT;"
    )
    assert owner.run(
        auth + f"UPDATE {PROFILES} SET verifier_ciphertext='{SALT}',verifier_nonce='{NONCE}' "
        f"WHERE id='{user}' RETURNING verifier_ciphertext,verifier_nonce;"
    )[0] == f"{SALT}|{NONCE}"
    keys = "AQAAAAAAAAAAAAAAAAAAAA==" if previous_revision == 0 else SALT
    for field in (
        "api_keys", "model_settings", "web_search_settings", "title_gen_settings",
        "system_prompts", "chat_retention_settings",
    ):
        ciphertext, nonce, revision = f"encrypted_{field}", f"{field}_nonce", f"{field}_revision"
        assert owner.run(
            auth + f"UPDATE {PROFILES} SET {ciphertext}='{keys}',{nonce}='{NONCE}',"
            f"{revision}={revision}+1 WHERE id='{user}' AND {revision}={previous_revision} "
            f"RETURNING {ciphertext},{nonce},{revision};"
        )[0] == f"{keys}|{NONCE}|{previous_revision + 1}"
    assert owner.run(
        auth + f"UPDATE {PROFILES} SET sync_version={version},last_sync_at=now(),"
        f"failed_decryption_attempts=1 WHERE id='{user}' "
        "RETURNING sync_version,last_sync_at IS NOT NULL,failed_decryption_attempts;"
    )[0] == f"{version}|t|1"
    assert owner.run(auth + "SELECT public.increment_own_failed_decryption_attempts();")[0] == "2"
    owner.run(auth + "SELECT public.reset_own_failed_decryption_attempts();")
    receipt = f"00000000-{version:04d}-4000-8000-{user.rsplit('-', 1)[-1]}"
    increment = f"SELECT public.increment_sync_version('{user}','{receipt}');"
    owner.run(auth + increment + increment)
    assert owner.run(
        f"SELECT encryption_salt,sync_version,failed_decryption_attempts "
        f"FROM {PROFILES} WHERE id='{user}';"
    )[0] == f"{SALT}|{version + 1}|0"


def assert_paused(fixture, user, auth):
    denied_without_effect(
        fixture, auth, call(f"'{user}'"), "PT503", "sync_identity_initialization_paused",
    )


def exercise_legacy_admission(fixture, owner):
    # The genesis fixture declares NOT NULL. Also exercise deployments with a
    # nullable legacy column, without changing production schema.
    fixture.run(f"ALTER TABLE {PROFILES} ALTER COLUMN encryption_salt DROP NOT NULL;")
    for prior, stored in ((True, "t"), (False, "f")):
        attempts = profile_initialization_attempts(owner)
        active_user, _, active_auth = owner.seed()
        set_legacy_flag(fixture, prior)
        apply(fixture, IDENTITY_ENDPOINT)
        assert legacy_flag(fixture) == stored

        # A standalone pause closes direct initialization and both RPCs. Its
        # first recorded flag survives a retry and is restored on resume.
        apply(fixture, IDENTITY_ENDPOINT, rollback=True)
        assert legacy_flag(fixture) == stored
        assert_direct_initialization_denied(fixture, attempts)
        assert_legacy_rpc_denials(fixture, active_auth)
        assert_paused(fixture, active_user, active_auth)
        set_legacy_flag(fixture, not prior)
        apply(fixture, IDENTITY_ENDPOINT, rollback=True)
        apply(fixture, IDENTITY_ENDPOINT)
        assert legacy_flag(fixture) == stored
        grants(fixture, legacy_enabled=False)
        assert fixture.run(active_auth + call(f"'{active_user}'"))[0] == f"{SALT}|f|0"

        apply(fixture, IDENTITY_CUTOFF)
        assert legacy_flag(fixture) == "f"
        assert_direct_initialization_denied(fixture, attempts)
        assert_legacy_rpc_denials(fixture, active_auth)
        assert_profile_updates(owner, active_user, active_auth, version=2, previous_revision=0)

        # Reapply explicitly closes the stored flag without overwriting the
        # first capture, even if the stored setting has since changed.
        set_legacy_flag(fixture, True)
        assert_direct_initialization_denied(fixture, attempts)
        apply(fixture, IDENTITY_CUTOFF)
        assert legacy_flag(fixture) == "f"

        # The endpoint pause/resume sequence preserves the active cutoff.
        apply(fixture, IDENTITY_ENDPOINT, rollback=True)
        assert_paused(fixture, active_user, active_auth)
        apply(fixture, IDENTITY_ENDPOINT)
        assert legacy_flag(fixture) == "f"
        assert_direct_initialization_denied(fixture, attempts)

        for _ in range(2):
            apply(fixture, IDENTITY_CUTOFF, rollback=True)
            assert legacy_flag(fixture) == stored
            assert_direct_initialization_denied(fixture, attempts)
            assert_legacy_rpc_denials(fixture, active_auth)
            assert_paused(fixture, active_user, active_auth)
        assert_profile_updates(owner, active_user, active_auth, version=4, previous_revision=1)
        wipe_user, _, wipe_auth = owner.seed(initialize=False)
        fixture.run(wipe_auth + f"SELECT public.wipe_own_sync_data_v2(0,'{CAP}');")
        assert fixture.run(
            f"SELECT encryption_salt,is_deleted,reset_generation FROM {PROFILES} WHERE id='{wipe_user}';"
        )[0] == "DELETED|t|1"

        # Operators can reapply cutoff while paused before resuming the endpoint.
        apply(fixture, IDENTITY_CUTOFF)
        assert legacy_flag(fixture) == "f"
        assert_paused(fixture, active_user, active_auth)
        apply(fixture, IDENTITY_ENDPOINT)
        assert legacy_flag(fixture) == "f"
        assert_direct_initialization_denied(fixture, attempts)
        assert fixture.run(active_auth + call(f"'{active_user}'"))[0] == f"{SALT}|f|0"
        apply(fixture, IDENTITY_CUTOFF, rollback=True)
        apply(fixture, IDENTITY_ENDPOINT)
        assert legacy_flag(fixture) == stored
        grants(fixture, legacy_enabled=False)
        if prior:
            for auth, sql in attempts:
                assert fixture.run(auth + sql.rstrip(";") + " RETURNING encryption_salt;")[0] == SALT
        else:
            assert_direct_initialization_denied(fixture, attempts)


def exercise(fixture):
    owner = OwnerFixture(fixture)
    owner.enable_reset_build()
    grants(fixture, legacy_enabled=True)
    user, _, auth = owner.seed(initialize=False)
    other, _, _ = owner.seed(initialize=False)
    for expected in ("NULL", f"'{other}'"):
        denied_without_effect(fixture, auth, call(expected), "42501", "sync_identity_owner_mismatch")
    denied_without_effect(
        fixture, "SET ROLE authenticated;", call(f"'{user}'"),
        "42501", "sync_identity_owner_mismatch",
    )
    for generation in ("NULL", -1):
        denied_without_effect(
            fixture, auth, call(f"'{user}'", generation),
            "22023", "sync_identity_generation_required",
        )
    denied_without_effect(
        fixture, auth, call(f"'{user}'", 1), "PT409", "sync_identity_generation_changed"
    )
    assert fixture.run(auth + call(f"'{user}'"))[0] == f"{SALT}|f|0"
    lapse(owner, user)
    assert fixture.run(auth + call(f"'{user}'"))[0] == f"{SALT}|f|0"
    fixture.run(
        "INSERT INTO public.sync_account_ciphertext_epochs(user_id,ciphertext_version,migration_state)"
        f" VALUES('{user}',2,'stable');"
    )
    before = fixture.run(SNAPSHOT)[0]
    _, error = fixture.run(auth + call(f"'{user}'"), 3)
    assert "42501" in error and "SYNC_CLIENT_UPGRADE_REQUIRED" in error, error
    assert "SYNC_SUBSCRIPTION_REQUIRED" not in error
    assert fixture.run(SNAPSHOT)[0] == before
    fixture.run(f"DELETE FROM public.sync_account_ciphertext_epochs WHERE user_id='{user}';")

    apply(fixture, IDENTITY_CUTOFF)
    assert_legacy_rpc_denials(fixture, auth)
    owner.seed()
    reset_user, _, reset_auth = owner.seed(initialize=False)
    fixture.run(reset_auth + f"SELECT public.wipe_own_sync_data_v2(0,'{CAP}');")
    denied_without_effect(
        fixture, reset_auth, call(f"'{reset_user}'"), "PT409", "sync_identity_generation_changed"
    )
    assert fixture.run(reset_auth + initialize(owner=owner, user=reset_user))[0] == f"{SALT}|f|1"
    denied_without_effect(
        fixture, reset_auth, initialize(owner=owner, user=reset_user),
        "P0001", "No matching reset is pending",
    )

    for migration in (IDENTITY_CUTOFF, IDENTITY_ENDPOINT):
        apply(fixture, migration, rollback=True)
        grants(fixture, legacy_enabled=False)
        denied_without_effect(
            fixture, auth, call(f"'{other}'"), "42501", "sync_identity_owner_mismatch",
        )
        denied_without_effect(
            fixture, auth, call(f"'{user}'"), "PT503", "sync_identity_initialization_paused",
        )
    apply(fixture, IDENTITY_CUTOFF)
    apply(fixture, IDENTITY_ENDPOINT)
    grants(fixture, legacy_enabled=False)
    assert fixture.run(auth + call(f"'{user}'"))[0] == f"{SALT}|f|0"
    apply(fixture, IDENTITY_CUTOFF, rollback=True)
    apply(fixture, IDENTITY_ENDPOINT)
    exercise_legacy_admission(fixture, owner)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pg-bin", required=True)
    parser.add_argument("--psql", required=True)
    args = parser.parse_args()
    with contextlib.redirect_stdout(io.StringIO()):
        fixture = PostgresMigrationFixture(
            args.pg_bin, args.psql, exclude_migrations=(IDENTITY_CUTOFF,)
        ).__enter__()
    try:
        exercise(fixture)
        print("PASS owner-bound setup, reset, exact retry, cutoff, pause and flag restoration")
    finally:
        fixture.close()


if __name__ == "__main__":
    main()
