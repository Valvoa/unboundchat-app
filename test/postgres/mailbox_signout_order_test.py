#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Exercise the hosted Mailbox admission contract on PostgreSQL."""
import argparse
from pathlib import Path
import uuid

from postgres_migration_fixture import PostgresMigrationFixture


def exercise(db):
    account, root, peer, replacement = (uuid.uuid4() for _ in range(4))
    db.run(f"""
      INSERT INTO auth.users (id) VALUES ('{account}');
      INSERT INTO auth.sessions (id, user_id) VALUES
        ('{root}', '{account}'), ('{peer}', '{account}'), ('{replacement}', '{account}');
    """)
    binding = "gw-mailbox-order"
    a, b = uuid.uuid4().hex, uuid.uuid4().hex
    signer = uuid.uuid4().hex * 2

    def register(endpoint, session, is_root):
        return ("SELECT public.register_mailbox_account_admission("
                f"'{binding}', '{endpoint}', '{signer}', '{signer}', {str(is_root).lower()},"
                f"'{account}', '{session}');")

    def check(endpoint):
        return (f"SELECT public.check_mailbox_auth_admission('{binding}',"
                f"ARRAY['{endpoint}'], NULL, NULL);")

    original = register(a, root, True)
    # Discard the first result and repeat the same committed tuple.
    db.run(original)
    assert db.run(original)[0] == "t"
    assert db.run(register(a, replacement, True))[0] == "f"
    assert db.run(register(b, peer, False))[0] == "t"
    assert db.run(check(a))[0] == "t"
    db.run(f"DELETE FROM auth.sessions WHERE id = '{root}';")
    assert db.run(original)[0] == "f"
    assert db.run(check(a))[0] == "f"
    assert db.run(check(b))[0] == "t"
    assert db.run(register(uuid.uuid4().hex, replacement, False))[0] == "t"
    db.run(f"DELETE FROM auth.sessions WHERE user_id = '{account}';")
    assert db.run(check(b))[0] == "f"
    assert db.run("SELECT has_function_privilege('authenticated', "
                  "'public.check_mailbox_auth_admission(text,text[],uuid,uuid)', 'EXECUTE');")[0] == "f"


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pg-bin", type=Path, required=True)
    parser.add_argument("--psql", default="psql")
    args = parser.parse_args()
    with PostgresMigrationFixture(args.pg_bin, args.psql) as db:
        exercise(db)
    print("PASS mailbox account admission ordering")
