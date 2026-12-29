#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Native Postgres contract for the pending reset status RPC, using synthetic data."""

import argparse
import contextlib
import hashlib
import io
import json
import os
from pathlib import Path
import shutil

from audit_sync_owner_admission_test import OwnerFixture
from postgres_migration_fixture import PostgresMigrationFixture, current_identity_contract
from sync_session_passphrase_rebind_test import (
    NONCE,
    SEED_SALT,
    SEED_VERIFIER,
    Secret,
    b64,
    init,
    with_session,
)

RPC = "public.get_own_sync_pending_reset_status"
RPC_ARGUMENTS = "$1::json"
GENERATION = 846201731904245101
WRONG_GENERATION = 846201731904245102
OTHER_GENERATION = 846201731904245105
RAW_CAP = b"SENTINEL-CAP-pending-reset-owner"
RAW_WRONG = b"SENTINEL-CAP-pending-reset-wrong"
RAW_FOREIGN = b"SENTINEL-CAP-pending-reset-other"
CAP, WRONG, FOREIGN = (b64(raw) for raw in (RAW_CAP, RAW_WRONG, RAW_FOREIGN))
MALFORMED = CAP + "!"
SHORT = b64(RAW_CAP[:-1])
LONG = b64(RAW_CAP + b"x")
OVERSIZE = CAP + " " * 128
UNTRANSLATABLE_BODY = json.dumps({
    "p_reset_generation": GENERATION,
    "p_capability": CAP + "\x00",
})
CAPABILITY_NEEDLES = tuple(
    value
    for raw in (RAW_CAP, RAW_WRONG, RAW_FOREIGN, RAW_CAP[:-1], RAW_CAP + b"x")
    for value in (raw.decode(), raw.hex(), b64(raw).rstrip("="))
)
LOG_NEEDLES = CAPABILITY_NEEDLES + tuple(map(str, (GENERATION, WRONG_GENERATION)))
LOG_SETTINGS = """
SET client_min_messages = notice;
SET log_min_messages = notice;
SET log_min_error_statement = error;
SET log_statement = 'all';
SET log_parameter_max_length = 0;
SET log_parameter_max_length_on_error = 0;
"""

# The reset and its triggers can touch tables outside the sync metadata. Take
# ordered snapshots of all user tables, including inherited/partitioned rows
# via their physical relations, along with tuple identities to detect rewrites.
SNAPSHOT = r"""
SELECT pg_catalog.format(
  'SELECT jsonb_build_array(%L, count(*), jsonb_agg(row_data ORDER BY row_data))
   FROM (SELECT jsonb_build_array(to_jsonb(t), t.xmin::text, t.ctid::text) AS row_data
         FROM ONLY %I.%I AS t) AS rows',
  nspname || '.' || relname, nspname, relname)
FROM pg_catalog.pg_class
JOIN pg_catalog.pg_namespace ON pg_namespace.oid = relnamespace
WHERE relkind IN ('r', 'p')
  AND left(nspname, 3) <> 'pg_'
  AND nspname <> 'information_schema'
ORDER BY nspname, relname
\gexec
"""


def assert_absent(needles, contents, surface):
    assert all(needle not in contents for needle in needles), f"sentinel in {surface}"


def seed_pending(owner, capability, generation=GENERATION):
    user, session, auth = owner.seed(initialize=False)
    # Start at a distinctive synthetic generation without repeating historical
    # resets. The pending guard and tombstone are then created by the real S0.
    previous = generation - 1
    owner.run(
        "BEGIN; SET LOCAL unboundchat.sync_encryption_transition='initialize';"
        "INSERT INTO public.user_sync_profiles(id,encryption_salt,verifier_ciphertext,"
        "verifier_nonce,reset_generation) "
        f"VALUES('{user}','{SEED_SALT}','{SEED_VERIFIER}','{NONCE}',{previous});"
        "INSERT INTO public.sync_session_reset_generations(session_id,user_id,reset_generation) "
        f"VALUES('{session}','{user}',{previous}); COMMIT;"
    )
    owner.run(auth + f"SELECT public.wipe_own_sync_data_v2({previous},'{capability}');")
    return user, session, auth


def session_claims(user, session=None):
    claims = {"sub": user, "role": "authenticated"}
    if session is not None:
        claims["session_id"] = session
    return (
        f"SET request.jwt.claim.sub='{user}';"
        f"SET request.jwt.claims='{json.dumps(claims)}';SET ROLE authenticated;"
    )


