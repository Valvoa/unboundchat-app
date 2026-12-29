#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Socket-only PG16 regression for the capability-owned format-3 reset finish."""

import argparse
import contextlib
from concurrent.futures import ThreadPoolExecutor
import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import time

from audit_sync_owner_admission_test import OwnerFixture
from postgres_migration_fixture import IDENTITY_RPC, PostgresMigrationFixture, current_identity_contract
from sync_pending_reset_status_test import LOG_SETTINGS, SNAPSHOT
from sync_session_passphrase_rebind_test import (
    NONCE, SEED_SALT, SEED_VERIFIER, Secret, b64, with_session,
)

FINISH = "public.initialize_own_sync_encryption_v2"
CURRENT_FINISH = f"public.{IDENTITY_RPC}"
FINGERPRINT = "public.get_sync_reset_finish_format()"
GENERATION = 726403291
SALT = b64(bytes(range(32)))
CAP_RAW = hashlib.sha256(b"slice F synthetic capability").digest()
WRONG_CAP_RAW = hashlib.sha256(b"slice F wrong synthetic capability").digest()
BASE_MIGRATION = "20261120115403_sync_session_passphrase_rebind.sql"
MIGRATIONS = Path(__file__).resolve().parents[2] / "supabase/migrations"
FINISH_MIGRATION = "20261122121000_sync_reset_finish_format.sql"
RESET_ORDER_MIGRATION = "20261124100000_sync_reset_version_lock_and_deletion_order.sql"
RESET_BUILD_GATE_MIGRATION = "20261124110500_sync_reset_finish_build_gate.sql"
RUN_POLICIES = "20261122120500_sync_agent_runs_active_profile.sql"
FINISH_ROLLBACK = MIGRATIONS.parent / "rollbacks/20261122121000_sync_reset_finish_format.rollback.sql"
CIPHERTEXT_TABLES = (
    "sync_folders", "sync_conversations", "sync_messages", "sync_attachments",
    "sync_tool_data", "sync_agent_memories", "sync_agent_runs", "sync_agent_skills",
    "sync_agent_skill_files", "sync_tasks", "sync_workspace_files",
    "sync_conversation_preferences", "user_ssh_authority",
)
SIGNATURE = f"{FINISH}(text,text,text,text,bigint,text)"
CURRENT_SIGNATURE = f"{CURRENT_FINISH}(uuid,bigint,text,text,text,text,bigint,text)"
LEGACY_BIND = "$1::text,$2::text,$3::text,$4::text,$5::bigint,$6::text"
CURRENT_BIND = "$1::uuid,$2::bigint,$3::text,$4::text,$5::text,$6::text,$7::bigint,$8::text"
# AES-256-GCM with synthetic key bytes(range(32)), nonce = fixture ID as
# 12-byte big-endian, and plaintext b"verify-v1". AAD is the existing
# revision-0 profile verifier context with the OwnerFixture UUID for both IDs.
# Ciphertext and tag are concatenated before base64, as in the Dart writer.
VERIFIERS = {
    10001: ("v3:I4EQX3Q5HxIYLWpYN9Y6q8XGGK8g4upFsg==", "AAAAAAAAAAAAACcR"),
    10002: ("v3:f3YeAYtVqLoeT3BbBeP2ok9yC6UL8XVFaw==", "AAAAAAAAAAAAACcS"),
    10003: ("v3:YoPaAUvPutnSRkVdsfr3B5udcpi0hnj/UQ==", "AAAAAAAAAAAAACcT"),
    10004: ("v3:4G+JTx48VZR/iKuer4Wp9bw3mI6CvA/mcA==", "AAAAAAAAAAAAACcU"),
}


def bound_query(query, values):
    # psql 16 sends an extended-protocol bind via stdin. No secret literals in
    # the statement, argv, exported environment, or a temporary SQL file.
    arguments = " ".join(
        "'" + str(value).replace("\\", "\\\\").replace("'", "\\'") + "'" for value in values
    )
    return f"{query}\n\\bind {arguments}\n\\g\n"


def request_method(method):
    return "" if method is None else f"SET request.method='{method}';\n"


def rpc(fixture, auth, query, values, *, canaries=(), method="POST"):
    out, diagnostics = fixture.run(
        LOG_SETTINGS + auth + request_method(method)
        + "\\set ON_ERROR_STOP off\n"
        + bound_query(query, values) + "\\echo :SQLSTATE\n"
    )
    client_output = (out + diagnostics).encode()
    assert not any(needle in client_output for needle in canaries), (
        "sentinel in client result or diagnostics"
    )
    *rows, state = out.splitlines()
    return "\n".join(rows), state, diagnostics


def rollout(fixture, argon, aad):
    if aad:
        fixture.run("UPDATE public.sync_revision_rollout_config "
                    "SET legacy_null_base_revision_enabled = false;")
    fixture.run("UPDATE public.sync_encryption_rollout_config "
                f"SET argon2id_sync_writes_enabled = {argon}, aad_sync_writes_enabled = {aad};")
    assert fixture.run(
        "SELECT argon2id_sync_writes_enabled, aad_sync_writes_enabled "
        "FROM public.sync_encryption_rollout_config;"
    )[0] == "|".join("t" if flag else "f" for flag in (argon, aad))


def wire_canaries(raw_values):
    return {encoded for raw in raw_values
            for encoded in (b64(raw).rstrip("=").encode(), raw.hex().encode())}


