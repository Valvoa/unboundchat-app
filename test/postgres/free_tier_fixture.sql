-- SPDX-License-Identifier: MIT
-- Synthetic pre-accounting tables and local cron stubs; no live services.

    DO $$ BEGIN
      IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname='anon') THEN CREATE ROLE anon; END IF;
      IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname='authenticated') THEN CREATE ROLE authenticated; END IF;
      IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname='service_role') THEN CREATE ROLE service_role BYPASSRLS; END IF;
    END $$;
    CREATE SCHEMA cron;
    CREATE TABLE cron.job (
      jobid BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
      jobname TEXT NOT NULL,
      schedule TEXT NOT NULL,
      command TEXT NOT NULL
    );
    CREATE FUNCTION cron.schedule(
      p_jobname TEXT,
      p_schedule TEXT,
      p_command TEXT
    )
    RETURNS BIGINT
    LANGUAGE plpgsql
    AS $$
    DECLARE
      scheduled_jobid BIGINT;
    BEGIN
      INSERT INTO cron.job(jobname, schedule, command)
      VALUES (p_jobname, p_schedule, p_command)
      RETURNING jobid INTO scheduled_jobid;
      RETURN scheduled_jobid;
    END;
    $$;
    CREATE FUNCTION cron.unschedule(p_jobid BIGINT)
    RETURNS BOOLEAN
    LANGUAGE plpgsql
    AS $$
    BEGIN
      DELETE FROM cron.job WHERE jobid = p_jobid;
      RETURN FOUND;
    END;
    $$;
    CREATE TABLE public.free_tier_usage (
      id UUID DEFAULT gen_random_uuid() PRIMARY KEY,
      device_id TEXT NOT NULL UNIQUE,
      messages_used INTEGER NOT NULL DEFAULT 0,
      total_cost_usd NUMERIC NOT NULL DEFAULT 0,
      is_exhausted BOOLEAN NOT NULL DEFAULT FALSE,
      first_used_at TIMESTAMPTZ DEFAULT now(),
      last_used_at TIMESTAMPTZ DEFAULT now()
    );
    CREATE TABLE public.free_tier_client_usage (
      client_hash TEXT PRIMARY KEY,
      messages_used INTEGER NOT NULL DEFAULT 0,
      total_cost_usd NUMERIC NOT NULL DEFAULT 0,
      is_exhausted BOOLEAN NOT NULL DEFAULT FALSE,
      first_used_at TIMESTAMPTZ DEFAULT now(),
      last_used_at TIMESTAMPTZ DEFAULT now()
    );
    CREATE TABLE public.free_tier_global_usage (
      usage_day DATE PRIMARY KEY,
      request_count INTEGER NOT NULL DEFAULT 0 CHECK (request_count >= 0),
      estimated_cost_usd NUMERIC NOT NULL DEFAULT 0
        CHECK (estimated_cost_usd >= 0),
      updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
    );
    ALTER TABLE public.free_tier_usage ENABLE ROW LEVEL SECURITY;
    ALTER TABLE public.free_tier_client_usage ENABLE ROW LEVEL SECURITY;
    ALTER TABLE public.free_tier_global_usage ENABLE ROW LEVEL SECURITY;
    GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
    GRANT ALL ON public.free_tier_usage TO service_role;
    GRANT ALL ON public.free_tier_client_usage TO service_role;
    GRANT ALL ON public.free_tier_global_usage TO service_role;