class Probe:
    def __init__(self, fixture):
        self.fixture = fixture
        self.server_log = fixture.root / "server.log"
        self.cases = 0
        self.misses = {}

    def log_since(self, offset):
        with self.server_log.open("rb") as server:
            server.seek(offset)
            return server.read().decode()

    def call(self, label, auth, capability=CAP, generation=GENERATION,
             expected="no_match", sqlstate=None, method="POST", read_only=False,
             body=None):
        before = self.fixture.run(SNAPSHOT)[0]
        if body is None:
            body = json.dumps({"p_reset_generation": generation, "p_capability": capability})
        # psql's slash-command scanner decodes escapes in single-quoted arguments.
        bound_body = body.replace("\\", "\\\\").replace("'", "\\'")
        method_setting = f"SET LOCAL request.method='{method}';" if method else ""
        transaction = "BEGIN READ ONLY;" if read_only else "BEGIN;"
        offset = self.server_log.stat().st_size
        try:
            out, diagnostics = self.fixture.run(
                LOG_SETTINGS + transaction + auth + method_setting
                + rf"""
SELECT pg_catalog.to_json({RPC}({RPC_ARGUMENTS}))
\bind '{bound_body}'
\g
\echo :SQLSTATE
COMMIT;
""", expected=3 if sqlstate else 0,
            )
        except AssertionError as failure:
            raise AssertionError(f"{label}: unexpected psql result {failure}") from None
        log = self.log_since(offset)
        after = self.fixture.run(SNAPSHOT)[0]
        assert after == before, f"{label}: table rows changed"
        # The matching generation is intentionally stored by S0. An unmatched
        # generation and all raw capability canaries must be absent from rows.
        assert_absent(CAPABILITY_NEEDLES + (str(WRONG_GENERATION),), after, "table rows")
        assert_absent(LOG_NEEDLES, out + diagnostics, "client output")
        assert_absent(LOG_NEEDLES, log, "server log")
        assert f"{RPC}({RPC_ARGUMENTS})" in log, "bound probe missing from server log"
        if sqlstate:
            assert not out, label
            first_line = diagnostics.splitlines()[0]
            assert first_line == f"ERROR:  {sqlstate}: {expected}", (label, first_line)
            assert "DETAIL:" not in diagnostics and "HINT:" not in diagnostics, label
            assert "NOTICE:" not in diagnostics, label
        else:
            assert (out, diagnostics) == (f"{json.dumps(expected)}\n00000", ""), label
            if expected == "no_match":
                reply, state = out.splitlines()
                self.misses[label] = (reply.encode(), state, diagnostics.encode())
        self.cases += 1
        print(f"PASS {label}: {sqlstate or '00000'} {expected}; rows identical, sentinel absent")
        return out, diagnostics, log


def signature(fixture):
    out, _ = fixture.run(
        "SELECT nspname, pronargs, oidvectortypes(proargtypes), "
        "coalesce(array_to_string(proargnames, ','), '') "
        "FROM pg_proc JOIN pg_namespace ON pg_namespace.oid = pronamespace "
        "WHERE proname = 'get_own_sync_pending_reset_status';"
    )
    assert out == "public|1|json|", f"signature expected one unnamed json and no overload, got {out!r}"
    print("PASS signature: one unnamed json argument, no overload")


def acl(fixture):
    out, _ = fixture.run(
        "SELECT string_agg(role.rolname || ':' || acl.privilege_type, ',' ORDER BY role.rolname)"
        " FROM pg_proc AS proc CROSS JOIN LATERAL aclexplode(proc.proacl) AS acl"
        " LEFT JOIN pg_roles AS role ON role.oid = acl.grantee"
        f" WHERE proc.oid = '{RPC}(json)'::regprocedure"
        " AND acl.grantee <> proc.proowner;"
        "SELECT count(*) FROM pg_proc AS proc"
        " CROSS JOIN LATERAL aclexplode(proc.proacl) AS acl"
        f" WHERE proc.oid = '{RPC}(json)'::regprocedure AND acl.grantee = 0;"
        "SELECT provolatile, prosecdef, proconfig = ARRAY['search_path=\"\"'] "
        f"FROM pg_proc WHERE oid = '{RPC}(json)'::regprocedure;"
        "SELECT rolname, has_function_privilege(rolname, "
        f"'{RPC}(json)', 'EXECUTE') "
        "FROM pg_roles WHERE rolname IN ('anon', 'authenticated', 'service_role') "
        "ORDER BY rolname;"
    )
    # PostgREST's transaction access-mode table puts GET/HEAD in read-only
    # mode even for VOLATILE functions. The separate method cases check refusal.
    assert out.splitlines() == [
        "authenticated:EXECUTE", "0", "v|t|t", "anon|f", "authenticated|t", "service_role|f",
    ], out
    print("PASS ACL and metadata: authenticated-only client grant, VOLATILE, SECURITY DEFINER, empty search_path")