class Pending:
    def __init__(self, owner, *, profile=True, before_wipe=None):
        self.fixture = owner.fixture
        # Use the real wipe. Send a distinct capability per owner so each
        # fixture has independent reset authority.
        self.cap_raw = hashlib.sha256(CAP_RAW + str(owner.index + 1).encode()).digest()
        self.capability = b64(self.cap_raw)
        self.secret = Secret(f"slice F {owner.index + 1}")
        self.canaries = wire_canaries((self.cap_raw, self.secret.raw, self.secret.h_raw, WRONG_CAP_RAW))
        self.user, self.session, self.auth = owner.seed(initialize=False)
        previous = GENERATION - 1 if profile else 0
        self.generation = previous + 1
        # An existing stable format-1 profile remains a valid wipe source
        # even after the deployment has enabled either new-write flag.
        self.fixture.run(
            "BEGIN; SET LOCAL unboundchat.sync_encryption_transition='initialize';"
            "INSERT INTO public.sync_account_ciphertext_epochs(user_id,ciphertext_version) "
            f"VALUES('{self.user}',1);"
            + (
                "INSERT INTO public.user_sync_profiles(id,encryption_salt,verifier_ciphertext,"
                "verifier_nonce,reset_generation) "
                f"VALUES('{self.user}','{SEED_SALT}','{SEED_VERIFIER}','{NONCE}',{previous});"
                "INSERT INTO public.sync_session_reset_generations(session_id,user_id,reset_generation) "
                f"VALUES('{self.session}','{self.user}',{previous});"
                if profile else ""
            )
            + "COMMIT;"
        )
        if before_wipe is not None:
            before_wipe(self, previous)
        receipt, state, diagnostics = rpc(
            self.fixture, self.auth, "SELECT public.wipe_own_sync_data_v2($1::bigint,$2::text)",
            (previous, self.capability), canaries=self.canaries,
        )
        assert (state, diagnostics) == ("00000", "")
        assert json.loads(receipt)["reset_generation"] == self.generation
        # The rollout matrix uses the account-specific AAD vectors. Additional
        # SQL-only cases reuse the same valid wire shape for transition checks.
        self.ciphertext, self.nonce = VERIFIERS.get(owner.index, VERIFIERS[10001])
        self.frozen = [SALT, self.ciphertext, self.nonce, self.generation, False]
        wipe_rows = self.fixture.run(
            "SELECT profile.is_deleted, profile.encryption_salt, profile.reset_generation, "
            "encode(guard.nonce_hash, 'hex'), binding.reset_generation, "
            "epoch.user_id IS NULL, capability.session_id IS NULL "
            "FROM public.user_sync_profiles AS profile "
            "JOIN public.sync_encryption_reset_guards AS guard ON guard.user_id = profile.id "
            "JOIN public.sync_session_reset_generations AS binding ON binding.user_id = profile.id "
            "LEFT JOIN public.sync_account_ciphertext_epochs AS epoch ON epoch.user_id = profile.id "
            "LEFT JOIN public.sync_session_ciphertext_capabilities AS capability "
            f"ON capability.session_id = binding.session_id WHERE profile.id = '{self.user}' "
            f"AND binding.session_id = '{self.session}' AND profile.reset_generation = guard.reset_generation;"
        )[0].split("|")
        assert wipe_rows[:4] == [
            "t", "DELETED", str(self.generation), hashlib.sha256(self.cap_raw).hexdigest(),
        ]
        assert wipe_rows[4] == str(previous)
        assert wipe_rows[6] == "t"
        if profile:
            assert wipe_rows[5] == "t"

    def finish(self, capability=None, auth=None, h=None, *, method="POST", generation=None):
        query, values = self.finish_call(capability, h, generation)
        return rpc(self.fixture, self.auth if auth is None else auth, query, values,
                   canaries=self.canaries, method=method)

    def finish_call(self, capability=None, h=None, generation=None):
        values = (
            SALT, self.ciphertext, self.nonce,
            self.capability if capability is None else capability,
            self.generation if generation is None else generation,
            self.secret.h if h is None else h,
        )
        if current_identity_contract(self.fixture):
            return f"SELECT * FROM {CURRENT_FINISH}({CURRENT_BIND})", (self.user, self.generation, *values)
        return f"SELECT * FROM {FINISH}({LEGACY_BIND})", values

    def active(self):
        out, _ = self.fixture.run(
            "SELECT json_build_array(encryption_salt, verifier_ciphertext, verifier_nonce, "
            f"reset_generation, is_deleted) FROM public.user_sync_profiles WHERE id = '{self.user}';"
            "SELECT encode(verifier_hash, 'hex') FROM public.sync_rebind_verifiers "
            f"WHERE user_id = '{self.user}' AND reset_generation = {self.generation};"
        )
        profile, *h = out.splitlines()
        return json.loads(profile), h[0] if h else None

    def assert_frozen(self, label, result):
        active_profile, stored_h = self.active()
        _, state, diagnostics = result
        error = diagnostics.splitlines()[0] if diagnostics else state
        assert active_profile == self.frozen and stored_h == self.secret.h_raw.hex(), (
            f"{label}: active_profile == frozen_target_tuple and stored_h == expected_h; {error}"
        )
        assert (result[0], state, diagnostics) == (f"{SALT}|f|{self.generation}", "00000", "")
        assert self.fixture.run(
            "SELECT epoch.ciphertext_version, epoch.migration_state, "
            "epoch.migration_session_id IS NULL, epoch.migration_started_at IS NULL, "
            "capability.max_format_version, binding.reset_generation "
            "FROM public.sync_account_ciphertext_epochs AS epoch "
            "JOIN public.sync_session_ciphertext_capabilities AS capability USING (user_id) "
            "JOIN public.sync_session_reset_generations AS binding USING (user_id, session_id) "
            f"WHERE epoch.user_id = '{self.user}' AND capability.session_id = '{self.session}';"
            f"SELECT count(*) FROM public.sync_encryption_reset_guards WHERE user_id = '{self.user}';"
        )[0] == f"3|stable|t|t|3|{self.generation}\n0"
        print(f"PASS {label}: frozen tuple and H, stable v3, current session, guard consumed")


def assert_refusal(pending, label, state, message, *, hint=None, **kwargs):
    before = pending.fixture.run(SNAPSHOT)[0]
    result, actual_state, diagnostics = pending.finish(**kwargs)
    assert pending.fixture.run(SNAPSHOT)[0] == before, f"{label}: table rows changed"
    first_line = diagnostics.splitlines()[0] if diagnostics else actual_state
    assert (result, actual_state, first_line) == ("", state, f"ERROR:  {state}: {message}"), (
        f"{label}: expected {state} {message}; {first_line}"
    )
    assert [line for line in diagnostics.splitlines() if line.startswith("HINT:")] == (
        [] if hint is None else [f"HINT:  {hint}"]
    ), label
    print(f"PASS {label}: {state} {message}; all rows byte-equal")


def refusals(pending):
    fixture = pending.fixture
    assert_refusal(pending, "wrong capability", "P0001",
                   "Reset capability does not match the pending wipe", capability=b64(WRONG_CAP_RAW))
    assert_refusal(pending, "malformed bound capability", "P0001",
                   "Reset capability does not match the pending wipe", capability=pending.capability + "!")
    assert_refusal(pending, "wrong generation", "P0001",
                   "Reset capability does not match the pending wipe", generation=GENERATION + 1)
    assert_refusal(pending, "malformed bound H", "P0001", "Invalid rebind verifier",
                   h=pending.secret.h + "!")
    fixture.run(f"INSERT INTO storage.objects(bucket_id,name) "
                f"VALUES('sync-attachments','{pending.user}/legacy');")
    assert_refusal(pending, "cleanup legacy object", "PT409", "sync_blob_cleanup_pending",
                   hint="SYNC_CLEANUP_LEGACY_OBJECTS")
    fixture.run(f"DELETE FROM storage.objects WHERE name='{pending.user}/legacy';"
                "INSERT INTO public.sync_blob_cleanup_jobs(user_id,storage_key,lease_until) "
                f"VALUES('{pending.user}','{pending.user}/lease',now()+interval '1 day');")
    assert_refusal(pending, "cleanup active lease", "PT409", "sync_blob_cleanup_pending",
                   hint="SYNC_CLEANUP_LEASES")
    fixture.run(f"DELETE FROM public.sync_blob_cleanup_jobs WHERE user_id='{pending.user}';"
                f"UPDATE public.user_subscriptions SET subscription_expires_at=now()-interval '30 days' "
                f"WHERE user_id='{pending.user}';")
    try:
        assert_refusal(pending, "entitlement", "42501",
                       "Sync profile creation requires an active subscription", hint="SYNC_SUBSCRIPTION_REQUIRED")
    finally:
        fixture.run("UPDATE public.user_subscriptions SET subscription_expires_at=now()+interval '30 days' "
                    f"WHERE user_id='{pending.user}';")


