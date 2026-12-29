#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Actual local GoTrue sessions -> PostgREST -> full-chain SSH deletion fence.

No SET ROLE/claims, manual Auth rows, issuer substitutes or fake deletion-saga
completion are used for these authenticated assertions. Original SQL fixture
cases remain separate. A synthetic local session is not a physical device.
"""
import argparse
import base64
import hashlib
import json
import shutil
import uuid
from pathlib import Path

from supabase_auth_migration_fixture import (
    FixtureFailure, SupabaseAuthMigrationFixture, _require,
)


def expect(response, statuses, code=None):
    status, value = response
    _require(status in statuses, "unexpected_http_status_" + str(status))
    if code is not None:
        _require(isinstance(value, dict) and value.get("code") == code,
                 "unexpected_postgrest_error_code")
    return value


def claims(token):
    # Read server-issued identity only; real /user and successful SQL admission
    # independently verify it. This decoder is never an Auth token producer.
    parts = token.split(".")
    _require(len(parts) == 3, "malformed_gotrue_token")
    try:
        payload = json.loads(base64.urlsafe_b64decode(parts[1] + "=" * (-len(parts[1]) % 4)))
        uuid.UUID(payload["sub"])
        uuid.UUID(payload["session_id"])
    except (ValueError, KeyError, TypeError):
        raise FixtureFailure("missing_gotrue_session_identity") from None
    _require(payload.get("role") == "authenticated", "unexpected_gotrue_role")
    return payload


def create_account(fixture, service):
    email = "owned-cloud006-" + uuid.uuid4().hex + "@example.invalid"
    user = expect(fixture.request("auth", "POST", "/admin/users", service,
                  {"email": email, "password": fixture.secrets["USER_PASSWORD"],
                   "email_confirm": True}), {200, 201})
    identifier = str(uuid.UUID(user["id"]))
    return identifier, email


def login(fixture, email):
    result = expect(fixture.request("auth", "POST", "/token?grant_type=password", body={
        "email": email, "password": fixture.secrets["USER_PASSWORD"]}), {200})
    token = result["access_token"]
    return token, claims(token)


def live(fixture, token, identifier):
    user = expect(fixture.request("auth", "GET", "/user", token), {200})
    _require(user.get("id") == identifier, "foreign_gotrue_user_response")
    valid = expect(fixture.request("rest", "POST", "/rpc/is_own_auth_session_live", token,
                                  {}), {200})
    _require(valid is True, "captured_real_auth_session_not_live")


def authority_digest(fixture, identifier):
    result, _ = fixture.run(
        "SELECT row_to_json(a)::text FROM public.user_ssh_authority a "
        f"WHERE user_id='{identifier}';")
    return hashlib.sha256(result.encode()).hexdigest()


def receipt_digest(fixture, identifier):
    result, _ = fixture.run(
        "SELECT row_to_json(r)::text FROM public.account_deletion_receipts r "
        f"WHERE user_id='{identifier}';")
    _require(bool(result), "deletion_receipt_missing")
    return hashlib.sha256(result.encode()).hexdigest()


def run_drill(fixture):
    service = fixture._service_token()
    accounts = []
    primary_error = None
    try:
        identifier, email = create_account(fixture, service)
        accounts.append(identifier)
        first, first_claims = login(fixture, email)
        second, second_claims = login(fixture, email)
        _require(first_claims["sub"] == second_claims["sub"] == identifier,
                 "real_session_account_mismatch")
        _require(first_claims["session_id"] != second_claims["session_id"],
                 "password_logins_reused_session")
        sessions = (first_claims["session_id"], second_claims["session_id"])
        for token, device in ((first, "owned-original-install"), (second, "owned-second-install")):
            live(fixture, token, identifier)
            expect(fixture.request("rest", "POST", "/rpc/register_own_device_session", token,
                   {"p_device_id": device, "p_device_name": "Synthetic local Auth drill",
                    "p_platform": "unknown"}), {200, 204})
        actual, _ = fixture.run(
            "SELECT count(*) FROM auth.sessions "
            f"WHERE user_id='{identifier}' AND id IN ('{sessions[0]}','{sessions[1]}');"
            "SELECT count(*) FROM public.user_devices "
            f"WHERE user_id='{identifier}' AND is_active AND "
            f"(('{sessions[0]}'::uuid=ANY(auth_session_ids) AND device_id='owned-original-install') OR "
            f"('{sessions[1]}'::uuid=ANY(auth_session_ids) AND device_id='owned-second-install'));" )
        _require(actual == "2\n2", "actual_gotrue_session_device_binding_mismatch")
        row = {"user_id": identifier, "reset_generation": 0, "revision": 1,
               "ciphertext": "opaque-synthetic-ciphertext", "nonce": "synthetic-nonce"}
        inserted = expect(fixture.request("rest", "POST", "/user_ssh_authority", first, row), {201})
        _require(len(inserted) == 1 and inserted[0]["revision"] == 1,
                 "real_owner_initial_insert_not_admitted")
        route = "/user_ssh_authority?user_id=eq." + identifier
        updated = expect(fixture.request("rest", "PATCH", route, first,
                                        {"revision": 2, "ciphertext": "opaque-current"}), {200})
        _require(len(updated) == 1 and updated[0]["revision"] == 2,
                 "real_owner_initial_update_not_admitted")
        before = authority_digest(fixture, identifier)
        print("PASS real two password-issued sessions, exact device bindings and owner INSERT/UPDATE")

        # A genuinely foreign account and a revoked original token are controls,
        # not malformed manually signed authenticated tokens.
        foreign_id, foreign_email = create_account(fixture, service)
        accounts.append(foreign_id)
        foreign, foreign_claims = login(fixture, foreign_email)
        _require(foreign_claims["sub"] == foreign_id, "foreign_auth_login_mismatch")
        denied = expect(fixture.request("rest", "PATCH", route, foreign,
                                       {"revision": 3, "ciphertext": "foreign"}), {200})
        _require(denied == [] and authority_digest(fixture, identifier) == before,
                 "foreign_owner_mutated_ssh_authority")
        pieces = first.split(".")
        signature = base64.urlsafe_b64decode(pieces[2] + "=" * (-len(pieces[2]) % 4))
        signature = bytes([signature[0] ^ 1]) + signature[1:]
        corrupted = ".".join(pieces[:2]) + "." + base64.urlsafe_b64encode(signature).rstrip(b"=").decode()
        expect(fixture.request("rest", "PATCH", route, corrupted,
                               {"revision": 3, "ciphertext": "bad-signature"}), {401, 403})
        expect(fixture.request("rest", "POST", "/rpc/register_own_device_session", foreign,
                               {"p_device_id": "owned-negative-install", "p_device_name": "Synthetic",
                                "p_platform": "unknown"}), {200, 204})
        revoker, revoker_claims = login(fixture, foreign_email)
        _require(revoker_claims["session_id"] != foreign_claims["session_id"],
                 "revocation_control_reused_original_session")
        expect(fixture.request("rest", "POST", "/rpc/register_own_device_session", revoker,
                               {"p_device_id": "owned-revoker-install", "p_device_name": "Synthetic",
                                "p_platform": "unknown"}), {200, 204})
        revoked = expect(fixture.request("rest", "POST", "/rpc/sign_out_own_device", revoker,
                                        {"p_device_id": "owned-negative-install"}), {200})
        _require(revoked is True, "real_other_session_revocation_not_admitted")
        expect(fixture.request("rest", "PATCH", route, foreign,
                               {"revision": 3, "ciphertext": "revoked"}), {401, 403})
        _require(authority_digest(fixture, identifier) == before,
                 "invalid_or_revoked_token_mutated_authority")
        print("PASS real foreign/revoked sessions and bad signature refuse without authority mutation")

        receipt = expect(fixture.request("rest", "POST", "/rpc/begin_account_deletion", service,
                         {"p_target_user_id": identifier, "p_capability_hash": "a" * 64,
                          "p_caller_kind": "self", "p_actor_user_id": identifier,
                          "p_hermes_policy": "required", "p_target_origin": "https://relay.fixture.test",
                          "p_inventory_baseline_id": "owned-authenticated-cloud006"}), {200})
        _require(len(receipt) == 1 and receipt[0]["status"] == "quiescing"
                 and receipt[0]["hermes_policy"] == "required", "real_quiescing_receipt_not_created")
        operation = str(uuid.UUID(receipt[0]["operation_id"]))
        captured_receipt = receipt_digest(fixture, identifier)
        for token in (first, second):
            live(fixture, token, identifier)
        for token in (first, second, service):
            # PostgREST maps PostgreSQL's 55* prerequisite-state refusals to
            # HTTP500. The exact SQLSTATE and unchanged rows prove the fence.
            expect(fixture.request("rest", "POST", "/user_ssh_authority", token, row), {500}, "55000")
            expect(fixture.request("rest", "PATCH", route, token,
                                   {"revision": 3, "ciphertext": "late"}), {500}, "55000")
            _require(authority_digest(fixture, identifier) == before,
                     "receipt_fence_changed_original_authority")
        _require(receipt_digest(fixture, identifier) == captured_receipt,
                 "receipt_fence_mutated_original_operation")
        print("PASS actual quiescing receipt blocks original owner/session2/service INSERT and UPDATE")

        deleted = expect(fixture.request("rest", "DELETE", route, service), {200})
        _require(len(deleted) == 1 and deleted[0]["revision"] == 2,
                 "privileged_relational_cleanup_not_performed")
        live(fixture, second, identifier)
        actual, _ = fixture.run(f"SELECT count(*) FROM auth.users WHERE id='{identifier}';"
                               f"SELECT count(*) FROM auth.sessions WHERE user_id='{identifier}' "
                               f"AND id IN ('{sessions[0]}','{sessions[1]}');"
                               f"SELECT count(*) FROM public.user_ssh_authority WHERE user_id='{identifier}';")
        _require(actual == "1\n2\n0", "auth_removed_before_second_session_fence")
        expect(fixture.request("rest", "POST", "/user_ssh_authority", second, row), {500}, "55000")
        actual, _ = fixture.run(f"SELECT count(*) FROM public.user_ssh_authority WHERE user_id='{identifier}';"
                               f"SELECT operation_id FROM public.account_deletion_receipts WHERE user_id='{identifier}';")
        _require(actual == "0\n" + operation and receipt_digest(fixture, identifier) == captured_receipt,
                 "second_live_session_recreated_authority_or_changed_receipt")
        # Actual owned fixture cleanup, never advertised as external saga success.
        expect(fixture.request("auth", "DELETE", "/admin/users/" + identifier, service), {200, 204})
        accounts.remove(identifier)
        actual, _ = fixture.run(f"SELECT count(*) FROM auth.sessions WHERE user_id='{identifier}';")
        _require(actual == "0", "actual_auth_cleanup_retained_sessions")
        expect(fixture.request("auth", "GET", "/user", second), {401, 403})
        print("PASS second original live session cannot recreate after real relational DELETE before Auth deletion")
    except BaseException as error:
        primary_error = error
    finally:
        cleanup_errors = []
        for identifier in accounts:
            try:
                expect(fixture.request("auth", "DELETE", "/admin/users/" + identifier, service), {200, 204})
            except BaseException as error:
                cleanup_errors.append(error)
        if primary_error is not None:
            if cleanup_errors:
                raise BaseExceptionGroup("original_drill_and_cleanup_failure",
                                         [primary_error, *cleanup_errors])
            raise primary_error
        if cleanup_errors:
            raise BaseExceptionGroup("owned_auth_cleanup_failure", cleanup_errors)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pg-bin", type=Path, required=True)
    parser.add_argument("--psql", default=shutil.which("psql"))
    parser.add_argument("--prerequisite-manifest", type=Path, required=True)
    # Native logs may contain sensitive diagnostics; never retain them in the
    # value-free delivery directory. Default private fixture cleanup is mandatory.
    args = parser.parse_args()
    _require(args.psql is not None, "psql_missing")
    with SupabaseAuthMigrationFixture(args.pg_bin, args.psql,
                                      args.prerequisite_manifest) as fixture:
        run_drill(fixture)


if __name__ == "__main__":
    main()
