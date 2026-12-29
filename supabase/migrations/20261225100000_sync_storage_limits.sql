-- SPDX-License-Identifier: MIT
-- One storage limit per Cloud Sync account. This is a fuse, not a balance:
-- size at the last recount + everything written since must stay within the limit.
-- Deletes subtract nothing; the recount finds the space they freed. The recount
-- runs from cron, because a refusal rolls back all its own transaction did.
-- Reads and downloads are never refused. Stop refusing without a release:
--   UPDATE private.sync_storage_limits SET enforced = FALSE;
-- Raise one account: set limit_bytes / limit_file_bytes in its usage row.
BEGIN;
SET LOCAL lock_timeout = '500ms';
-- Lock every client table this migration changes at once and without waiting. If
-- one is busy, let go of all and retry. Nothing below locks another client table,
-- so this migration never waits for a client while it holds one up.
DO $$
BEGIN
  FOR attempt IN 1..100 LOOP
    BEGIN
      LOCK TABLE auth.users, public.sync_folders, public.sync_conversations,
        public.sync_messages, public.sync_tool_data, public.sync_agent_memories,
        public.sync_agent_runs, public.sync_agent_skills, public.sync_agent_skill_files,
        public.sync_conversation_preferences, public.sync_tasks, public.sync_workspace_files,
        public.sync_attachments, public.sync_cost_events, public.user_sync_profiles
        IN SHARE ROW EXCLUSIVE MODE NOWAIT;
      RETURN;
    EXCEPTION WHEN lock_not_available THEN PERFORM pg_catalog.pg_sleep(0.2);
    END;
  END LOOP;
  RAISE EXCEPTION USING ERRCODE = '55P03', MESSAGE = 'sync tables stayed busy, run again';
END $$;

CREATE TABLE private.sync_storage_limits (
  singleton BOOLEAN PRIMARY KEY DEFAULT TRUE CHECK (singleton),
  max_bytes BIGINT NOT NULL, max_file_bytes BIGINT NOT NULL,
  enforced BOOLEAN NOT NULL DEFAULT TRUE
);
-- Far above what an ordinary account stores: 1.5 GiB and 15 GB.
INSERT INTO private.sync_storage_limits (max_bytes, max_file_bytes)
VALUES (1610612736, 15000000000);
CREATE TABLE private.sync_storage_usage (
  user_id UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  counted_bytes BIGINT NOT NULL DEFAULT 0, written_bytes BIGINT NOT NULL DEFAULT 0,
  counted_files BIGINT NOT NULL DEFAULT 0, written_files BIGINT NOT NULL DEFAULT 0,
  counted_at TIMESTAMPTZ, limit_bytes BIGINT, limit_file_bytes BIGINT
);
ALTER TABLE private.sync_storage_limits ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.sync_storage_usage ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.sync_storage_limits, private.sync_storage_usage
  FROM PUBLIC, anon, authenticated, service_role;

-- SQL text for one row's owner, deletion mark and size. pg_column_size reads the
-- stored size without fetching the value; 256 stands for the row and its indexes.
CREATE FUNCTION private.sync_storage_row_sql(
  p_table NAME, OUT owner_sql TEXT, OUT deleted_sql TEXT, OUT bytes_sql TEXT
) LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT CASE WHEN p_table = 'user_sync_profiles' THEN 'id' ELSE 'user_id' END,
    CASE WHEN pg_catalog.bool_or(attname = 'is_deleted') THEN 'is_deleted IS TRUE' ELSE 'FALSE' END,
    '256' || pg_catalog.string_agg(
      pg_catalog.format(' + COALESCE(pg_catalog.pg_column_size(%I), 0)', attname), '')
  FROM pg_catalog.pg_attribute
  WHERE attrelid = pg_catalog.format('public.%I', p_table)::pg_catalog.regclass
    AND attnum > 0 AND NOT attisdropped;
$$;

-- The log line survives the rollback. It names no account and no content.
CREATE FUNCTION private.refuse_sync_storage(p_kind TEXT) RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE enforced BOOLEAN;
BEGIN
  SELECT l.enforced INTO STRICT enforced FROM private.sync_storage_limits AS l;
  RAISE LOG 'sync.storage_limit.blocked kind=% enforced=%', p_kind, enforced;
  IF enforced THEN
    -- Released apps show 42501 as a denied write and keep local data and queue.
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'sync_storage_limit_reached';
  END IF;