def non_post(check, owner, pendings):
    for method in (None, "", "GET", "HEAD"):
        pending = Pending(owner)
        pendings.append(pending)
        check(
            assert_refusal, pending, f"method {method!r} finish", "PT405",
            "sync_reset_finish_post_required", method=method,
        )
    for method in ("GET", "HEAD"):
        check(
            assert_refusal, pending, f"read-only {method} finish", "PT405",
            "sync_reset_finish_post_required", method=method,
            auth="SET default_transaction_read_only=on;" + pending.auth,
        )
    check(
        assert_refusal, pending, "method checked before capability match", "PT405",
        "sync_reset_finish_post_required", method="GET", capability=b64(WRONG_CAP_RAW),
    )


def revoked(pending):
    pending.fixture.run(f"DELETE FROM auth.sessions WHERE id='{pending.session}';")
    try:
        assert_refusal(pending, "revocation", "PT401", "device_session_revoked")
    finally:
        pending.fixture.run(f"INSERT INTO auth.sessions(id,user_id) VALUES('{pending.session}','{pending.user}');")


def retry_after_lost_reply(pending):
    assert_refusal(pending, "exact replay after committed finish", "P0001",
                   "Rebind verifier requires a reset or first setup")
    before = pending.fixture.run(SNAPSHOT)[0]
    response = rpc(
        pending.fixture, pending.auth,
        "SELECT public.confirm_own_sync_rebind_verifier"
        "($1::bigint,$2::text,$3::text,$4::text,false)->>'status'",
        (GENERATION, pending.secret.r, SALT, pending.ciphertext), canaries=pending.canaries,
    )
    assert response == ("matches", "00000", "")
    assert pending.active() == (pending.frozen, pending.secret.h_raw.hex())
    assert pending.fixture.run(SNAPSHOT)[0] == before
    print("PASS lost reply: exact replay and repair-disabled proof confirmation wrote nothing")


def legacy_parity(fixture, pending, initialized_auth, fresh_auth):
    shipped = (MIGRATIONS / BASE_MIGRATION).read_text()
    start = shipped.index(f"CREATE FUNCTION {FINISH}(")
    end = shipped.index("\n$$;", start) + len("\n$$;")
    base = shipped[start:end].replace("CREATE FUNCTION", "CREATE OR REPLACE FUNCTION", 1)
    # Roll back each call within the same outer transaction so both versions
    # see identical rows and transaction timestamps. Refusal tuple identities
    # are covered separately by SNAPSHOT in assert_refusal.
    logical_snapshot = SNAPSHOT.replace(", t.xmin::text, t.ctid::text", "")
    cases = (
        ("first setup", fresh_auth, "$1,$2,$3", (SALT, SEED_VERIFIER, NONCE)),
        ("first setup with H", fresh_auth, "$1,$2,$3,p_rebind_verifier_hash=>$4",
         (SALT, SEED_VERIFIER, NONCE, pending.secret.h)),
        ("active exact initialization", initialized_auth, "$1,$2,$3", (SEED_SALT, SEED_VERIFIER, NONCE)),
        ("active request with H", initialized_auth, "$1,$2,$3,p_rebind_verifier_hash=>$4",
         (SEED_SALT, SEED_VERIFIER, NONCE, pending.secret.h)),
        ("guarded format 1", pending.auth, "$1,$2,$3,$4,$5::bigint",
         (SALT, SEED_VERIFIER, NONCE, pending.capability, GENERATION)),
        ("guarded format 1 with H", pending.auth, "$1,$2,$3,$4,$5::bigint,$6",
         (SALT, SEED_VERIFIER, NONCE, pending.capability, GENERATION, pending.secret.h)),
        ("guarded format 3 without H", pending.auth, "$1,$2,$3,$4,$5::bigint",
         (SALT, pending.ciphertext, pending.nonce, pending.capability, GENERATION)),
    )
    for label, auth, arguments, values in cases:
        query = bound_query(f"SELECT * FROM {FINISH}({arguments})", values)
        probe = (
            "SAVEPOINT parity_probe;" + auth + "\n" + query + "\\echo :SQLSTATE\n"
            "RESET ROLE;\n" + logical_snapshot + "\nROLLBACK TO parity_probe;\n"
        )
        before = fixture.run(SNAPSHOT)[0]
        out, diagnostics = fixture.run(
            LOG_SETTINGS + "\\set ON_ERROR_STOP off\n\\set ON_ERROR_ROLLBACK on\nBEGIN;\n"
            + probe + "\\echo parity_boundary\n" + base + "\n" + probe + "ROLLBACK;"
        )
        assert not any(needle in diagnostics.encode() for needle in pending.canaries), (
            "sentinel in legacy response or diagnostics"
        )
        changed, original = out.split("\nparity_boundary\n")
        assert changed == original, f"{label}: legacy output, SQLSTATE or logical writes differ"
        # PostgreSQL's internal CONTEXT line offsets move when PL/pgSQL grows.
        # Compare the diagnostic fields returned to RPC clients byte for byte.
        visible = [line for line in diagnostics.splitlines()
                   if line.startswith(("ERROR:", "DETAIL:", "HINT:", "NOTICE:", "WARNING:"))]
        middle = len(visible) // 2
        assert len(visible) % 2 == 0 and visible[:middle] == visible[middle:], label
        assert fixture.run(SNAPSHOT)[0] == before, f"{label}: parity transaction escaped rollback"
        print(f"PASS legacy parity {label}: response, SQLSTATE, message, detail, hint and writes byte-equal")


def run_write(user, record="survivor", *, ciphertext="opaque"):
    return (
        "INSERT INTO public.sync_agent_runs(user_id,sync_id,encrypted_data,nonce) "
        f"VALUES('{user}','{record}','{ciphertext}','nonce') RETURNING sync_id;"
    )


