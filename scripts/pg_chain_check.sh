#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Apply every migration, in order, to a throwaway REAL PostgreSQL server.
#
# The PGlite chain test (supabase/functions/_shared/migration_chain_test.ts) is
# the fast gate and runs in CI-style test runs. This script exists because
# PGlite cannot reproduce two classes of defect:
#
#   1. transaction semantics -- PGlite's exec() wraps a multi-statement string
#      differently, so a bare LOCK TABLE outside a transaction block passes
#      there and fails on a real server (found exactly this: chatapp-... for
#      20260724140000_sync_change_seq_v2.sql).
#   2. multi-connection behaviour -- PGlite is single-connection, so it cannot
#      prove lock blocking, cross-backend visibility, or 40P01 retry.
#
# It needs no root: it downloads a user-space PostgreSQL build on first run.
#
#   ./scripts/pg_chain_check.sh              # autocommit (strictest)
#   ./scripts/pg_chain_check.sh --txn        # each migration in one transaction
#   ./scripts/pg_chain_check.sh --keep       # leave the server running
#
# With --keep, the connection string is printed so concurrency tests can attach.

set -uo pipefail

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PG_VERSION="${PG_VERSION:-16.4.0}"
# Only this version has a known digest: never execute an unverified download.
PG_JAR_SHA256_16_4_0="14a5cf546aee7d327a2f5b46be6c571f2f724a2b485c270d46f3e44a1ac3df18"
PG_JAR_SHA256="${PG_JAR_SHA256:-}"
if [ "$PG_VERSION" = "16.4.0" ]; then
  PG_JAR_SHA256="${PG_JAR_SHA256:-$PG_JAR_SHA256_16_4_0}"
fi
PG_JAR_URL="https://repo1.maven.org/maven2/io/zonky/test/postgres/embedded-postgres-binaries-linux-amd64/$PG_VERSION/embedded-postgres-binaries-linux-amd64-$PG_VERSION.jar"
if [[ ! "$PG_JAR_SHA256" =~ ^[[:xdigit:]]{64}$ ]]; then
  echo "No valid SHA-256 for $PG_JAR_URL; set PG_JAR_SHA256=<sha> or add a checksum for this version." >&2
  exit 1
fi
PGROOT="${PGROOT:-$HOME/.local/opt/pgtest}"
PORT="${PG_CHAIN_PORT:-55432}"
WORK="$(mktemp -d /tmp/pgchain.XXXXXX)"   # short path: sockets cap at 107 bytes
PGDATA="$WORK/data"

SINGLE_TXN=0
KEEP=0
for arg in "$@"; do
  case "$arg" in
    --txn) SINGLE_TXN=1 ;;
    --keep) KEEP=1 ;;
    *) echo "unknown option: $arg" >&2; exit 2 ;;
  esac
done

cleanup() {
  if [ "$KEEP" -eq 0 ]; then
    "$PGROOT/bin/pg_ctl" -D "$PGDATA" -m immediate stop >/dev/null 2>&1
    rm -rf "$WORK"
  fi
}
trap cleanup EXIT

if [ ! -x "$PGROOT/bin/postgres" ]; then
  echo "==> fetching user-space PostgreSQL $PG_VERSION (no root needed)"
  jar="$WORK/pg.jar"
  curl -fsSL -o "$jar" \
    "$PG_JAR_URL" \
    || { echo "failed to download PostgreSQL binaries" >&2; exit 1; }
  echo "$PG_JAR_SHA256  $jar" | sha256sum --check --strict \
    || { echo "PostgreSQL binaries failed checksum verification" >&2; exit 1; }
  mkdir -p "$WORK/x" "$PGROOT"
  (cd "$WORK/x" && unzip -oq "$jar")
  tar -xJf "$WORK/x"/postgres-linux-*.txz -C "$PGROOT"
fi

PSQL_BIN="$(command -v psql || true)"
[ -n "$PSQL_BIN" ] || { echo "psql client not found on PATH" >&2; exit 1; }
PSQL="$PSQL_BIN -h 127.0.0.1 -p $PORT -U postgres -v ON_ERROR_STOP=1 -q"

echo "==> initdb"
"$PGROOT/bin/initdb" -D "$PGDATA" -U postgres --auth=trust -E UTF8 >/dev/null 2>&1 \
  || { echo "initdb failed" >&2; exit 1; }