END $$;

-- The row lock of this upsert puts two devices of one account in line.
CREATE FUNCTION private.add_sync_storage(
  p_owner UUID, p_bytes BIGINT, p_file_bytes BIGINT, p_only_deletes BOOLEAN
) RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE used private.sync_storage_usage; allowed private.sync_storage_limits;
BEGIN
  INSERT INTO private.sync_storage_usage AS u (user_id, written_bytes, written_files)
  SELECT id, p_bytes, p_file_bytes FROM auth.users WHERE id = p_owner
  ON CONFLICT (user_id) DO UPDATE SET
    written_bytes = u.written_bytes + EXCLUDED.written_bytes,
    written_files = u.written_files + EXCLUDED.written_files
  RETURNING * INTO used;
  SELECT * INTO STRICT allowed FROM private.sync_storage_limits;
  -- A row marked deleted keeps its ciphertext. Marking all of a full account adds
  -- its size once more: twice the limit lets deletes through and still bounds them.
  IF (p_bytes > 0 AND used.counted_bytes + used.written_bytes
      > COALESCE(used.limit_bytes, allowed.max_bytes) * CASE WHEN p_only_deletes THEN 2 ELSE 1 END)
    OR (p_file_bytes > 0 AND used.counted_files + used.written_files
      > COALESCE(used.limit_file_bytes, allowed.max_file_bytes))
  THEN
    PERFORM private.refuse_sync_storage(CASE WHEN p_file_bytes > 0 THEN 'files' ELSE 'rows' END);
  END IF;
END $$;

CREATE FUNCTION private.guard_sync_storage() RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE source RECORD; part RECORD;
BEGIN
  source := private.sync_storage_row_sql(TG_TABLE_NAME);
  FOR part IN EXECUTE pg_catalog.format(
    'SELECT %s AS owner_id, sum(%s)::BIGINT AS bytes, bool_and(%s) AS only_deletes'
    ' FROM new_rows GROUP BY 1 ORDER BY 1', source.owner_sql, source.bytes_sql, source.deleted_sql)
  LOOP
    -- An account has one profile row with a size limit of its own, so a full
    -- account can still wipe, reset and count wrong passphrases.
    IF TG_TABLE_NAME <> 'user_sync_profiles' THEN
      PERFORM private.add_sync_storage(part.owner_id, part.bytes, 0, part.only_deletes);
    ELSIF part.bytes > 16777216 THEN
      PERFORM private.refuse_sync_storage('profile');
    END IF;
  END LOOP;
  RETURN NULL;
END $$;

-- Recounts one account, each at most every 10 minutes: above 80 percent of a limit,
-- or with less than 100 MB left, so that one upload (70 MB at most) always fits
-- into what an account not due has left.
-- Its row lock holds that account's writers, so no write is missed. Random order
-- keeps one failing account from blocking the rest.
CREATE FUNCTION private.recount_sync_storage() RETURNS UUID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE owner_id UUID; source RECORD; part BIGINT; total BIGINT := 0; files BIGINT; tab NAME;
BEGIN
  SELECT u.user_id INTO owner_id
  FROM private.sync_storage_usage AS u CROSS JOIN private.sync_storage_limits AS l
  WHERE (u.counted_bytes + u.written_bytes > LEAST(0.8 * COALESCE(u.limit_bytes, l.max_bytes),
      COALESCE(u.limit_bytes, l.max_bytes) - 100000000)
    OR u.counted_files + u.written_files > LEAST(0.8 * COALESCE(u.limit_file_bytes, l.max_file_bytes),
      COALESCE(u.limit_file_bytes, l.max_file_bytes) - 100000000))
    AND (u.counted_at IS NULL OR u.counted_at < pg_catalog.now() - INTERVAL '10 minutes')
  ORDER BY pg_catalog.random() LIMIT 1 FOR UPDATE OF u SKIP LOCKED;
  IF NOT FOUND THEN RETURN NULL; END IF;
  FOR tab IN SELECT c.relname FROM pg_catalog.pg_trigger AS t
    JOIN pg_catalog.pg_class AS c ON c.oid = t.tgrelid WHERE t.tgname = 'sync_storage_insert'
      AND c.relname <> 'user_sync_profiles'
  LOOP
    source := private.sync_storage_row_sql(tab);
    EXECUTE pg_catalog.format('SELECT sum(%s)::BIGINT FROM public.%I WHERE %I = $1',
      source.bytes_sql, tab, source.owner_sql) INTO part USING owner_id;
    total := total + COALESCE(part, 0);
  END LOOP;
  -- A reservation settles a day after its file is erased, too late for uploads that
  -- failed. After six hours a successful erase by the cleanup job is enough.
  SELECT COALESCE(sum(r.size_bytes), 0) INTO files FROM public.sync_blob_upload_reservations AS r
  WHERE r.user_id = owner_id AND r.settled_at IS NULL AND NOT (r.claimed_at IS NOT NULL
    AND r.signed_until < pg_catalog.now() - INTERVAL '6 hours'
    AND EXISTS (SELECT 1 FROM public.sync_blob_cleanup_jobs AS j
      WHERE j.user_id = r.user_id AND j.storage_key = r.storage_key
        AND j.attempt_count > 0 AND j.last_error IS NULL));
  UPDATE private.sync_storage_usage SET counted_bytes = total, written_bytes = 0,
    counted_files = files, written_files = 0, counted_at = pg_catalog.now()
  WHERE user_id = owner_id;
  RAISE LOG 'sync.storage_limit.recounted bytes=% file_bytes=%', total, files;
  RETURN owner_id;