def session_for(pending, suffix):
    session = f"bbbbbbbb-bbbb-4bbb-8bbb-{pending.user[-8:]}{suffix:04d}"
    pending.fixture.run(f"INSERT INTO auth.sessions(id,user_id) VALUES('{session}','{pending.user}');")
    return session, with_session(pending.auth, session)


def bind(pending, auth):
    assert pending.fixture.run(
        auth + f"SELECT public.is_current_sync_session_generation('{pending.user}');"
    )[0] == "t"


def seed_old_run(pending, auth):
    # Seed under the shipped pre-policy admission, as a device could have done
    # before the policy migration. The fixture applies the policy afterward.
    assert pending.fixture.run(auth + run_write(pending.user))[0] == "survivor"


def pending_insert_is_denied(pending, auth):
    before = pending.fixture.run(SNAPSHOT)[0]
    out, diagnostics = pending.fixture.run(
        auth + "\n\\set ON_ERROR_STOP off\n" + run_write(pending.user, "denied") + "\n\\echo :SQLSTATE\n"
    )
    *rows, state = out.splitlines()
    result = "\n".join(rows)
    assert (result, state) == ("", "42501") and "row-level security policy" in diagnostics, (
        f"pending reset refuses agent-run INSERT; got SQLSTATE {state}"
    )
    assert pending.fixture.run(SNAPSHOT)[0] == before
    print("PASS pending reset refuses INSERT and leaves tables byte-equal")


def pending_update_is_denied(pending, auth):
    before = pending.fixture.run(SNAPSHOT)[0]
    update = (
        "UPDATE public.sync_agent_runs SET encrypted_data='changed',base_revision=revision "
        f"WHERE user_id='{pending.user}' AND sync_id='survivor' RETURNING sync_id;"
    )
    result = pending.fixture.run(auth + update)[0]
    assert result == "", f"pending reset refuses agent-run UPDATE; returned {result!r}"
    assert pending.fixture.run(SNAPSHOT)[0] == before
    print("PASS pending reset refuses UPDATE and leaves tables byte-equal")


def visibility(fixture, auth, other_auth):
    query = "SELECT sync_id FROM public.sync_agent_runs ORDER BY sync_id;"
    allowed = tuple(fixture.run(role + query)[0] for role in (auth, other_auth))
    denied = tuple(
        "42501" in fixture.run(f"SET ROLE {role};" + query, 3)[1]
        for role in ("anon", "service_role")
    )
    return allowed, denied


def epoch_for(pending):
    return pending.fixture.run(
        "SELECT ciphertext_version,migration_state "
        f"FROM public.sync_account_ciphertext_epochs WHERE user_id='{pending.user}';"
    )[0]


def enable_argon(fixture):
    rollout(fixture, True, False)
    fixture.run(
        "UPDATE public.sync_encryption_rollout_config "
        "SET argon2id_sync_writes_enabled_at=now()-interval '21 minutes';"
    )


def begin_migration(fixture, auth, expected="migrate"):
    assert fixture.run(
        auth + "SELECT public.begin_argon2id_sync_ciphertext_migration_v3()->>'status';"
    )[0] == expected


def rewrite_run(fixture, auth, record, revision):
    result = fixture.run(
        auth + "SELECT public.rewrite_sync_ciphertext("
        f"'sync_agent_runs','{record}',{revision},'v2:opaque','nonce',NULL);"
    )[0]
    assert result == "t", "definer rewrite can still update an existing row"


def no_ciphertext_before_finish_survives(pending):
    fixture = pending.fixture
    for table in CIPHERTEXT_TABLES:
        count = fixture.run(
            f"SELECT count(*) FROM public.{table} WHERE user_id='{pending.user}';"
        )[0]
        assert count == "0", f"finish removes pre-finish ciphertext from {table}; found {count}"
    columns = (
        "encrypted_api_keys", "encrypted_model_settings", "encrypted_web_search_settings",
        "encrypted_title_gen_settings", "encrypted_system_prompts",
        "encrypted_chat_retention_settings",
    )
    empty = " AND ".join(f"{column} IS NULL" for column in columns)
    assert fixture.run(
        f"SELECT {empty} FROM public.user_sync_profiles WHERE id='{pending.user}';"
    )[0] == "t"
    print(f"PASS finish leaves no pre-finish ciphertext in all {len(CIPHERTEXT_TABLES) + 1} tables")


def run_snapshot(fixture, user):
    return fixture.run(
        "SELECT to_jsonb(run),xmin,ctid FROM public.sync_agent_runs AS run "
        f"WHERE user_id='{user}' ORDER BY sync_id;"
    )[0]


def run_policy_cases(check, owner, pendings):
    fixture = owner.fixture
    rollout(fixture, False, False)
    pending, rollback, without_epoch = (Pending(owner) for _ in range(3))
    pendings.extend((pending, rollback, without_epoch))
    _, writer = session_for(pending, 1)
    _, rollback_writer = session_for(rollback, 1)
    _, plain_writer = session_for(without_epoch, 1)
    for state, auth in ((pending, writer), (rollback, rollback_writer), (without_epoch, plain_writer)):
        bind(state, auth)
        seed_old_run(state, auth)

    healthy_user, _, healthy_auth = owner.seed()
    fixture.run(healthy_auth + run_write(healthy_user, "healthy_before"))
    before_reads = visibility(fixture, writer, healthy_auth)
    assert before_reads == (("survivor", "healthy_before"), (True, True))

    migration = MIGRATIONS / RUN_POLICIES
    if migration.exists():
        fixture.run(migration.read_text())
    assert visibility(fixture, writer, healthy_auth) == before_reads
    print("PASS SELECT returns identical rows for owner, other owner, anon and service role")

    assert fixture.run(healthy_auth + run_write(healthy_user, "healthy_after"))[0] == "healthy_after"
    assert fixture.run(
        healthy_auth + "UPDATE public.sync_agent_runs "
        "SET encrypted_data='updated',base_revision=revision "
        "WHERE sync_id='healthy_after' RETURNING sync_id;"
    )[0] == "healthy_after"
    print("PASS active profile still admits agent-run INSERT and UPDATE")

    for assertion in (pending_insert_is_denied, pending_update_is_denied):
        check(assertion, pending, writer)

    fixture.run(f"INSERT INTO storage.objects(bucket_id,name) VALUES('sync-attachments','{rollback.user}/legacy');")
    check(assert_refusal, rollback, "finish rollback preserves unrewritten run",
          "PT409", "sync_blob_cleanup_pending", hint="SYNC_CLEANUP_LEGACY_OBJECTS")

    other_before = run_snapshot(fixture, healthy_user)
    without_epoch.assert_frozen("finish with an unrewritten survivor", without_epoch.finish())
    check(no_ciphertext_before_finish_survives, without_epoch)
    assert run_snapshot(fixture, healthy_user) == other_before

    enable_argon(fixture)
    begin_migration(fixture, writer)
    begin_migration(fixture, rollback_writer)
    # An active format-1 account can still use the same migration rewrite.
    begin_migration(fixture, healthy_auth)
    rewrite_run(fixture, healthy_auth, "healthy_before", 1)
    print("PASS active profile still admits the definer rewrite")

    # Re-read the actual revision so the same assertion works on either policy.
    for state, auth in ((pending, writer), (rollback, rollback_writer)):
        revision = fixture.run(
            f"SELECT revision FROM public.sync_agent_runs WHERE user_id='{state.user}' AND sync_id='survivor';"
        )[0]
        rewrite_run(fixture, auth, "survivor", revision)
    check(assert_refusal, rollback, "finish rollback preserves rewritten run and registrations",
          "PT409", "sync_blob_cleanup_pending", hint="SYNC_CLEANUP_LEGACY_OBJECTS")

    check(assert_refusal, pending, "wrong capability preserves existing epoch", "P0001",
          "Reset capability does not match the pending wipe", capability=b64(WRONG_CAP_RAW))
    check(assert_refusal, pending, "wrong guard generation preserves existing epoch", "P0001",
          "Reset capability does not match the pending wipe", generation=pending.generation + 1)
    other_before = run_snapshot(fixture, healthy_user)
    result = pending.finish()
    check(pending.assert_frozen, "finish replaces epoch created after wipe", result)
    check(no_ciphertext_before_finish_survives, pending)
    assert run_snapshot(fixture, healthy_user) == other_before
    print("PASS finish preserves another owner's runs byte-for-byte")
    state = fixture.run(
        writer + f"SELECT public.is_sync_write_format_compatible('{pending.user}');"
    )[0]
    check(assert_old_session_refused, fixture, pending, writer, state)