def refusals(probe, user, session, auth, missing, missing_auth):
    fixture = probe.fixture
    missing_claim = "SET ROLE authenticated;"
    anon = "SET ROLE anon;"
    foreign_session = "cccccccc-cccc-4ccc-8ccc-000000000010"
    unbound_session = "cccccccc-cccc-4ccc-8ccc-000000000011"
    expired_session = "cccccccc-cccc-4ccc-8ccc-000000000012"
    revoked_session = "cccccccc-cccc-4ccc-8ccc-000000000013"
    fixture.run(
        f"INSERT INTO auth.sessions(id,user_id) VALUES ('{foreign_session}','{user}'),"
        f"('{unbound_session}','{user}'),('{expired_session}','{user}'),('{revoked_session}','{user}');"
        f"UPDATE auth.sessions SET not_after=now()-interval '1 second' WHERE id='{expired_session}';"
        f"DELETE FROM auth.sessions WHERE id='{revoked_session}';"
        "INSERT INTO public.sync_session_reset_generations(session_id,user_id,reset_generation) "
        f"VALUES('{foreign_session}','{missing}',{GENERATION - 1});"
    )
    pre_parse_refusals = (
        ("missing uid", missing_claim, "42501", "sync_pending_reset_denied"),
        ("missing session", session_claims(user), "PT401", "device_session_revoked"),
        ("foreign sync binding", with_session(auth, foreign_session),
         "42501", "sync_pending_reset_denied"),
    )
    for label, denied_auth, state, message in pre_parse_refusals:
        probe.call(f"{label} before JSON decoding", denied_auth, body=UNTRANSLATABLE_BODY,
                   expected=message, sqlstate=state)
    malformed_syntax_boundary(fixture, "authorized caller", auth)
    malformed_syntax_boundary(fixture, "foreign binding", with_session(auth, foreign_session))
    probe.call("live unbound session is admitted", with_session(auth, unbound_session),
               expected="owned_pending")
    cases = (
        ("missing uid", missing_claim, "42501", "sync_pending_reset_denied"),
        ("missing session claim", session_claims(user), "PT401", "device_session_revoked"),
        ("revoked session", session_claims(user, revoked_session), "PT401", "device_session_revoked"),
        ("expired session", session_claims(user, expired_session), "PT401", "device_session_revoked"),
        ("other account's Auth session", session_claims(missing, session), "PT401", "device_session_revoked"),
        ("anon", anon, "42501", "permission denied for function get_own_sync_pending_reset_status"),
        ("service_role", "SET ROLE service_role;", "42501",
         "permission denied for function get_own_sync_pending_reset_status"),
        ("foreign sync binding", with_session(auth, foreign_session),
         "42501", "sync_pending_reset_denied"),
    )
    before_batch = fixture.run(SNAPSHOT)[0]
    probe.call("batch success in BEGIN READ ONLY", auth, expected="owned_pending", read_only=True)
    probe.call("batch no_match for owner without a guard", missing_auth)
    probe.call("batch revoked session", session_claims(user, revoked_session),
               expected="device_session_revoked", sqlstate="PT401")
    probe.call("batch wrong capability", auth, capability=WRONG)
    probe.call("batch wrong generation", auth, generation=WRONG_GENERATION)
    assert fixture.run(SNAPSHOT)[0] == before_batch, "batch changed table rows"
    print("PASS batch snapshot: all table rows byte-identical across five calls")

    existing = []
    for label, denied_auth, state, message in cases:
        present = probe.call(f"{label}, existing guard inputs", denied_auth,
                             expected=message, sqlstate=state)
        absent = probe.call(f"{label}, wrong generation and malformed capability", denied_auth,
                            capability=MALFORMED, generation=WRONG_GENERATION,
                            expected=message, sqlstate=state)
        assert present[:2] == absent[:2], f"{label}: refusal disclosed input state"
        existing.append((label, denied_auth, state, message, present[:2]))

    # Exercise absent owner rows as well as the unmatched generation under the
    # same owner. Run paired refusals with a missing Auth session on both.
    absent_owner = probe.call("missing session claim, owner with no guard", session_claims(missing),
                              expected="device_session_revoked", sqlstate="PT401")
    present_owner = probe.call("missing session claim, owner with guard", session_claims(user),
                               expected="device_session_revoked", sqlstate="PT401")
    assert absent_owner[:2] == present_owner[:2]
    for method in ("GET", "HEAD", "PUT"):
        denied = probe.call(f"{method}, existing guard", auth, method=method,
                            expected="sync_pending_reset_post_required", sqlstate="PT405")
        absent = probe.call(f"{method}, absent guard", missing_auth, method=method,
                            expected="sync_pending_reset_post_required", sqlstate="PT405")
        assert denied[:2] == absent[:2]
    return existing