END $$;

-- The upload function passes the length it signs into the address; the storage
-- service rejects a body of any other length. 69905103 is its MAX_UPLOAD_BYTES.
CREATE FUNCTION public.reserve_own_sync_blob_upload_sized(
  p_storage_key TEXT, p_logical_key TEXT, p_reset_generation BIGINT, p_content_length BIGINT
) RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE reservation JSONB;
BEGIN
  IF p_content_length IS NULL OR p_content_length NOT BETWEEN 0 AND 69905103 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'sync_blob_length_invalid';
  END IF;
  reservation := public.reserve_own_sync_blob_upload(p_storage_key, p_logical_key, p_reset_generation);
  UPDATE public.sync_blob_upload_reservations
  SET size_bytes = GREATEST(COALESCE(size_bytes, 0), p_content_length)
  WHERE user_id = auth.uid() AND storage_key = p_storage_key;
  PERFORM private.add_sync_storage(auth.uid(), 0, p_content_length, FALSE);
  RETURN reservation;
END $$;

-- Every table a client can fill through Cloud Sync.
DO $$
DECLARE tab TEXT; op TEXT;
BEGIN
  FOREACH tab IN ARRAY ARRAY['sync_folders', 'sync_conversations', 'sync_messages',
    'sync_tool_data', 'sync_agent_memories', 'sync_agent_runs', 'sync_agent_skills',
    'sync_agent_skill_files', 'sync_conversation_preferences', 'sync_tasks',
    'sync_workspace_files', 'sync_attachments', 'sync_cost_events', 'user_sync_profiles']
  LOOP
    FOREACH op IN ARRAY ARRAY['insert', 'update'] LOOP
      EXECUTE pg_catalog.format('CREATE TRIGGER %I AFTER %s ON public.%I'
        ' REFERENCING NEW TABLE AS new_rows FOR EACH STATEMENT'
        ' EXECUTE FUNCTION private.guard_sync_storage()', 'sync_storage_' || op, op, tab);
    END LOOP;
  END LOOP;
END $$;
REVOKE ALL ON FUNCTION private.sync_storage_row_sql(NAME), private.guard_sync_storage(),
  private.add_sync_storage(UUID, BIGINT, BIGINT, BOOLEAN), private.recount_sync_storage(),
  private.refuse_sync_storage(TEXT),
  public.reserve_own_sync_blob_upload_sized(TEXT, TEXT, BIGINT, BIGINT)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.reserve_own_sync_blob_upload_sized(TEXT, TEXT, BIGINT, BIGINT)
  TO authenticated;
SELECT cron.schedule('unboundchat-sync-storage-recount-v1', '* * * * *',
  'SELECT private.recount_sync_storage()');
NOTIFY pgrst, 'reload schema';
COMMIT;
