-- SPDX-License-Identifier: MIT
-- Make strict mutable-row revision checking independently deployable.
--
-- This migration deliberately leaves strict_mutable_base_revision_enabled OFF.
-- The shipped queue can still derive base_revision = 0 from a local revision
-- of zero, preserve NULL for an attempted legacy UPDATE whose base is
-- unknowable, and wire any NULL queue base as -1. Enabling strict enforcement
-- before those UPDATE paths are eliminated would reject legitimate retries.
--
-- Adoption condition (falsifiable): enable this flag only after every supported
-- client guarantees that an UPDATE of an already-synced row reaches PostgREST
-- with base_revision >= 1 and _wireBaseRevision no longer falls back to -1 for
-- such UPDATE operations.
--
-- The existing legacy_null_base_revision_enabled flag remains the INSERT
-- compatibility gate used by sync_enforce_create_base_revision(). This narrower
-- flag changes only mutable UPDATE conflict handling.

ALTER TABLE public.sync_revision_rollout_config
  ADD COLUMN IF NOT EXISTS strict_mutable_base_revision_enabled BOOLEAN
    NOT NULL DEFAULT FALSE,
  ADD COLUMN IF NOT EXISTS strict_mutable_base_revision_enabled_at
    TIMESTAMPTZ;

CREATE OR REPLACE FUNCTION public.guard_strict_mutable_revision_rollout()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NOT OLD.strict_mutable_base_revision_enabled
     AND NEW.strict_mutable_base_revision_enabled THEN
    NEW.strict_mutable_base_revision_enabled_at := pg_catalog.now();
  ELSIF OLD.strict_mutable_base_revision_enabled
        AND NOT NEW.strict_mutable_base_revision_enabled THEN
    NEW.strict_mutable_base_revision_enabled_at := NULL;
  ELSIF OLD.strict_mutable_base_revision_enabled THEN
    NEW.strict_mutable_base_revision_enabled_at :=
      OLD.strict_mutable_base_revision_enabled_at;
  END IF;
  NEW.updated_at := pg_catalog.now();
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.guard_strict_mutable_revision_rollout()
  FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS guard_strict_mutable_revision_rollout
  ON public.sync_revision_rollout_config;
CREATE TRIGGER guard_strict_mutable_revision_rollout
BEFORE UPDATE OF strict_mutable_base_revision_enabled
ON public.sync_revision_rollout_config
FOR EACH ROW
EXECUTE FUNCTION public.guard_strict_mutable_revision_rollout();

CREATE OR REPLACE FUNCTION public.sync_apply_mutable_row_invariants()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  old_revision INTEGER;
  legacy_null_base_revision_enabled BOOLEAN;
  strict_mutable_base_revision_enabled BOOLEAN;
  epoch_version INTEGER;
BEGIN
  IF TG_OP = 'INSERT' THEN
    NEW.is_deleted := COALESCE(NEW.is_deleted, FALSE);
    NEW.revision := 1;
    NEW.created_at := COALESCE(NEW.created_at, pg_catalog.now());
    NEW.updated_at := pg_catalog.now();
    RETURN NEW;
  END IF;
  IF NEW.user_id IS DISTINCT FROM OLD.user_id THEN
    RAISE EXCEPTION 'sync row user_id is immutable' USING ERRCODE = '23514';
  END IF;
  IF NEW.sync_id IS DISTINCT FROM OLD.sync_id THEN
    RAISE EXCEPTION 'sync row sync_id is immutable' USING ERRCODE = '23514';
  END IF;
  IF pg_catalog.current_setting('unboundchat.sync_ciphertext_rewrap', TRUE)
     = 'true' THEN
    IF NOT public.is_sync_write_format_compatible(NEW.user_id) THEN
      RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'SYNC_MIGRATION_DENIED';
    END IF;
    NEW.is_deleted := OLD.is_deleted;
    NEW.revision := OLD.revision;
    NEW.base_revision := OLD.base_revision;
    NEW.created_at := OLD.created_at;
    NEW.updated_at := OLD.updated_at;
    RETURN NEW;
  END IF;
  IF pg_catalog.current_setting('unboundchat.sync_aad_server_cascade', TRUE)
     = 'true' THEN
    SELECT ciphertext_version INTO epoch_version
    FROM public.sync_account_ciphertext_epochs
    WHERE user_id = NEW.user_id AND migration_state = 'stable';
    IF epoch_version = 3 THEN
      NEW.is_deleted := COALESCE(NEW.is_deleted, OLD.is_deleted, FALSE);
      NEW.revision := OLD.revision;
      NEW.base_revision := OLD.base_revision;
      NEW.created_at := OLD.created_at;
      NEW.updated_at := pg_catalog.now();
      RETURN NEW;
    END IF;
  END IF;
  SELECT ciphertext_version +
    CASE WHEN migration_state = 'migrating' THEN 1 ELSE 0 END
  INTO epoch_version
  FROM public.sync_account_ciphertext_epochs
  WHERE user_id = NEW.user_id;

  old_revision := GREATEST(COALESCE(OLD.revision, 1), 1);
  IF NEW.base_revision IS NULL
     OR NEW.base_revision < 1
     OR (
       OLD.base_revision = -1
       AND NEW.base_revision = OLD.base_revision
     ) THEN
    SELECT
      config.legacy_null_base_revision_enabled,
      config.strict_mutable_base_revision_enabled
    INTO
      legacy_null_base_revision_enabled,
      strict_mutable_base_revision_enabled
    FROM public.sync_revision_rollout_config AS config
    WHERE config.singleton = TRUE;

    IF COALESCE(strict_mutable_base_revision_enabled, FALSE) THEN
      RAISE EXCEPTION USING
        ERRCODE = '40001', MESSAGE = 'SYNC_REVISION_CONFLICT',
        DETAIL = pg_catalog.format(
          'table=%s stored_revision=%s base_revision=%s',
          TG_TABLE_NAME,
          old_revision,
          COALESCE(NEW.base_revision::TEXT, 'NULL')
        );
    END IF;
    IF epoch_version >= 3
       OR COALESCE(legacy_null_base_revision_enabled, FALSE) = FALSE THEN
      RAISE EXCEPTION USING
        ERRCODE = '40001', MESSAGE = 'SYNC_BASE_REVISION_REQUIRED',
        DETAIL = pg_catalog.format(
          'table=%s stored_revision=%s', TG_TABLE_NAME, old_revision
        );
    END IF;
  ELSIF NEW.base_revision IS DISTINCT FROM old_revision THEN
    RAISE EXCEPTION USING
      ERRCODE = '40001', MESSAGE = 'SYNC_REVISION_CONFLICT',
      DETAIL = pg_catalog.format(
        'table=%s stored_revision=%s base_revision=%s',
        TG_TABLE_NAME, old_revision, NEW.base_revision
      );
  END IF;
  IF COALESCE(OLD.is_deleted, FALSE)
     AND NOT COALESCE(NEW.is_deleted, FALSE) THEN
    RAISE EXCEPTION USING
      ERRCODE = '40001', MESSAGE = 'SYNC_TOMBSTONE_CONFLICT',
      DETAIL = pg_catalog.format(
        'table=%s stored_revision=%s', TG_TABLE_NAME, old_revision
      );
  END IF;
  NEW.is_deleted := COALESCE(NEW.is_deleted, FALSE);
  NEW.revision := old_revision + 1;
  NEW.base_revision := NULL;
  NEW.created_at := OLD.created_at;
  NEW.updated_at := pg_catalog.now();
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.sync_apply_mutable_row_invariants()
  FROM PUBLIC, anon, authenticated;