def assert_old_session_refused(fixture, pending, writer, compatible):
    assert compatible == "f", "obsolete epoch session must fail closed at the write-format check"
    before = fixture.run(SNAPSHOT)[0]
    _, error = fixture.run(writer + run_write(pending.user, "obsolete_epoch"), 3)
    assert "42501" in error
    assert fixture.run(SNAPSHOT)[0] == before
    bind(pending, writer)
    assert fixture.run(writer + "SELECT public.bootstrap_sync_ciphertext_session_v3();")[0] == "t"
    assert fixture.run(
        writer + run_write(pending.user, "new_epoch", ciphertext="v3:opaque")
    )[0] == "new_epoch"
    print("PASS old registration fails closed and an ordinary bootstrap allows a new write")


def ssh_insert(user, generation):
    return (
        "INSERT INTO public.user_ssh_authority(user_id,reset_generation,ciphertext,nonce) "
        f"VALUES('{user}',{generation},'opaque','nonce') RETURNING revision;"
    )


def ssh_update(user):
    return (
        "UPDATE public.user_ssh_authority SET revision=revision+1,ciphertext='updated' "
        f"WHERE user_id='{user}' RETURNING revision;"
    )


def ssh_snapshot(fixture, user):
    return fixture.run(
        "SELECT to_jsonb(authority),xmin,ctid FROM public.user_ssh_authority AS authority "
        f"WHERE user_id='{user}';"
    )[0]


def ssh_policy_cases(check, owner, pendings):
    fixture = owner.fixture
    rollout(fixture, False, False)

    def seed_ssh(pending, previous):
        assert fixture.run(pending.auth + ssh_insert(pending.user, previous))[0] == "1"
        assert fixture.run(pending.auth + ssh_update(pending.user))[0] == "2"

    with_row = Pending(owner, before_wipe=seed_ssh)
    pending_write = Pending(owner)
    cleanup = Pending(owner, before_wipe=seed_ssh)
    pendings.extend((with_row, pending_write, cleanup))
    print("PASS active profile admits SSH INSERT and UPDATE before wipe")
    other_user, _, other_auth = owner.seed()
    assert fixture.run(other_auth + ssh_insert(other_user, 0))[0] == "1"
    other_row = ssh_snapshot(fixture, other_user)

    _, pending_insert_auth = session_for(pending_write, 3)
    bind(pending_write, pending_insert_auth)
    assert fixture.run(pending_insert_auth + ssh_insert(pending_write.user, pending_write.generation))[0] == "1"
    cleanup_row = ssh_snapshot(fixture, cleanup.user)
    assert cleanup_row, "cleanup rollback probe requires a pre-wipe SSH row"
    fixture.run(f"INSERT INTO storage.objects(bucket_id,name) VALUES('sync-attachments','{cleanup.user}/legacy');")
    assert_refusal(cleanup, "finish rollback with an SSH row", "PT409",
                   "sync_blob_cleanup_pending", hint="SYNC_CLEANUP_LEGACY_OBJECTS")
    assert ssh_snapshot(fixture, cleanup.user) == cleanup_row
    print("PASS PT409 rolls back finish and preserves the SSH row byte-for-byte")

    with_row.assert_frozen("finish with a pre-wipe SSH row", with_row.finish())
    check(assert_ssh_row_gone, with_row)
    check(no_ciphertext_before_finish_survives, with_row)
    assert ssh_snapshot(fixture, other_user) == other_row
    print("PASS finish preserves another owner's SSH row byte-for-byte")

    pending_write.assert_frozen("finish after a pending-window SSH write", pending_write.finish())
    check(assert_ssh_row_gone, pending_write, "pending-window")
    if not ssh_snapshot(fixture, pending_write.user):
        _, fresh = session_for(pending_write, 4)
        assert fixture.run(fresh + ssh_insert(pending_write.user, pending_write.generation))[0] == "1"
        print("PASS new-generation session can insert SSH authority after finish")


def assert_ssh_row_gone(pending, origin="pre-wipe"):
    assert ssh_snapshot(pending.fixture, pending.user) == "", f"{origin} SSH row survives finish"
    print(f"PASS finish removes the {origin} SSH row")


def no_profile_epoch(check, owner, pendings):
    pending = Pending(owner, profile=False)
    pendings.append(pending)
    check(assert_no_profile_retirement, pending)
    check(pending.assert_frozen, "no-profile wipe and finish retire pre-wipe epoch", pending.finish())


def assert_no_profile_retirement(pending):
    assert epoch_for(pending) == "", "tombstone INSERT retires existing epoch"
    print("PASS tombstone INSERT retires existing epoch")


