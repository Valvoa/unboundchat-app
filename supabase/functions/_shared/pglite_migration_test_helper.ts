// SPDX-License-Identifier: MIT
import { PGlite } from "@electric-sql/pglite";
import { pgcrypto } from "@electric-sql/pglite/contrib/pgcrypto";

const migrationsDir = new URL("../../migrations/", import.meta.url);

const PGLITE_PLATFORM_EXTENSION_SHIM = `
  -- Hosted GoTrue tables, shared by every full-chain fixture. Older tests
  -- may declare only id/user_id, so complete those shims in one place.
  DO $$ BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='authenticator') THEN
      CREATE ROLE authenticator;
    END IF;
  END $$;
  CREATE TABLE IF NOT EXISTS auth.sessions (
    id uuid PRIMARY KEY, user_id uuid REFERENCES auth.users(id) ON DELETE CASCADE
  );
  ALTER TABLE auth.sessions
    ADD COLUMN IF NOT EXISTS created_at timestamptz DEFAULT now(),
    ADD COLUMN IF NOT EXISTS updated_at timestamptz DEFAULT now(),
    ADD COLUMN IF NOT EXISTS not_after timestamptz,
    ADD COLUMN IF NOT EXISTS user_agent text;
  CREATE TABLE IF NOT EXISTS auth.refresh_tokens (
    session_id uuid REFERENCES auth.sessions(id) ON DELETE CASCADE
  );
  ALTER TABLE auth.users
    ADD COLUMN IF NOT EXISTS encrypted_password text,
    ADD COLUMN IF NOT EXISTS recovery_token text DEFAULT '',
    ADD COLUMN IF NOT EXISTS email_change text DEFAULT '',
    ADD COLUMN IF NOT EXISTS email_change_token_current text DEFAULT '',
    ADD COLUMN IF NOT EXISTS email_change_token_new text DEFAULT '',
    ADD COLUMN IF NOT EXISTS email_change_confirm_status smallint DEFAULT 0,
    ADD COLUMN IF NOT EXISTS phone text UNIQUE,
    ADD COLUMN IF NOT EXISTS phone_confirmed_at timestamptz,
    ADD COLUMN IF NOT EXISTS phone_change text DEFAULT '',
    ADD COLUMN IF NOT EXISTS phone_change_token text DEFAULT '';
  CREATE TABLE IF NOT EXISTS auth.identities (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
    provider text NOT NULL,
    provider_id text NOT NULL,
    identity_data jsonb NOT NULL,
    email text GENERATED ALWAYS AS (lower(identity_data ->> 'email')) STORED,
    UNIQUE (provider_id, provider)
  );
  CREATE TABLE IF NOT EXISTS auth.one_time_tokens (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE
  );
  CREATE TABLE IF NOT EXISTS auth.mfa_factors (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE
  );
  CREATE TABLE IF NOT EXISTS auth.flow_state (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(), user_id uuid
  );
  CREATE TABLE storage.migrations(id int);
  ALTER TABLE storage.migrations ENABLE ROW LEVEL SECURITY;

  CREATE SCHEMA IF NOT EXISTS cron;
  CREATE TABLE cron.job (
    jobid BIGSERIAL PRIMARY KEY,
    active BOOLEAN NOT NULL DEFAULT true,
    schedule TEXT,
    command TEXT,
    jobname TEXT UNIQUE
  );
  CREATE TABLE cron.job_run_details (
    runid BIGSERIAL PRIMARY KEY, jobid BIGINT, status TEXT,
    start_time TIMESTAMPTZ, end_time TIMESTAMPTZ
  );
  CREATE FUNCTION cron.schedule(job_name TEXT, schedule TEXT, command TEXT)
  RETURNS BIGINT LANGUAGE sql AS $$
    INSERT INTO cron.job (schedule, command, jobname)
    VALUES (schedule, command, job_name)
    ON CONFLICT (jobname) DO UPDATE
      SET schedule = EXCLUDED.schedule, command = EXCLUDED.command
    RETURNING jobid
  $$;
  CREATE FUNCTION cron.unschedule(job_name TEXT)
  RETURNS BOOLEAN LANGUAGE sql AS $$
    DELETE FROM cron.job WHERE jobname = job_name RETURNING TRUE
  $$;
  CREATE FUNCTION cron.unschedule(job_id BIGINT)
  RETURNS BOOLEAN LANGUAGE sql AS $$
    DELETE FROM cron.job WHERE jobid = job_id RETURNING TRUE
  $$;

  CREATE SCHEMA IF NOT EXISTS net;
  CREATE FUNCTION net.http_post(
    url TEXT,
    body JSONB DEFAULT '{}'::JSONB,
    params JSONB DEFAULT '{}'::JSONB,
    headers JSONB DEFAULT '{"Content-Type":"application/json"}'::JSONB,
    timeout_milliseconds INTEGER DEFAULT 1000
  ) RETURNS BIGINT LANGUAGE sql AS $$
    SELECT 1::BIGINT
  $$;
`;

