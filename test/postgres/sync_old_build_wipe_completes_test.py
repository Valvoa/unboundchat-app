#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Replay the direct table writes that let build 434 complete its wipe.

The build lock refuses every later build's v1 wipe_own_sync_data call with PT426
before any delete. Build 434 bypasses that gate by writing directly. Its wipe
completes and updated devices show S7, covered by the companion Dart test.
"""

import argparse
import contextlib
import io

from audit_sync_owner_admission_test import OwnerFixture
from postgres_migration_fixture import PostgresMigrationFixture
from sync_reset_version_lock_test import request, seed


def old_build_profile_patch(user):
    # Build 434, sync_auth_service.dart:1283–1294. The client supplies no build
    # header or returning projection for this update.
    return (
        "UPDATE public.user_sync_profiles SET is_deleted=true, sync_version=0, "
        "encryption_salt='DELETED', failed_decryption_attempts=0, updated_at=now() "
        f"WHERE id='{user}';"
    )


def replay_wipe(fixture):
    owner = OwnerFixture(fixture)
    owner.enable_reset_build()
    user, _, auth = seed(owner)
    # seed() includes the current-build proof for fixture setup only.
    auth += request()
    fixture.run(auth + f"""
        INSERT INTO public.sync_conversations(user_id,sync_id,encrypted_data,nonce)
        VALUES('{user}','conversation','opaque','nonce');
        INSERT INTO public.sync_messages(user_id,sync_id,conversation_sync_id,encrypted_data,nonce)
        VALUES('{user}','message','conversation','opaque','nonce');
        INSERT INTO public.sync_attachments(user_id,sync_id,message_sync_id,encrypted_metadata,nonce)
        VALUES('{user}','attachment','message','opaque','nonce');
    """)
    profile = (
        "SELECT reset_generation,is_deleted,encryption_salt,sync_version,"
        "failed_decryption_attempts FROM public.user_sync_profiles "
        f"WHERE id='{user}';"
    )
    assert fixture.run(profile)[0].startswith("0|f|")

    def write(path, method, sql):
        out, error = fixture.run(
            "BEGIN;" + auth + f"SET LOCAL request.path='/{path}';"
            f"SET LOCAL request.method='{method}';SELECT public.require_live_auth_session();"
            "\n\\set ON_ERROR_STOP off\n" + sql + "\n\\echo :SQLSTATE\nCOMMIT;"
        )
        *rows, state = out.splitlines()
        assert state == "00000" and not error, (path, method, state, error)
        return rows

    # Build 434 writes directly (sync_auth_service.dart:1200,1217,1230,1245).
    # Each DELETE commits independently with an id projection. The two blob stores
    # (lines 1266–1267) are outside this PostgreSQL fixture.
    tables = ("sync_attachments", "sync_messages", "sync_conversations", "sync_folders")
    for table in tables:
        assert len(write(table, "DELETE",
                         f"DELETE FROM public.{table} WHERE user_id='{user}' RETURNING id;")) == 1
    assert write("user_sync_profiles", "PATCH", old_build_profile_patch(user)) == []
    assert fixture.run(profile)[0] == "1|t|DELETED|0|0"
    assert fixture.run(
        f"SELECT reset_generation FROM public.sync_encryption_reset_guards WHERE user_id='{user}';"
    )[0] == "1"
    print("PASS build 434 direct-write wipe committed with its next-generation reset guard")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pg-bin", required=True)
    parser.add_argument("--psql", required=True)
    args = parser.parse_args()
    with contextlib.redirect_stdout(io.StringIO()):
        fixture = PostgresMigrationFixture(args.pg_bin, args.psql).__enter__()
    try:
        replay_wipe(fixture)
    finally:
        fixture.close()


if __name__ == "__main__":
    main()