def missing_tombstone(check, owner, pendings):
    pending = Pending(owner)
    pendings.append(pending)
    pending.fixture.run(
        f"DELETE FROM public.user_sync_profiles WHERE id='{pending.user}';"
        "INSERT INTO public.sync_account_ciphertext_epochs(user_id,ciphertext_version) "
        f"VALUES('{pending.user}',3);"
        "INSERT INTO public.sync_session_ciphertext_capabilities "
        "(user_id,session_id,max_format_version) "
        f"VALUES('{pending.user}','{pending.session}',3);"
    )
    check(assert_refusal, pending, "missing matching tombstone preserves existing epoch",
          "P0001", "Stale sync reset generation")


def wait_for_block(fixture, name):
    stop = time.monotonic() + 4
    while time.monotonic() < stop:
        active, _ = fixture.run(
            "SELECT wait_event_type FROM pg_stat_activity "
            f"WHERE application_name='{name}';"
        )
        if active == "Lock":
            return
        time.sleep(0.025)
    raise AssertionError(f"{name} did not block on the owned transaction")


def send_sql(connection, sql):
    connection.stdin.write(sql + "\n")
    connection.stdin.flush()


@contextlib.contextmanager
def held_connection(fixture):
    with subprocess.Popen(fixture.args, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, text=True) as connection:
        try:
            send_sql(connection, "SET statement_timeout='7s';")
            yield connection
        finally:
            connection.stdin.close()
            connection.wait(timeout=8)
            assert connection.returncode == 0, connection.stderr.read()


def expect_progress(connection, token):
    assert connection.stdout.readline().strip() == token


# A test-owned barrier holds the first transaction after it acquires the
# contested row lock. Releasing it lets that transaction finish normally.
RACE_BARRIER = 21221000
WAIT_FOR_RACE_BARRIER = f"DO $$ BEGIN PERFORM pg_advisory_xact_lock({RACE_BARRIER}); END $$;"


@contextlib.contextmanager
def hold_race_barrier(fixture):
    with held_connection(fixture) as controller:
        send_sql(
            controller,
            f"DO $$ BEGIN PERFORM pg_advisory_lock({RACE_BARRIER}); END $$; SELECT 'barrier held';",
        )
        expect_progress(controller, "barrier held")
        try:
            yield
        finally:
            send_sql(controller, f"SELECT pg_advisory_unlock({RACE_BARRIER});")
            expect_progress(controller, "t")


def revoke_sql(pending, auth):
    return auth + f"SELECT public.sign_out_own_device('session:{pending.session}');"


def revocation_wins(check, owner, pendings):
    pending = Pending(owner)
    pendings.append(pending)
    fixture = pending.fixture
    _, revoker = session_for(pending, 1)
    fixture.run(revoker + "SELECT public.register_own_device_session('revoker','Revoker','linux');")
    snapshot = SNAPSHOT.replace(
        "AND nspname <> 'information_schema'",
        "AND nspname NOT IN ('information_schema','auth') AND relname <> 'user_devices'",
    )
    before = fixture.run(snapshot)[0]
    with ThreadPoolExecutor(max_workers=1) as worker, held_connection(fixture) as connection:
        with hold_race_barrier(fixture):
            # Pause before the real revocation while it owns the same user
            # row that sign_out_own_device locks.
            send_sql(
                connection,
                "BEGIN; SELECT 1 FROM auth.users "
                f"WHERE id='{pending.user}' FOR UPDATE; SELECT 'held';"
                + WAIT_FOR_RACE_BARRIER + revoke_sql(pending, revoker) + "COMMIT;",
            )
            expect_progress(connection, "1")
            expect_progress(connection, "held")
            response = worker.submit(
                pending.finish, auth="SET application_name='finish_waiter';" + pending.auth,
            )
            wait_for_block(fixture, "finish_waiter")
        expect_progress(connection, "t")
        result = response.result(timeout=8)
    check(assert_revocation_winner, fixture, snapshot, before, result)


def assert_revocation_winner(fixture, snapshot, before, result):
    assert result[1] == "PT401" and "device_session_revoked" in result[2], (
        f"revocation wins: finish must refuse with PT401; got {result[1]}"
    )
    assert fixture.run(snapshot)[0] == before, "refused finish changed durable sync rows"
    print("PASS revocation wins, finish refuses PT401, sync tables byte-equal")


def finish_wins(owner, pendings):
    pending = Pending(owner)
    pendings.append(pending)
    fixture = pending.fixture
    _, revoker = session_for(pending, 1)
    fixture.run(revoker + "SELECT public.register_own_device_session('revoker','Revoker','linux');")
    query, values = pending.finish_call()
    with ThreadPoolExecutor(max_workers=1) as worker, held_connection(fixture) as connection:
        with hold_race_barrier(fixture):
            send_sql(connection, LOG_SETTINGS + pending.auth + request_method("POST") + "BEGIN;\n"
                     + bound_query(query, values) + "SELECT 'finished';"
                     + WAIT_FOR_RACE_BARRIER + "COMMIT;")
            expect_progress(connection, f"{SALT}|f|{pending.generation}")
            expect_progress(connection, "finished")
            response = worker.submit(
                fixture.run, "SET application_name='revoke_waiter';" + revoke_sql(pending, revoker),
            )
            wait_for_block(fixture, "revoke_waiter")
        assert response.result(timeout=8)[0] == "t"
    assert pending.active() == (pending.frozen, pending.secret.h_raw.hex())
    assert fixture.run(pending.auth + "SELECT public.is_own_auth_session_live();")[0] == "f"
    print("PASS finish commits before revocation, revocation completes")



def fingerprint_value(fixture):
    result = rpc(fixture, "SET ROLE authenticated;", f"SELECT {FINGERPRINT}", ())
    assert result == ("3", "00000", ""), result
    print("PASS S1 and F applied: authenticated fingerprint returns 3")


def fingerprint_contract(fixture):
    out, _ = fixture.run(
        "SELECT pronargs, pg_get_function_result(oid), prosecdef, "
        "proconfig=ARRAY['search_path=\"\"'], btrim(regexp_replace(prosrc, '[[:space:]]+', ' ', 'g')) = 'SELECT 3;' "
        f"FROM pg_proc WHERE oid='{FINGERPRINT}'::regprocedure;"
        "SELECT string_agg(role.rolname || ':' || acl.privilege_type, ',' ORDER BY role.rolname), "
        "count(*) FILTER (WHERE acl.grantee=0) "
        "FROM pg_proc AS proc CROSS JOIN LATERAL "
        "aclexplode(coalesce(proc.proacl, acldefault('f', proc.proowner))) AS acl "
        "LEFT JOIN pg_roles AS role ON role.oid=acl.grantee "
        f"WHERE proc.oid='{FINGERPRINT}'::regprocedure AND acl.grantee<>proc.proowner;"
        f"SELECT rolname, has_function_privilege(rolname, '{FINGERPRINT}', 'EXECUTE') "
        "FROM pg_roles WHERE rolname IN ('anon','authenticated','service_role') ORDER BY rolname;"
    )
    assert out.splitlines() == [
        "0|integer|f|t|t",
        "authenticated:EXECUTE|0", "anon|f", "authenticated|t", "service_role|f",
    ], out
    print("PASS fingerprint catalog: integer constant, no table access, invoker, empty search_path")

    # PostgreSQL PUBLIC is a pseudo-role. Exercise its permissions through a
    # fresh role with schema usage and no role memberships or function grants.
    fixture.run("CREATE ROLE fingerprint_public_probe; GRANT USAGE ON SCHEMA public TO fingerprint_public_probe;")
    for label, role in (("anon", "anon"), ("PUBLIC", "fingerprint_public_probe"), ("service_role", "service_role")):
        out, state, error = rpc(fixture, f"SET ROLE {role};", f"SELECT {FINGERPRINT}", ())
        assert (out, state) == ("", "42501"), (label, out, state)
        assert "permission denied for function get_sync_reset_finish_format" in error, (label, error)
        print(f"PASS fingerprint execute denied for {label}")


