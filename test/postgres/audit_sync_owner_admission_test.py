#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Real PostgreSQL owner/session exclusion and publication/cleanup races.

An owned socket-only cluster applies the whole production migration chain.
Platform auth/storage interfaces are shims; locks, routines and transactions
are native PostgreSQL. Local timing never qualifies hosted p95 or throughput.
--before-fix runs the identical assertion excluding the additive fix and later migrations.
"""
import argparse
import concurrent.futures
import json
import queue
from pathlib import Path
import shutil
import subprocess
import threading
import time

from postgres_migration_fixture import IDENTITY_RPC, PostgresMigrationFixture, current_identity_contract

SERVICE = "SET request.jwt.claim.role='service_role'; SET ROLE service_role;"
MIGRATION = "20261001130000_audit_sync_owner_admission.sql"
INITIALIZE = "SELECT * FROM public.initialize_own_sync_encryption('AAAAAAAAAAAAAAAAAAAAAA==','AAAAAAAAAAAAAAAAAAAAAA==','AAAAAAAAAAAAAAAA');"
AUTHORIZE = "SELECT public.authorize_own_sync_blob_upload(0);"


class HeldTransaction:
    def __init__(self, fixture, sql, prefix=""):
        self.process = subprocess.Popen(fixture.args, stdin=subprocess.PIPE,
                                        stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                        text=True, bufsize=1)
        self.lines = queue.Queue()
        threading.Thread(target=self._read, daemon=True).start()
        self.process.stdin.write(prefix + "BEGIN;" + sql + "SELECT 'HELD';\n")
        self.process.stdin.flush()
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            try:
                if self.lines.get(timeout=0.1) == "HELD":
                    return
            except queue.Empty:
                if self.process.poll() is not None:
                    raise AssertionError(self.process.stderr.read())
        self.close()
        raise AssertionError("held owning boundary not observed")

    def _read(self):
        for line in self.process.stdout:
            self.lines.put(line.strip())

    def commit(self):
        self.process.stdin.write("COMMIT;\n")
        self.process.stdin.close()
        self.process.wait(timeout=5)
        assert self.process.returncode == 0, self.process.stderr.read()

    def close(self):
        if self.process.poll() is None:
            self.process.stdin.close()
            self.process.wait(timeout=3)


class OwnerFixture:
    def __init__(self, fixture):
        self.fixture = fixture
        self.index = 10000
        self.reset_header = ""

    def enable_reset_build(self):
        # Historical migration-prefix cases have no build lock.
        if self.run("SELECT to_regclass('private.sync_reset_build_config') IS NOT NULL;")[0] == "t":
            self.run("UPDATE private.sync_reset_build_config SET minimum_build=638 WHERE singleton;")
            self.reset_header = """SET request.headers='{"x-unbound-app-build":"638"}';"""

    def run(self, sql, expected=0):
        return self.fixture.run(sql, expected)

    def initialize_sql(self, user):
        if not current_identity_contract(self.fixture):
            # Migration-prefix tests intentionally run against the original API.
            return INITIALIZE
        return (f"SELECT * FROM public.{IDENTITY_RPC}('{user}',0,"
                "'AAAAAAAAAAAAAAAAAAAAAA==','AAAAAAAAAAAAAAAAAAAAAA==','AAAAAAAAAAAAAAAA');")

    def seed(self, initialize=True):
        self.index += 1
        user = f"11111111-1111-4111-8111-{self.index:012d}"
        session = f"aaaaaaaa-aaaa-4aaa-8aaa-{self.index:012d}"
        self.run(f"""INSERT INTO auth.users(id) VALUES('{user}');
          INSERT INTO auth.sessions(id,user_id) VALUES('{session}','{user}');
          INSERT INTO public.user_subscriptions(user_id,revenuecat_app_user_id,
            plan_id,is_pro,status,subscription_started_at,subscription_expires_at,
            auto_renew_enabled,current_store,billing_source,billing_verified_at,
            revenuecat_product_id,revenuecat_entitlement_id,revenuecat_environment,
            revenuecat_observed_at_ms)
          VALUES('{user}','{user}','pro_monthly',true,'active',now()-interval '1 day',
            now()+interval '30 days',true,'play_store','revenuecat',now(),
            'pro_subscription:monthly-plan','UnboundChat Pro','production',1);""")
        claims = json.dumps({"sub": user, "role": "authenticated", "session_id": session})
        auth = (f"SET request.jwt.claim.sub='{user}';SET request.jwt.claim.role='authenticated';"
                f"SET request.jwt.claims='{claims}';SET ROLE authenticated;")
        if initialize:
            self.run(auth + self.initialize_sql(user))
        return user, session, auth + self.reset_header

    def busy(self, auth, sql):
        started = time.monotonic()
        out, error = self.run(auth + "SET statement_timeout='2s';" + sql, 3)
        assert "55P03" in error and "57014" not in error, (out, error)
        assert time.monotonic() - started < 2, "busy admission waited for timeout"

    def capability(self, user, auth, suffix="candidate"):
        key = f"{user}/.sync-generation/0/00000000-0000-4000-8000-000000000001/workspace/{suffix}/1.blob"
        logical = f"{user}/workspace/{suffix}/1.blob"
        self.run(auth + f"SELECT public.reserve_own_sync_blob_upload('{key}','{logical}',0);"
                 f"SELECT public.finalize_own_sync_blob_upload('{key}',0);")
        return key

    def publication(self, user, key, sync_id="candidate"):
        return ("INSERT INTO public.sync_workspace_files(user_id,sync_id,blob_path,encrypted_data,nonce)"
                f"VALUES('{user}','{sync_id}','{key}','opaque','opaque');")

    def due(self, user, key):
        self.run(f"UPDATE public.sync_blob_upload_reservations SET put_horizon=now()-interval '1 second' WHERE user_id='{user}' AND storage_key='{key}';"
                 f"UPDATE public.sync_blob_cleanup_jobs SET next_attempt=now()-interval '1 second' WHERE user_id='{user}' AND storage_key='{key}';")


def unrelated_owners(owner):
    _, _, auth = owner.seed()
    others = [owner.seed()[2] for _ in range(16)]
    held = HeldTransaction(owner.fixture, AUTHORIZE, auth)
    try:
        def attempt(other):
            started = time.monotonic()
            out, _ = owner.run(other + AUTHORIZE)
            assert out == "0", out
            return (time.monotonic() - started) * 1000
        with concurrent.futures.ThreadPoolExecutor(max_workers=4) as executor:
            elapsed = list(executor.map(attempt, others))
        owner.busy(auth, AUTHORIZE)
        print("PASS16 unrelated paid owners authorize while original admitted transaction remains held; same owner refuses55P03")
        print("Local connection+RPC elapsed milliseconds, NOT hosted p95:", json.dumps({"min": min(elapsed), "max": max(elapsed)}))
    finally:
        held.close()


def binding_and_initialization(owner):
    # The binding is absent; the first insert's unique-key ownership must cover
    # the whole read->write scope even though another session cannot see it.
    user, session, auth = owner.seed()
    owner.run(f"DELETE FROM public.sync_session_reset_generations WHERE user_id='{user}';")
    held = HeldTransaction(owner.fixture, AUTHORIZE, auth)
    try:
        owner.busy(auth, owner.initialize_sql(user))
        owner.busy(auth, AUTHORIZE)
        held.commit()
        assert owner.run(auth + AUTHORIZE)[0] == "0"
        assert owner.run(f"SELECT count(*) FROM public.sync_session_reset_generations WHERE session_id='{session}'")[0] == "1"
    finally:
        held.close()
    user, _, auth = owner.seed(initialize=False)
    held = HeldTransaction(owner.fixture, owner.initialize_sql(user), auth)
    try:
        owner.busy(auth, AUTHORIZE)
        held.commit()
        assert owner.run(auth + AUTHORIZE)[0] == "0"
    finally:
        held.close()
    print("PASS initialization/binding absence both orders preserve unique binding and final current-generation authorization")


def wipe(owner):
    for reverse in [False, True]:
        _, _, auth = owner.seed()
        held = HeldTransaction(owner.fixture, "SELECT public.wipe_own_sync_data(NULL);" if reverse else AUTHORIZE, auth)
        try:
            owner.busy(auth, AUTHORIZE if reverse else "SELECT public.wipe_own_sync_data(NULL);")
            held.commit()
            if reverse:
                _, error = owner.run(auth + AUTHORIZE, 3)
                assert "PT409" in error, error
            else:
                owner.run(auth + "SELECT public.wipe_own_sync_data(NULL);")
        finally:
            held.close()
    print("PASS wipe/authorization both orders: busy before commit, retired generation refused after wipe")


def publication_claim(owner, service=False):
    for reverse in [False, True]:
        user, _, auth = owner.seed()
        key = owner.capability(user, auth)
        owner.due(user, key)
        publish = owner.publication(user, key)
        claim = f"SELECT count(*) FROM public.claim_sync_blob_cleanup_jobs(100) WHERE user_id='{user}';" if service else f"SELECT public.claim_own_sync_blob_deletion(ARRAY['{key}']);"
        held = HeldTransaction(owner.fixture, claim if reverse else publish, SERVICE if reverse and service else auth)
        try:
            if reverse:
                owner.busy(auth, publish)
            elif service:
                # The privileged worker records busy retry; it must never claim
                # this transaction's not-yet-visible accepted publication.
                assert owner.run(SERVICE + claim)[0] == "0"
            else:
                owner.busy(auth, claim)
            held.commit()
            if reverse:
                _, error = owner.run(auth + publish, 3)
                assert "PT409" in error and "sync_blob_key_retired" in error, error
                assert owner.run(f"SELECT count(*) FROM public.sync_workspace_files WHERE user_id='{user}'")[0] == "0"
            else:
                owner.due(user, key)
                if service:
                    assert owner.run(SERVICE + claim)[0] == "0"
                else:
                    result = json.loads(owner.run(auth + claim)[0])
                    assert result["keys"] == [] and result["pending"] == 0, result
                assert owner.run(f"SELECT count(*) FROM public.sync_blob_upload_reservations WHERE user_id='{user}' AND claimed_at IS NULL AND published_at IS NOT NULL")[0] == "1"
        finally:
            held.close()
    print("PASS publication versus", "privileged GC" if service else "client permanent claim", "both orders: current/history protection and stale publication refusal")


def direct_profile_transition(owner):
    for reverse in [False, True]:
        user, _, auth = owner.seed()
        tombstone = ("UPDATE public.user_sync_profiles SET encryption_salt='DELETED',"
                     f"is_deleted=true,sync_version=0 WHERE id='{user}';")
        held = HeldTransaction(owner.fixture, tombstone if reverse else AUTHORIZE, auth)
        try:
            owner.busy(auth, AUTHORIZE if reverse else tombstone)
            held.commit()
            if reverse:
                _, error = owner.run(auth + AUTHORIZE, 3)
                assert "PT409" in error, error
                assert owner.run(f"SELECT reset_generation FROM public.user_sync_profiles WHERE id='{user}'")[0] == "1"
            else:
                owner.run(auth + tombstone)
        finally:
            held.close()
    print("PASS direct legacy profile tombstone/authorization both orders, generation retired only at committed boundary")


def crypto_transition(owner):
    # Only the synthetic fixture enables the rollout and advances its quiet
    # window. No hosted rollout is changed; real begin/completion gates run.
    participants = [owner.seed(), owner.seed()]
    for _, _, auth in participants:
        assert owner.run(auth + "SELECT public.bootstrap_sync_ciphertext_session();")[0] == "t"
    owner.run("UPDATE public.sync_encryption_rollout_config SET argon2id_sync_writes_enabled=true;"
              "UPDATE public.sync_encryption_rollout_config SET argon2id_sync_writes_enabled_at=now()-interval '21 minutes';")
    begin = "SELECT public.begin_argon2id_sync_ciphertext_migration();"
    bootstrap = "SELECT public.bootstrap_sync_ciphertext_session();"
    for reverse, (user, _, auth) in zip([False, True], participants):
        # An unmigrated v1 epoch intentionally cannot authorize writes after
        # rollout. Bootstrap is its real capability/binding participant.
        held = HeldTransaction(owner.fixture, begin if reverse else bootstrap, auth)
        try:
            owner.busy(auth, bootstrap if reverse else begin)
            held.commit()
            if not reverse:
                begun = json.loads(owner.run(auth + begin)[0])
                assert begun["status"] == "migrate", begun
            assert owner.run(f"SELECT migration_state FROM public.sync_account_ciphertext_epochs WHERE user_id='{user}'")[0] == "migrating"
            complete = ("SELECT public.complete_argon2id_sync_ciphertext_migration("
                        "'v2:AAAAAAAAAAAAAAAAAAAAAA==','AAAAAAAAAAAAAAAA',"
                        f"(SELECT updated_at FROM public.user_sync_profiles WHERE id='{user}'),"
                        "NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,0);")
            held_complete = HeldTransaction(owner.fixture, complete, auth)
            try:
                owner.busy(auth, bootstrap)
                held_complete.commit()
                assert owner.run(f"SELECT ciphertext_version||':'||migration_state FROM public.sync_account_ciphertext_epochs WHERE user_id='{user}'")[0] == "2:stable"
                assert owner.run(auth + AUTHORIZE)[0] == "0"
            finally:
                held_complete.close()
        finally:
            held.close()
    print("PASS actual ciphertext begin and completion/authorization admission, original ciphertext gates and final stable epoch")


def retirement(owner):
    for reverse in [False, True]:
        user, _, auth = owner.seed()
        key = owner.capability(user, auth)
        retire = f"DELETE FROM auth.sessions WHERE user_id='{user}'; DELETE FROM auth.users WHERE id='{user}';"
        held = HeldTransaction(owner.fixture, retire if reverse else AUTHORIZE, "" if reverse else auth)
        try:
            owner.busy(auth if reverse else "", AUTHORIZE if reverse else retire)
            held.commit()
            if reverse:
                _, error = owner.run(auth + AUTHORIZE, 3)
                assert "42501" in error or "PT409" in error, error
            else:
                owner.run(retire)
            for table in ["sync_blob_cleanup_jobs", "sync_blob_upload_reservations"]:
                assert owner.run(f"SELECT count(*) FROM public.{table} WHERE user_id='{user}' AND storage_key='{key}'")[0] == "1"
        finally:
            held.close()
    print("PASS auth retirement/authorization both orders and permanent unknown issued-PUT obligations survive retirement")


def purge(owner):
    for reverse in [False, True]:
        user, _, auth = owner.seed()
        key = owner.capability(user, auth)
        operation = owner.run(SERVICE + f"SELECT operation_id FROM public.begin_account_deletion('{user}',md5('{user}')||md5('{user}'),'self','{user}','required','https://relay.fixture.test','fixture');")[0]
        lease = 'dddddddd-dddd-4ddd-8ddd-dddddddddddd'
        owner.run(SERVICE + f"SELECT operation_id FROM public.acquire_account_deletion_lease('{operation}','{lease}');")
        for old, new in [('quiescing','external_storage'), ('external_storage','revenuecat'), ('revenuecat','relational')]:
            owner.run(SERVICE + f"SELECT operation_id FROM public.checkpoint_account_deletion('{operation}','{lease}','{old}','{new}','{{}}');")
        # External stage inputs are synthetic: this proves only relational
        # ownership, not physical Storage/RevenueCat/Hermes completion.
        delete = f"SELECT public.delete_account_relational_data('{operation}','{lease}');"
        owner.due(user, key)
        cleanup = f"SELECT count(*) FROM public.claim_sync_blob_cleanup_jobs(100) WHERE user_id='{user}';"
        held = HeldTransaction(owner.fixture, delete if reverse else cleanup, SERVICE)
        try:
            if reverse:
                assert owner.run(SERVICE + cleanup)[0] == "0"
            else:
                owner.busy(SERVICE, delete)
            held.commit()
            if not reverse:
                assert json.loads(owner.run(SERVICE + delete)[0])["complete"] is True
            residuals = json.loads(owner.run(SERVICE + f"SELECT public.account_deletion_relational_residuals('{operation}');")[0])
            assert all(value == 0 for value in residuals.values()), residuals
            assert owner.run(f"SELECT count(*) FROM public.sync_blob_upload_reservations WHERE user_id='{user}' AND storage_key='{key}'")[0] == "1"
        finally:
            held.close()
    print("PASS actual privileged leased relational purge/service GC both orders, residuals empty and issued-PUT debt retained")


def helper_access_and_session_uniqueness(owner):
    for role in ['anon', 'authenticated', 'service_role']:
        for routine in ['private.try_sync_owner_admission(uuid[],uuid[])', 'private.guard_sync_binding_admission()']:
            assert owner.run(f"SELECT has_function_privilege('{role}','{routine}','EXECUTE');")[0] == "f"
    first, session, _ = owner.seed()
    second, _, _ = owner.seed()
    held = HeldTransaction(owner.fixture, f"DELETE FROM public.sync_session_reset_generations WHERE user_id='{first}';"
                           f"INSERT INTO public.sync_session_reset_generations(user_id,session_id,reset_generation) VALUES('{first}','{session}',0);")
    try:
        owner.busy("", f"INSERT INTO public.sync_session_reset_generations(user_id,session_id,reset_generation) VALUES('{second}','{session}',0);")
        held.commit()
        _, error = owner.run(f"INSERT INTO public.sync_session_reset_generations(user_id,session_id,reset_generation) VALUES('{second}','{session}',0);", 3)
        assert "23505" in error, error
        assert owner.run(f"SELECT user_id FROM public.sync_session_reset_generations WHERE session_id='{session}';")[0] == first
    finally:
        held.close()
    print("PASS private helper ACLs deny all API roles; held cross-owner session uniqueness is nonblocking and cannot steal binding")



def first_sync_write_sequences(owner):
    user, _, auth = owner.seed()
    task = ("INSERT INTO public.sync_tasks(user_id,sync_id,conversation_sync_id,"
            "encrypted_data,nonce,base_revision) "
            f"VALUES('{user}','first-task','absent-conversation','opaque','nonce',-1);")
    # Correct independent rows from one account still contend on admission.
    held = HeldTransaction(owner.fixture,
        f"INSERT INTO public.sync_folders(user_id,sync_id,encrypted_data,nonce) "
        f"VALUES('{user}','held-folder','opaque','nonce');", auth)
    try:
        owner.busy(auth, task)
        held.commit()
    finally:
        held.close()
    owner.run(auth + task)
    assert owner.run(f"SELECT count(*) FROM public.sync_tasks WHERE user_id='{user}';")[0] == '1'
    # Routing text is not a relational FK, and no epoch is required in the
    # supported legacy-format state. Do not attribute empty tables to either.
    assert owner.run(f"SELECT count(*) FROM public.sync_account_ciphertext_epochs WHERE user_id='{user}';")[0] == '0'
    for table, parent in [('sync_tool_data', 'conversation_sync_id'),
                          ('sync_agent_memories', 'conversation_sync_id'),
                          ('sync_attachments', 'message_sync_id')]:
        ciphertext = 'encrypted_metadata' if table == 'sync_attachments' else 'encrypted_data'
        _, error = owner.run(auth + f"INSERT INTO public.{table}"
            f"(user_id,sync_id,{parent},{ciphertext},nonce) "
            f"VALUES('{user}','missing-parent','absent-parent','opaque','nonce');", 3)
        assert '23503' in error, (table, error)
    print('PASS paid-account child-before-parent23503 for tool data, memories and attachments')
    owner.run(auth + f"INSERT INTO public.sync_conversations(user_id,sync_id,encrypted_data,nonce) VALUES('{user}','admitted-parent','opaque','nonce');")
    owner.run(auth + f"INSERT INTO public.sync_messages(user_id,sync_id,conversation_sync_id,encrypted_data,nonce) VALUES('{user}','admitted-parent','admitted-parent','opaque','nonce');")
    owner.run(f"UPDATE public.user_subscriptions SET is_pro=false,plan_id='free',"
              f"status='none',subscription_expires_at=NULL,billing_source=NULL,"
              f"billing_verified_at=NULL WHERE user_id='{user}';")
    for table, extra in [('sync_tasks', ''), ('sync_tool_data', ',conversation_sync_id'),
                         ('sync_agent_memories', ''), ('sync_attachments', ',message_sync_id'),
                         ('sync_folders', '')]:
        ciphertext = 'encrypted_metadata' if table == 'sync_attachments' else 'encrypted_data'
        extra_value = ",'admitted-parent'" if extra else ''
        _, error = owner.run(auth + f"INSERT INTO public.{table}"
            f"(user_id,sync_id,{ciphertext},nonce{extra}) "
            f"VALUES('{user}','free-refusal','opaque','nonce'{extra_value});", 3)
        assert '42501' in error, (table, error)
    print('PASS first-sync same-owner write55P03 retries after commit; absent routing parent and epoch accepted; free-account writes42501 in all five zero-row tables')

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--pg-bin", required=True)
    parser.add_argument("--psql", default=shutil.which("psql"))
    parser.add_argument("--keep", action="store_true")
    parser.add_argument("--before-fix", action="store_true")
    args = parser.parse_args()
    if not args.psql:
        parser.error("psql is required (set --psql or PATH)")
    # Later replacements must not repair the historical before-fix control.
    excluded = [MIGRATION] + [
        path.name for path in (Path(__file__).resolve().parents[2]
                              / "supabase/migrations").glob("*.sql")
        if path.name > MIGRATION] if args.before_fix else []
    with PostgresMigrationFixture(args.pg_bin, args.psql, args.keep,
                                  exclude_migrations=excluded) as fixture:
        owner = OwnerFixture(fixture)
        owner.enable_reset_build()
        first_sync_write_sequences(owner)
        unrelated_owners(owner)
        binding_and_initialization(owner)
        wipe(owner)
        publication_claim(owner)
        publication_claim(owner, service=True)
        direct_profile_transition(owner)
        retirement(owner)
        purge(owner)
        helper_access_and_session_uniqueness(owner)
        # Keep these full-chain lifecycle and cross-account wipe proofs in the
        # existing CI PostgreSQL entrypoint, before irreversible activation.
        from promo_grace_wipe_isolation_test import promo, wipe as isolated_wipe
        promo(owner)
        isolated_wipe(owner)
        from sweep_chunk4_regression_test import run_regressions
        assert not run_regressions(owner), "sweep chunk4 regression failed"
        # Activation is deliberately irreversible. Seed all legacy-format
        # participant cases first rather than weakening the rollout guard.
        crypto_transition(owner)


if __name__ == "__main__":
    main()