def malformed_syntax_boundary(fixture, label, auth):
    # Native json validates syntax during parameter bind, outside the RPC.
    # Use a body with no capability because the type error can include context.
    before = fixture.run(SNAPSHOT)[0]
    out, diagnostics = fixture.run(LOG_SETTINGS + auth + rf"""
SELECT {RPC}({RPC_ARGUMENTS})
\bind '{{'
\g
""", expected=3)
    assert not out and diagnostics.startswith("ERROR:  22P02: invalid input syntax for type json")
    assert fixture.run(SNAPSHOT)[0] == before, label
    print(f"PASS native json boundary, {label}: invalid syntax fails at parameter bind with 22P02")


def regression(fixture):
    signature(fixture)
    assert all(len(raw) == 32 for raw in (RAW_CAP, RAW_WRONG, RAW_FOREIGN))
    owner = OwnerFixture(fixture)
    owner.enable_reset_build()
    user, session, auth = seed_pending(owner, CAP)
    other, _, other_auth = seed_pending(owner, FOREIGN, OTHER_GENERATION)
    missing, _, missing_auth = owner.seed()
    fixture.run(
        "INSERT INTO public.sync_blob_cleanup_jobs(user_id,storage_key,lease,lease_until) "
        f"VALUES('{user}','{user}/synthetic-retired-blob',"
        "'dddddddd-dddd-4ddd-8ddd-000000000001',now()+interval '1 hour');"
    )
    initial = [json.loads(line) for line in fixture.run(SNAPSHOT)[0].splitlines()]
    print(f"Snapshot covers {len(initial)} tables, including session, binding and lease rows")
    guards = fixture.run(
        "SELECT encode(nonce_hash,'hex') FROM public.sync_encryption_reset_guards "
        f"WHERE user_id='{user}' AND reset_generation={GENERATION};"
    )[0]
    assert guards == hashlib.sha256(RAW_CAP).hexdigest(), "S0 digest mismatch"
    old_binding = fixture.run(
        "SELECT reset_generation FROM public.sync_session_reset_generations "
        f"WHERE session_id='{session}' AND user_id='{user}';"
    )[0]
    assert old_binding == str(GENERATION - 1)

    probe = Probe(fixture)
    _, _, log = probe.call("S0 guard plus G+1 tombstone, older same-account binding",
                           auth, expected="owned_pending")
    print("POST-style PostgreSQL log (log_statement=all, parameter logging disabled):")
    for line in log.splitlines():
        if "execute <unnamed>" in line:
            print(line)
    probe.call("direct SQL without request.method", auth, expected="owned_pending", method=None)
    probe.call("S0-compatible base64 whitespace", auth, capability=" " + CAP,
               expected="owned_pending")
    probe.call("other account owns its own capability and generation", other_auth,
               capability=FOREIGN, generation=OTHER_GENERATION, expected="owned_pending")

    for label, caller, capability, generation in (
        ("missing guard", missing_auth, CAP, GENERATION),
        ("wrong generation", auth, CAP, WRONG_GENERATION),
        ("null generation", auth, CAP, None),
        ("wrong capability", auth, WRONG, GENERATION),
        ("undecodable capability", auth, MALFORMED, GENERATION),
        ("31-byte capability", auth, SHORT, GENERATION),
        ("33-byte capability", auth, LONG, GENERATION),
        ("oversize capability text", auth, OVERSIZE, GENERATION),
        ("null capability", auth, None, GENERATION),
        ("another account's generation and capability", auth, FOREIGN, OTHER_GENERATION),
        ("another account's generation and own capability", auth, CAP, OTHER_GENERATION),
        ("nonnumeric generation", auth, CAP, "invalid"),
        ("numeric string generation", auth, CAP, str(GENERATION)),
        ("boolean generation", auth, CAP, True),
        ("generation above BIGINT maximum", auth, CAP, 9223372036854775808),
        ("generation below BIGINT minimum", auth, CAP, -9223372036854775809),
        ("BIGINT maximum", auth, CAP, 9223372036854775807),
        ("BIGINT minimum", auth, CAP, -9223372036854775808),
        ("non-text capability", auth, [CAP], GENERATION),
    ):
        probe.call(label, caller, capability, generation)

    for label, body in (
        ("missing generation field", json.dumps({"p_capability": CAP})),
        ("missing capability field", json.dumps({"p_reset_generation": GENERATION})),
        ("fractional generation", f'{{"p_reset_generation":{GENERATION}.0,"p_capability":"{CAP}"}}'),
        ("exponent generation", f'{{"p_reset_generation":{GENERATION}e0,"p_capability":"{CAP}"}}'),
        ("non-object JSON", "[]"),
        ("JSON that cannot be decoded to text", UNTRANSLATABLE_BODY),
    ):
        probe.call(label, auth, body=body)

    # A guard by itself cannot authorize recovery. Vary only the other
    # account's profile, leaving its matching guard available in each case.
    fixture.run(
        "BEGIN; SET LOCAL unboundchat.sync_encryption_transition='wipe';"
        f"UPDATE public.user_sync_profiles SET reset_generation={GENERATION + 2}"
        f" WHERE id='{other}'; COMMIT;"
    )
    probe.call("guard with wrong tombstone generation", other_auth, capability=FOREIGN,
               generation=OTHER_GENERATION)
    fixture.run(f"DELETE FROM public.user_sync_profiles WHERE id='{other}';")
    assert fixture.run(
        f"SELECT count(*) FROM public.sync_encryption_reset_guards WHERE user_id='{other}';"
    )[0] == "1"
    probe.call("guard without a tombstone", other_auth, capability=FOREIGN,
               generation=OTHER_GENERATION)
    before_consumption = refusals(probe, user, session, auth, missing, missing_auth)

    fixture.run(f"DELETE FROM public.sync_blob_cleanup_jobs WHERE user_id='{user}';")
    transition = init(b64(bytes([7]) * 32), b64(bytes([8]) * 28),
                      CAP, GENERATION, Secret("pending-reset-status").h,
                      owner=user if current_identity_contract(fixture) else None,
                      expected=GENERATION)
    assert fixture.run(auth + transition)[0] == str(GENERATION)
    assert fixture.run(
        f"SELECT count(*) FROM public.sync_encryption_reset_guards WHERE user_id='{user}';"
    )[0] == "0"
    probe.call("guard consumed by S1 initialize", auth)
    for label, denied_auth, state, message, present in before_consumption:
        absent = probe.call(f"{label}, guard consumed", denied_auth,
                            expected=message, sqlstate=state)
        assert present == absent[:2], f"{label}: refusal disclosed guard consumption"

    assert set(probe.misses.values()) == {(b'"no_match"', "00000", b"")}
    print(f"PASS uniform misses: {len(probe.misses)} probes, identical text, SQLSTATE and diagnostics")
    acl(fixture)
    offset = probe.server_log.stat().st_size
    fixture.run(LOG_SETTINGS + r"""
SET log_parameter_max_length = -1;
SELECT $1::text IS NOT NULL
\bind 'parameter-logging-positive-control'
\g
""")
    assert "DETAIL:  parameters: $1 = 'parameter-logging-positive-control'" in probe.log_since(offset)
    assert_absent(LOG_NEEDLES, probe.server_log.read_text(), "complete server log")
    print("PASS bind logging control: enabling parameter logging exposes bound values in DETAIL")
    print(f"PostgreSQL pending reset status: PASS ({probe.cases} probes, ACL, bind logging control)")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--pg-bin", required=True)
    parser.add_argument("--psql", default=os.environ.get("UNBOUND_PSQL") or shutil.which("psql"))
    args = parser.parse_args()
    if not args.pg_bin or not args.psql:
        parser.error("PG16 server and client paths are required")
    with contextlib.redirect_stdout(io.StringIO()):
        fixture = PostgresMigrationFixture(args.pg_bin, args.psql).__enter__()
    try:
        regression(fixture)
    finally:
        try:
            size = sum(
                path.stat().st_blocks * 512
                for path in fixture.data.rglob("*")
                if path.is_file()
            )
        finally:
            fixture.close()
        assert not Path(fixture.root).exists(), "Postgres fixture cleanup incomplete"
        print(f"Postgres data directory removed, {size / 1_000_000:.1f} MB")


if __name__ == "__main__":
    main()