def fingerprint_migration_order(fixture):
    absent = f"SELECT to_regprocedure('{FINGERPRINT}') IS NULL;"
    assert fixture.run(f"SELECT to_regprocedure('{SIGNATURE}') IS NOT NULL;")[0] == "t"
    assert fixture.run(absent)[0] == "t"
    print("PASS S1 applied without F: fingerprint absent")

    migration = (MIGRATIONS / FINISH_MIGRATION).read_text()
    transaction, commit, trailing = migration.rpartition("COMMIT;")
    assert commit and not trailing.strip(), "expected F to end with COMMIT"
    probe = f"SET LOCAL ROLE authenticated; SELECT {FINGERPRINT}; RESET ROLE;"
    assert fixture.run(transaction + probe + "ROLLBACK;")[0] == "3"
    assert fixture.run(absent)[0] == "t"
    print("PASS full F transaction explicitly rolled back: fingerprint absent")

    # Fail after the probe proves the fingerprint was created. ON_ERROR_STOP
    # closes this session, rolling back the aborted F transaction.
    out, error = fixture.run(transaction + probe + "SELECT 1 / 0;" + commit + trailing, 3)
    assert out == "3" and "22012: division by zero" in error, (out, error)
    assert fixture.run(absent)[0] == "t"
    print("PASS full F transaction failed after fingerprint creation: fingerprint absent")

    fixture.run(migration)
    result = fixture.run(f"SET ROLE authenticated; SELECT {FINGERPRINT};")
    assert result == ("3", ""), result
    print("PASS F reapplied after rollback and failure: authenticated fingerprint returns 3")


def write_policies(fixture):
    return fixture.run(
        "SELECT to_jsonb(policy) FROM pg_policies AS policy WHERE schemaname='public' "
        "AND tablename IN ('sync_agent_runs','user_ssh_authority') "
        "AND cmd IN ('INSERT','UPDATE') ORDER BY tablename,policyname;"
    )[0]


def post_commit_rollback(fixture, shipped_policies):
    assert FINISH_ROLLBACK.is_file(), "committed F rollback file exists"
    assert fixture.run(f"SET ROLE authenticated; SELECT {FINGERPRINT};")[0] == "3"
    assert write_policies(fixture) != shipped_policies
    fixture.run(FINISH_ROLLBACK.read_text())

    assert fixture.run(f"SELECT to_regprocedure('{FINGERPRINT}') IS NULL;")[0] == "t"
    shipped = (MIGRATIONS / BASE_MIGRATION).read_bytes()
    definition = shipped.split(f"CREATE FUNCTION {FINISH}(".encode(), 1)[1]
    body = definition.split(b"AS $$", 1)[1].split(b"$$;", 1)[0]
    actual = fixture.run(
        "SELECT encode(convert_to(prosrc,'UTF8'),'hex') FROM pg_proc "
        f"WHERE oid='{SIGNATURE}'::regprocedure;"
    )[0]
    assert bytes.fromhex(actual) == body, "rollback initializer prosrc differs from shipped S1"
    catalog_contract(fixture)
    assert fixture.run(
        "SELECT NOT EXISTS(SELECT 1 FROM pg_trigger WHERE "
        "tgrelid='public.user_sync_profiles'::regclass AND "
        "tgname='clear_sync_ciphertext_epoch_on_tombstone_insert');"
    )[0] == "t"
    assert write_policies(fixture) == shipped_policies
    _, _, auth = OwnerFixture(fixture).seed(initialize=False)
    result = rpc(fixture, auth, f"SELECT * FROM {FINISH}($1,$2,$3)",
                 (SEED_SALT, SEED_VERIFIER, NONCE))
    assert result == (f"{SEED_SALT}|f|0", "00000", ""), result
    print("PASS committed rollback removes fingerprint and trigger, restores exact S1 and shipped agent-run policies, preserves shipped SSH policies, and runs legacy setup")

    for filename in (RUN_POLICIES, FINISH_MIGRATION):
        fixture.run((MIGRATIONS / filename).read_text())
    assert fixture.run(f"SET ROLE authenticated; SELECT {FINGERPRINT};")[0] == "3"
    print("PASS reapplying agent-run policies and F after committed rollback returns 3")


def catalog_contract(fixture):
    current = current_identity_contract(fixture)
    signature = CURRENT_SIGNATURE if current else SIGNATURE
    required = "p_expected_owner uuid, p_expected_generation bigint, " if current else ""
    out, _ = fixture.run(
        "SELECT pg_get_function_arguments(oid), pg_get_function_result(oid), "
        "prosecdef, provolatile, proconfig=ARRAY['search_path=\"\"'] "
        f"FROM pg_proc WHERE oid='{signature}'::regprocedure;"
        "SELECT string_agg(role.rolname || ':' || acl.privilege_type, ',' ORDER BY role.rolname), "
        "count(*) FILTER (WHERE acl.grantee=0) "
        "FROM pg_proc AS proc CROSS JOIN LATERAL aclexplode(proc.proacl) AS acl "
        "LEFT JOIN pg_roles AS role ON role.oid=acl.grantee "
        f"WHERE proc.oid='{signature}'::regprocedure AND acl.grantee<>proc.proowner;"
        f"SELECT rolname, has_function_privilege(rolname, '{signature}', 'EXECUTE') "
        "FROM pg_roles WHERE rolname IN ('anon','authenticated','service_role') ORDER BY rolname;"
    )
    assert out.splitlines() == [
        required + "p_encryption_salt text, p_verifier_ciphertext text, p_verifier_nonce text, "
        "p_reset_nonce text DEFAULT NULL::text, p_reset_generation bigint DEFAULT NULL::bigint, "
        "p_rebind_verifier_hash text DEFAULT NULL::text|"
        "TABLE(encryption_salt text, is_deleted boolean, reset_generation bigint)|t|v|t",
        "authenticated:EXECUTE|0", "anon|f", "authenticated|t", "service_role|f",
    ], out
    print("PASS signature and grants: authenticated only, SECURITY DEFINER, empty search_path")


