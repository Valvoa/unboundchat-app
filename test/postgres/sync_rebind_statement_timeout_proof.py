#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""PG16 proof for chatapp-td8zd S1: does a function-level SET statement_timeout
cancel a call that is already running?

A private socket-only cluster gets the PostgREST roles and one function with
SET statement_timeout = '5s' that runs pg_sleep(6). It is called the way
PostgREST calls an RPC: one transaction, the role and claims set with
set_config(..., true), the impersonated role's timeout applied as a
transaction setting, then SELECT from the function. Each case records the
SQLSTATE and the elapsed time. Not a CI regression: it decides whether S1's
rebind_own_sync_session keeps the SET (verdict WORKS) or not (DOES_NOT_WORK).

Run: python3 test/postgres/sync_rebind_statement_timeout_proof.py \
       --pg-bin <pg16 bin> --psql <pg16 psql> --out <report.md>
"""
import argparse
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import time

SETUP = """
CREATE ROLE anon NOLOGIN; CREATE ROLE authenticated NOLOGIN;
CREATE ROLE authenticator LOGIN NOINHERIT;
GRANT anon, authenticated TO authenticator;
ALTER ROLE authenticated SET statement_timeout = '8s';
ALTER ROLE authenticator SET statement_timeout = '8s';
ALTER ROLE anon SET statement_timeout = '3s';
CREATE FUNCTION public.slow_with_set() RETURNS int LANGUAGE plpgsql
  SECURITY DEFINER SET search_path = '' SET statement_timeout = '5s'
  AS $$ BEGIN PERFORM pg_catalog.pg_sleep(6); RETURN 1; END $$;
CREATE FUNCTION public.slow_without_set() RETURNS int LANGUAGE plpgsql
  SECURITY DEFINER SET search_path = ''
  AS $$ BEGIN PERFORM pg_catalog.pg_sleep(6); RETURN 1; END $$;
CREATE FUNCTION public.slow_past_role_timeout() RETURNS int LANGUAGE plpgsql
  SECURITY DEFINER SET search_path = ''
  AS $$ BEGIN PERFORM pg_catalog.pg_sleep(9); RETURN 1; END $$;
GRANT EXECUTE ON FUNCTION public.slow_with_set(), public.slow_without_set(),
  public.slow_past_role_timeout() TO authenticated;
"""
# (label, function, transaction timeout set by the caller, or 'login' for only
# the authenticator login role's 8 s)
CASES = (
    ('control: no function SET, caller timeout 5s', 'slow_without_set', '5s'),
    ('function SET 5s, caller timeout 8s (production shape)', 'slow_with_set', '8s'),
    ('function SET 5s, caller timeout off', 'slow_with_set', '0'),
    ('function SET 5s, login role timeout 8s only', 'slow_with_set', 'login'),
)
# The guard the plan relies on: the 8 s role timeout, as PostgREST applies
# it (impersonated role's setting, or the authenticator login default),
# cancels a 9 s call before auto_explain's 10 s threshold.
GUARD_CASES = (
    ('guard: role timeout 8s as impersonation setting, 9 s call', 'slow_past_role_timeout', '8s'),
    ('guard: authenticator login timeout 8s only, 9 s call', 'slow_past_role_timeout', 'login'),
)


def request(function, timeout):
    settings = ["set_config('role','authenticated',true)",
                "set_config('request.jwt.claims','{\"role\":\"authenticated\"}',true)"]
    if timeout != 'login':
        settings.append(f"set_config('statement_timeout','{timeout}',true)")
    return (f"BEGIN; SELECT {', '.join(settings)};\n"
            f'SELECT public.{function}();\nCOMMIT;\n')


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--pg-bin', required=True)
    parser.add_argument('--psql', default=shutil.which('psql'))
    parser.add_argument('--out')
    args = parser.parse_args()
    pg_bin = Path(args.pg_bin)
    root = Path(tempfile.mkdtemp(prefix='unboundchat-timeout-proof-'))
    data, socket = root / 'data', root / 'socket'
    socket.mkdir(mode=0o700)
    base = [args.psql, '-h', str(socket), '-d', 'postgres', '-X', '-q', '-A', '-t',
            '-v', 'ON_ERROR_STOP=1', '-v', 'VERBOSITY=verbose']
    rows = []
    try:
        subprocess.run([str(pg_bin / 'initdb'), '-D', str(data), '-U', 'synthetic_owner',
                        '--auth=trust', '--no-locale'], check=True, capture_output=True, timeout=30)
        subprocess.run([str(pg_bin / 'pg_ctl'), '-D', str(data), '-l', str(root / 'server.log'),
                        '-o', f"-c listen_addresses='' -c unix_socket_directories={socket}",
                        'start', '-w'], check=True, capture_output=True, timeout=30)
        subprocess.run(base + ['-U', 'synthetic_owner'], input=SETUP, text=True,
                       check=True, capture_output=True, timeout=10)
        version = subprocess.run(base + ['-U', 'synthetic_owner', '-c', 'SHOW server_version;'],
                                 text=True, capture_output=True, timeout=10).stdout.strip()
        for label, function, timeout in CASES + GUARD_CASES:
            started = time.monotonic()
            result = subprocess.run(base + ['-U', 'authenticator'], input=request(function, timeout),
                                    text=True, capture_output=True, timeout=30)
            elapsed = time.monotonic() - started
            found = re.search(r'ERROR:\s+([0-9A-Z]{5}):', result.stderr)
            rows.append((label, found.group(1) if found else 'ok', elapsed))
    finally:
        if (data / 'postmaster.pid').exists():
            subprocess.run([str(pg_bin / 'pg_ctl'), '-D', str(data), 'stop', '-m', 'fast'],
                           capture_output=True, timeout=30)
        shutil.rmtree(root, ignore_errors=True)

    guard_rows = rows[len(CASES):]
    rows = rows[:len(CASES)]
    control = rows[0]
    control_ok = control[1] == '57014' and control[2] < 5.8
    cancelled_at_5 = [row[1] == '57014' and row[2] < 5.8 for row in rows[1:]]
    if not control_ok:
        verdict = 'INVALID (the control did not cancel at 5 s)'
    elif all(cancelled_at_5):
        verdict = 'WORKS: keep SET statement_timeout = \'5s\' on rebind_own_sync_session'
    else:
        verdict = 'DOES_NOT_WORK: keep S1 without the SET; the 8 s role timeout is the guard'
    guard_ok = all(row[1] == '57014' and 7.9 < row[2] < 8.8 for row in guard_rows)
    guard = ('HOLDS: the 8 s role timeout cancels a 9 s call at 8 s, below 10 s' if guard_ok
             else 'NOT SHOWN: a 9 s call was not cancelled at 8 s')
    lines = ['# S1 statement_timeout proof (PG16)', '', f'Server: {version}', '',
             '| case | result | elapsed s |', '|---|---|---|']
    lines += [f'| {label} | {state} | {elapsed:.2f} |' for label, state, elapsed in rows + guard_rows]
    lines += ['', f'Verdict: **{verdict}**', '', f'Role timeout guard: **{guard}**', '']
    report = '\n'.join(lines)
    print(report)
    if args.out:
        Path(args.out).write_text(report)
    return 0 if control_ok and guard_ok else 1


if __name__ == '__main__':
    raise SystemExit(main())
