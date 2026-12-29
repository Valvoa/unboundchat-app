#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Restore the cut 2 writers and reapply provenance without inventing history."""

import argparse
import json

from audit_sync_owner_admission_test import OwnerFixture
from sync_guard_provenance_test import (
    BUILD, DENIED, GUARDS, PROVENANCE, READ, ROLES,
    apply, baseline, guard, minimum, origin, wipe_state,
)
from sync_reset_deletion_order_test import V2
from sync_reset_finish_format_test import run_write, ssh_insert
from sync_reset_version_lock_rollback_test import catalog
from sync_reset_version_lock_test import (
    CONFIG, MIGRATIONS, MINIMUM, UPDATE_REQUIRED, assert_error, request,
)
from sync_reset_version_lock_test import folder_write
from sync_wipe_capability_and_cleanup_test import initialize

WRITERS = ("wipe_own_sync_data", "wipe_own_sync_data_v2", "guard_sync_profile_encryption_identity")
ROLLBACK = MIGRATIONS.parent / "rollbacks" / PROVENANCE.replace(".sql", ".rollback.sql")


def reset(owner):
    user, _, auth = owner.seed()
    owner.run(auth + BUILD + V2)
    assert origin(owner.fixture, user) == "v2"
    assert wipe_state(owner.fixture, auth) == "fresh_reset_pending"
    state = json.loads(guard(owner.fixture, user))
    del state["origin"]
    return user, auth, state


def rolled_back(fixture, original):
    out, _ = fixture.run("LISTEN pgrst;\n" + ROLLBACK.read_text() + "\nSELECT 1;")
    assert 'notification "pgrst" with payload "reload schema"' in out, out
    assert fixture.run(f"SELECT minimum_build IS NULL FROM {CONFIG};")[0] == "t"
    assert_error(fixture, READ, ("42883", "function public.get_own_sync_wipe_state() does not exist"))
    assert fixture.run(f"""
        SELECT NOT EXISTS (
            SELECT 1 FROM pg_attribute WHERE attrelid='{GUARDS}'::regclass
            AND attname='origin' AND NOT attisdropped
        );
    """)[0] == "t"
    assert catalog(fixture, WRITERS) == original
    for role in ROLES:
        assert_error(fixture, f"SET ROLE {role}; DELETE FROM {GUARDS};", DENIED)
        assert_error(fixture, f"SET ROLE {role}; SELECT nonce_hash FROM {GUARDS};", DENIED)
        assert_error(fixture, f"SET ROLE {role}; UPDATE {CONFIG} SET minimum_build=638;", DENIED)


def down_up(fixture):
    owner = OwnerFixture(fixture)
    original = catalog(fixture, WRITERS)
    fixture.run(f"GRANT SELECT (nonce_hash) ON {GUARDS} TO service_role;")
    apply(fixture)
    minimum(fixture, MINIMUM)
    survivor, survivor_auth, survivor_state = reset(owner)
    finishable, finishable_auth, finishable_state = reset(owner)

    completed, completed_auth, _ = reset(owner)
    fixture.run(completed_auth + request() + initialize())
    assert not guard(fixture, completed)
    assert wipe_state(fixture, completed_auth) == "active"
    assert fixture.run(
        "SELECT reset_generation = 1 AND NOT is_deleted "
        f"FROM public.user_sync_profiles WHERE id='{completed}';"
    )[0] == "t"

    rolled_back(fixture, original)
    assert json.loads(guard(fixture, survivor)) == survivor_state
    assert json.loads(guard(fixture, finishable)) == finishable_state
    user, _, auth = owner.seed()
    assert_error(fixture, auth + BUILD + V2, UPDATE_REQUIRED)
    assert not guard(fixture, user)
    fixture.run(finishable_auth + request() + initialize())
    assert not guard(fixture, finishable)
    assert fixture.run(
        f"SELECT reset_generation,is_deleted FROM public.user_sync_profiles WHERE id='{finishable}';"
    )[0] == "1|f"

    apply(fixture)
    assert json.loads(guard(fixture, survivor)) == survivor_state | {"origin": "unknown"}
    assert wipe_state(fixture, survivor_auth) == "other"
    fixture.run(survivor_auth + request() + initialize())
    assert not guard(fixture, survivor)
    assert wipe_state(fixture, survivor_auth) == "active"
    minimum(fixture, MINIMUM)
    fixture.run(auth + BUILD + V2)
    assert origin(fixture, user) == "v2"
    print("PASS property 8: floor dark, original writers, guard/finish preserved and post-reapply mark")

    assert fixture.run(
        completed_auth + "SELECT public.bootstrap_sync_ciphertext_session_v3();"
    )[0] == "t"
    fixture.run(completed_auth + folder_write(completed))
    assert fixture.run(
        f"SELECT count(*) FROM public.sync_folders WHERE user_id='{completed}';"
    )[0] == "1"
    fixture.run(completed_auth + run_write(completed))
    assert fixture.run(
        f"SELECT count(*) FROM public.sync_agent_runs WHERE user_id='{completed}';"
    )[0] == "1"
    assert fixture.run(completed_auth + ssh_insert(completed, 1))[0] == "1"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pg-bin", required=True)
    parser.add_argument("--psql", required=True)
    args = parser.parse_args()
    with baseline(args) as fixture:
        down_up(fixture)


if __name__ == "__main__":
    main()