def sentinels(fixture, pendings):
    server = fixture.root / "server.log"
    log = server.read_bytes()
    call = (f"{CURRENT_FINISH}({CURRENT_BIND})" if current_identity_contract(fixture)
            else f"{FINISH}({LEGACY_BIND})")
    assert call.encode() in log
    encoded_canaries = set()
    raw_canaries = {WRONG_CAP_RAW}
    hashes = set()
    for pending in pendings:
        raw_canaries.update((pending.cap_raw, pending.secret.raw))
        encoded_canaries.update(pending.canaries)
        hashes.add(pending.secret.h_raw)
    # The one intentionally durable representation of H is the verifier_hash
    # bytea. Exclude that field when scanning the rest of the logical state.
    rows, _ = fixture.run(SNAPSHOT.replace(
        "to_jsonb(t)", "(to_jsonb(t) - CASE WHEN %L = "
        "''public.sync_rebind_verifiers'' THEN ''verifier_hash'' ELSE '''' END)"
    ).replace("nspname || '.' || relname, nspname, relname",
              "nspname || '.' || relname, nspname || '.' || relname, nspname, relname"))
    assert not any(needle in rows.encode() for needle in encoded_canaries), "sentinel in table rows"
    fixture.run("CHECKPOINT;")
    for path in fixture.root.rglob("*"):
        if path.is_file():
            needles = encoded_canaries | raw_canaries
            if not path.is_relative_to(fixture.data):
                needles |= hashes
            contents = path.read_bytes()
            assert not any(needle in contents for needle in needles), (
                "sentinel in PostgreSQL data or fixture output"
            )
    # Separate, non-secret value proves the server instrumentation catches a
    # bind if parameter logging is enabled, while the normal calls above use 0.
    offset = server.stat().st_size
    fixture.run(LOG_SETTINGS + "SET log_parameter_max_length=-1;\n" + bound_query(
        "SELECT $1::text IS NOT NULL", ("slice-f-bind-logging-positive-control",)
    ))
    assert b"DETAIL:  parameters: $1 = 'slice-f-bind-logging-positive-control'" in server.read_bytes()[offset:]
    print("PASS sentinels: proof/capability and wire H absent from logs, rows and fixture files; "
          "positive bind logging control observed")


@contextlib.contextmanager
def local_postgres(args, *, exclude=()):
    with contextlib.redirect_stdout(io.StringIO()):
        fixture = PostgresMigrationFixture(args.pg_bin, args.psql, exclude_migrations=exclude).__enter__()
    try:
        yield fixture
    finally:
        try:
            size = sum(path.stat().st_blocks * 512 for path in fixture.data.rglob("*") if path.is_file())
        finally:
            fixture.close()
        assert not fixture.root.exists(), "Postgres fixture cleanup incomplete"
        print(f"Postgres data directory removed, {size / 1_000_000:.1f} MB")


def matrix(args):
    failures = []

    def check(assertion, *arguments, **options):
        try:
            assertion(*arguments, **options)
        except AssertionError as error:
            failures.append(str(error))
            print(f"FAIL {error}")
    for aad_first in (False, True):
        with local_postgres(args) as fixture:
            owner = OwnerFixture(fixture)
            owner.enable_reset_build()
            pendings = []
            if not aad_first:
                fingerprint_value(fixture)
                fingerprint_contract(fixture)
            catalog_contract(fixture)
            settings = ((False, False), (True, False), (True, True)) if not aad_first else ((False, True),)
            for argon, aad in settings:
                rollout(fixture, argon, aad)
                pending = Pending(owner)
                pendings.append(pending)
                label = f"matrix Argon2={argon} AAD={aad}"
                if not argon and not aad:
                    flip = Pending(owner)
                    pendings.append(flip)
                    check(revoked, flip)
                    non_post(check, owner, pendings)
                    check(refusals, flip)
                result = pending.finish()
                check(pending.assert_frozen, label, result)
                if result[1] == "00000":
                    check(retry_after_lost_reply, pending)
            if not aad_first:
                check(flip.assert_frozen, "wipe off/off then finish on/on", flip.finish())
            sentinels(fixture, pendings)
    later = tuple(path.name for path in MIGRATIONS.glob("*.sql")
                  if path.name > RESET_BUILD_GATE_MIGRATION)
    with local_postgres(args, exclude=(RUN_POLICIES, *later)) as fixture:
        owner = OwnerFixture(fixture)
        owner.enable_reset_build()
        pendings = []
        # Historical v2 source parity and consumed-guard response are tied to
        # the build-gate stage, which still grants access to that signature.
        parity_pending = Pending(owner)
        pendings.append(parity_pending)
        _, _, initialized_auth = owner.seed()
        _, _, fresh_auth = owner.seed(initialize=False)
        legacy_parity(fixture, parity_pending, initialized_auth, fresh_auth)
        parity_pending.assert_frozen("historical exact finish", parity_pending.finish())
        check(retry_after_lost_reply, parity_pending)
        no_profile_epoch(check, owner, pendings)
        missing_tombstone(check, owner, pendings)
        revocation_wins(check, owner, pendings)
        check(finish_wins, owner, pendings)
        ssh_policy_cases(check, owner, pendings)
        run_policy_cases(check, owner, pendings)
        sentinels(fixture, pendings)
    with local_postgres(args, exclude=(RUN_POLICIES, FINISH_MIGRATION, RESET_ORDER_MIGRATION,
                             RESET_BUILD_GATE_MIGRATION, *later)) as fixture:
        shipped_policies = write_policies(fixture)
        assert len(shipped_policies.splitlines()) == 4
        fixture.run((MIGRATIONS / RUN_POLICIES).read_text())
        fingerprint_migration_order(fixture)
        assert write_policies(fixture).splitlines()[-2:] == shipped_policies.splitlines()[-2:], (
            "F changed the shipped SSH authority INSERT/UPDATE policies"
        )
        print("PASS SSH authority INSERT/UPDATE policy rows equal the shipped rows after F")
        check(post_commit_rollback, fixture, shipped_policies)
    assert not failures, f"{len(failures)} finish assertions failed"


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--pg-bin", required=True)
    parser.add_argument("--psql", default=os.environ.get("UNBOUND_PSQL") or shutil.which("psql"))
    args = parser.parse_args()
    if not args.pg_bin or not args.psql:
        parser.error("PG16 server and client paths are required")
    matrix(args)


if __name__ == "__main__":
    main()
