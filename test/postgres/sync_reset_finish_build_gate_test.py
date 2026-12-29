#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Exercise the format-3 build refusal through the authenticated RPC."""

import argparse
import contextlib
import io

from audit_sync_owner_admission_test import OwnerFixture, SERVICE
from postgres_migration_fixture import PostgresMigrationFixture
from sync_pending_reset_status_test import SNAPSHOT
from sync_reset_deletion_order_test import owner_fence, transaction
from sync_reset_finish_format_test import Pending
from sync_reset_version_lock_test import CONFIG, MINIMUM, begin_deletion, request


def assert_finish_refused(fixture):
    owner = OwnerFixture(fixture)
    owner.enable_reset_build()
    pending = Pending(owner)
    call = (
        "SELECT * FROM public.initialize_own_sync_encryption_v3("
        f"'{pending.user}',{pending.generation},'{pending.frozen[0]}','{pending.ciphertext}','{pending.nonce}',"
        f"'{pending.capability}',{pending.generation},'{pending.secret.h}');"
    )
    prefix = (
        "BEGIN;" + pending.auth
        + "SET LOCAL request.path='/rpc/initialize_own_sync_encryption_v3';"
        "SET LOCAL request.method='POST';SELECT public.require_live_auth_session();"
    )
    # The refusal must win even when the original finish owner fence is busy.
    with transaction(fixture, owner_fence(pending.user)):
        for minimum, build in ((None, str(MINIMUM)), (MINIMUM, None), (MINIMUM, str(MINIMUM - 1))):
            fixture.run(f"UPDATE {CONFIG} SET minimum_build={minimum if minimum else 'NULL'};")
            before = fixture.run(SNAPSHOT)[0]
            out, error = fixture.run(
                prefix + request(build) + "\n\\set ON_ERROR_STOP off\n"
                + call + "\n\\echo :SQLSTATE\nROLLBACK;"
            )
            assert out == "PT426" and "sync_reset_update_required" in error, (
                "format-3 reset finish must return PT426", out, error
            )
            assert fixture.run(SNAPSHOT)[0] == before
    assert fixture.run(prefix + request(str(MINIMUM)) + call + "COMMIT;")[0].endswith(
        f"|f|{pending.generation}"
    )

    deleting = Pending(owner)
    assert fixture.run(SERVICE + begin_deletion(deleting.user))[0] == "1"
    deleting_call = (
        "SELECT * FROM public.initialize_own_sync_encryption_v3("
        f"'{deleting.user}',{deleting.generation},'{deleting.frozen[0]}','{deleting.ciphertext}','{deleting.nonce}',"
        f"'{deleting.capability}',{deleting.generation},'{deleting.secret.h}');"
    )
    before = fixture.run(SNAPSHOT)[0]
    with transaction(fixture, owner_fence(deleting.user)):
        for build in (None, "invalid", str(MINIMUM - 1)):
            # Call the wrapper directly to exercise its own ordering.
            out, error = fixture.run(
                "BEGIN;" + deleting.auth + request(build) + "\n\\set ON_ERROR_STOP off\n"
                + deleting_call + "\n\\echo :SQLSTATE\nROLLBACK;"
            )
            assert out == "PT423" and "sync_reset_account_deleting" in error, (
                "admitted deletion must win over the format-3 finish build gate", build, out, error
            )
            assert fixture.run(SNAPSHOT)[0] == before


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pg-bin", required=True)
    parser.add_argument("--psql", required=True)
    args = parser.parse_args()
    with contextlib.redirect_stdout(io.StringIO()):
        fixture = PostgresMigrationFixture(args.pg_bin, args.psql).__enter__()
    try:
        assert_finish_refused(fixture)
        print("PASS format-3 finish build admission")
    finally:
        fixture.close()


if __name__ == "__main__":
    main()
