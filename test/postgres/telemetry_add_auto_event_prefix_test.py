# SPDX-License-Identifier: MIT
"""Socket-only PG16 regression for the exact add_auto telemetry namespace."""
import argparse
import contextlib
import io
import os
from pathlib import Path
import shutil
import sys
import tempfile

from postgres_migration_fixture import PostgresMigrationFixture

ROOT = Path(__file__).resolve().parents[2]
MIGRATION = '20261108100000_telemetry_add_auto_event_prefix.sql'


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--pg-bin', default=os.environ.get(
        'UNBOUND_PG_BIN', str(Path.home() / '.local/opt/pgsql16/bin')))
    parser.add_argument('--psql', default=os.environ.get('UNBOUND_PSQL') or shutil.which('psql'))
    args = parser.parse_args()
    assert args.psql, 'PG16 psql required'
    (ROOT / 'build').mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='add-auto-pg.', dir=ROOT / 'build') as directory:
        descriptor = os.open(directory, os.O_RDONLY)
        previous = tempfile.tempdir
        try:
            # Keep the fixture's data and short Unix socket path in this worktree.
            tempfile.tempdir = f'/proc/{os.getpid()}/fd/{descriptor}'
            with contextlib.redirect_stdout(io.StringIO()):
                # Keep the baseline before this migration and any later replacements.
                excluded = [MIGRATION] + [
                    path.name for path in (ROOT / 'supabase/migrations').glob('*.sql')
                    if path.name > MIGRATION]
                fixture = PostgresMigrationFixture(args.pg_bin, args.psql,
                                                   exclude_migrations=excluded)
                fixture.__enter__()
            try:
                metadata = """SELECT json_build_array(proacl,prosecdef,proconfig,
                  pg_get_function_identity_arguments(oid),pg_get_function_result(oid))
                  FROM pg_proc WHERE oid='public.record_app_log_v2(text,text,text,jsonb,text,text,text,text,text,uuid,text)'::regprocedure;"""
                before = fixture.run(metadata)[0]
                fixture.run((ROOT / 'supabase/migrations' / MIGRATION).read_text())
                assert fixture.run(metadata)[0] == before, 'RPC signature/security/grants changed'
                for role in ('anon', 'authenticated', 'service_role'):
                    call = f"SET ROLE {role}; SELECT public.record_app_log_v2('add_auto.ticket.blocked','warning',p_device_id=>'prefix-{role}');"
                    assert fixture.run(call)[0] == 'recorded'
                    for event in ('add_auto_x.a.b', 'add_auto..b', 'ADD_auto.a.b', 'foo_bar.a.b'):
                        _, error = fixture.run(
                            f"SET ROLE {role}; SELECT public.record_app_log_v2('{event}','warning',p_device_id=>'prefix-{role}');", 3)
                        assert '22023' in error and 'Invalid log event' in error, event
                assert fixture.run("SELECT count(*) FROM public.app_logs WHERE event='add_auto.ticket.blocked';")[0] == '3'
            finally:
                fixture.close()
        finally:
            tempfile.tempdir = previous
            os.close(descriptor)
    print('Telemetry add_auto event prefix: PASS (accepted exact prefix; rejected 4 malformed events; preserved signature/security/grants)')
    return 0


if __name__ == '__main__':
    sys.exit(main())