echo "==> starting server on 127.0.0.1:$PORT"
"$PGROOT/bin/pg_ctl" -D "$PGDATA" \
  -o "-k $WORK -h 127.0.0.1 -p $PORT -c max_connections=30" \
  -l "$WORK/pg.log" -w start >/dev/null 2>&1 \
  || { echo "server failed to start:" >&2; tail -20 "$WORK/pg.log" >&2; exit 1; }

$PSQL -c "CREATE DATABASE chain;" >/dev/null 2>&1

# Supabase PLATFORM only. Deliberately creates NO table in public -- anything
# missing there is a real chain defect, not a harness gap. Mirrors the shim in
# supabase/functions/_shared/migration_chain_test.ts; keep the two in step.
$PSQL -d chain >/dev/null 2>&1 <<'SQL'
CREATE ROLE anon; CREATE ROLE authenticated; CREATE ROLE service_role;
CREATE ROLE authenticator; CREATE ROLE supabase_admin;
CREATE SCHEMA auth; CREATE SCHEMA extensions; CREATE SCHEMA storage;
CREATE SCHEMA graphql_public; CREATE SCHEMA cron;
CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA extensions;
CREATE TABLE auth.users (id UUID PRIMARY KEY, email TEXT,
  raw_user_meta_data JSONB DEFAULT '{}'::JSONB, created_at TIMESTAMPTZ DEFAULT now());
CREATE FUNCTION auth.uid() RETURNS UUID LANGUAGE sql STABLE AS
  $$ SELECT NULLIF(current_setting('request.jwt.claim.sub', TRUE), '')::UUID $$;
CREATE FUNCTION auth.role() RETURNS TEXT LANGUAGE sql STABLE AS
  $$ SELECT NULLIF(current_setting('request.jwt.claim.role', TRUE), '') $$;
CREATE FUNCTION auth.jwt() RETURNS JSONB LANGUAGE sql STABLE AS
  $$ SELECT COALESCE(NULLIF(current_setting('request.jwt.claims', TRUE), '')::JSONB, '{}'::JSONB) $$;
CREATE TABLE storage.objects (id UUID PRIMARY KEY DEFAULT extensions.gen_random_uuid(),
  bucket_id TEXT, name TEXT, owner UUID, created_at TIMESTAMPTZ DEFAULT now());
CREATE TABLE storage.buckets (id TEXT PRIMARY KEY, name TEXT);
CREATE FUNCTION storage.foldername(name TEXT) RETURNS TEXT[] LANGUAGE sql IMMUTABLE AS
  $$ SELECT string_to_array(name, '/') $$;
CREATE TABLE cron.job (jobid BIGSERIAL PRIMARY KEY, schedule TEXT, command TEXT,
  jobname TEXT UNIQUE);
CREATE FUNCTION cron.schedule(job_name TEXT, schedule TEXT, command TEXT)
RETURNS BIGINT LANGUAGE sql AS $$
  INSERT INTO cron.job (schedule, command, jobname) VALUES (schedule, command, job_name)
  ON CONFLICT (jobname) DO UPDATE SET schedule = EXCLUDED.schedule RETURNING jobid $$;
CREATE FUNCTION cron.unschedule(job_name TEXT) RETURNS BOOLEAN LANGUAGE sql AS
  $$ DELETE FROM cron.job WHERE jobname = job_name RETURNING TRUE $$;
SQL

mode="autocommit"; txn_flag=""
if [ "$SINGLE_TXN" -eq 1 ]; then mode="single-transaction"; txn_flag="-1"; fi
echo "==> applying migrations ($mode)"

ok=0; failed=0
for f in "$PROJECT_ROOT"/supabase/migrations/*.sql; do
  if $PSQL -d chain $txn_flag -f "$f" >/dev/null 2>"$WORK/err"; then
    ok=$((ok + 1))
  else
    failed=$((failed + 1))
    echo "  FAILED $(basename "$f")"
    grep -m2 -E "ERROR|DETAIL" "$WORK/err" | sed 's/^/      /'
  fi
done

echo
echo "==> applied $ok, failed $failed (of $((ok + failed))) on $("$PGROOT/bin/postgres" --version)"
echo "    pg_cron is unavailable in this build; a failure naming it is environmental."

if [ "$KEEP" -eq 1 ]; then
  echo
  echo "server left running (--keep):"
  echo "  postgres://postgres@127.0.0.1:$PORT/chain"
  echo "  stop with: $PGROOT/bin/pg_ctl -D $PGDATA -m immediate stop && rm -rf $WORK"
fi

[ "$failed" -eq 0 ]