const unsupportedExtensionSetups = [
  {
    sql: "CREATE EXTENSION IF NOT EXISTS pg_cron;",
    replacement: "-- pg_cron is supplied by the PGlite platform shim",
  },
  {
    sql: "CREATE EXTENSION IF NOT EXISTS pg_net;",
    replacement: "-- pg_net is supplied by the PGlite platform shim",
  },
] as const;

function pgliteMigrationSql(sql: string): string {
  let result = sql;
  for (const setup of unsupportedExtensionSetups) {
    result = result.replaceAll(setup.sql, setup.replacement);
  }
  return result;
}

function errorMessage(error: unknown): string {
  return error instanceof Error ? error.message : String(error);
}

export class PGliteMigrationError extends Error {
  constructor(
    readonly migration: string,
    executionError: unknown,
    rollbackError?: unknown,
  ) {
    const rollbackDetail = rollbackError === undefined
      ? ""
      : `; rollback also failed: ${errorMessage(rollbackError)}`;
    super(
      `${migration} failed: ${errorMessage(executionError)}${rollbackDetail}`,
      { cause: executionError },
    );
    this.name = "PGliteMigrationError";
  }
}

export async function createPGliteMigrationDatabase(
  supabasePlatformShim: string,
): Promise<PGlite> {
  const db = new PGlite({ extensions: { pgcrypto } });
  try {
    await db.waitReady;
    await db.exec("CREATE SCHEMA IF NOT EXISTS extensions");
    await db.exec(
      "CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA extensions",
    );
    await db.exec(supabasePlatformShim);
    await db.exec(PGLITE_PLATFORM_EXTENSION_SHIM);
    return db;
  } catch (error) {
    await db.close();
    throw error;
  }
}

export async function admitSyncResetBuild(db: PGlite) {
  const build = "1";
  const buildHeader = "x-unbound-app-build";
  function withBuildHeader(headers: Record<string, unknown>) {
    const merged = { ...headers };
    for (const name of Object.keys(merged)) {
      if (name.toLowerCase() === buildHeader) delete merged[name];
    }
    merged[buildHeader] = build;
    return merged;
  }

  await db.query(
    "UPDATE private.sync_reset_build_config SET minimum_build = $1 WHERE singleton",
    [build],
  );
  const { rows: [{ headers }] } = await db.query<
    { headers: Record<string, unknown> }
  >(`SELECT COALESCE(NULLIF(current_setting('request.headers', TRUE), '')::json,
    '{}'::json) AS headers`);
  await db.query("SELECT set_config('request.headers', $1, FALSE)", [
    JSON.stringify(withBuildHeader(headers)),
  ]);
  return withBuildHeader;
}

export async function pgliteMigrationFiles(): Promise<string[]> {
  const names: string[] = [];
  for await (const entry of Deno.readDir(migrationsDir)) {
    if (entry.isFile && entry.name.endsWith(".sql")) names.push(entry.name);
  }
  return names.sort();
}

export async function applyPGliteMigrationChain(
  db: PGlite,
): Promise<string[]> {
  const files = await pgliteMigrationFiles();
  for (const file of files) {
    const sql = pgliteMigrationSql(
      await Deno.readTextFile(new URL(file, migrationsDir)),
    );
    try {
      await db.exec(sql);
    } catch (executionError) {
      try {
        await db.exec("ROLLBACK");
      } catch (rollbackError) {
        throw new PGliteMigrationError(
          file,
          executionError,
          rollbackError,
        );
      }
      throw new PGliteMigrationError(file, executionError);
    }
  }
  return files;
}
