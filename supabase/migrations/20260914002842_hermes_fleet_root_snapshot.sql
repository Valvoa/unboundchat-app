-- SPDX-License-Identifier: MIT
-- Private metadata read, outside Durable Object PITR. A complete database root
-- snapshot is not a namespace baseline, provider inventory or deletion proof.
BEGIN;

CREATE OR REPLACE FUNCTION public.read_hermes_fleet_root_snapshot(
  p_operation_id UUID,
  p_target_binding_hash TEXT,
  p_plan_hash TEXT,
  p_expected_revision BIGINT,
  p_limit INTEGER DEFAULT 256
)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  operation public.hermes_fleet_operation_receipts%ROWTYPE;
  roots JSONB;
  result JSONB;
  root_count INTEGER;
BEGIN
  IF p_operation_id IS NULL
     OR p_target_binding_hash IS NULL
     OR p_target_binding_hash !~ '^[0-9a-f]{64}$'
     OR p_plan_hash IS NULL OR p_plan_hash !~ '^[0-9a-f]{64}$'
     OR p_expected_revision IS NULL
     OR p_expected_revision < 1 OR p_expected_revision > 9007199254740991
     OR p_limit IS NULL OR p_limit < 1 OR p_limit > 256 THEN
    RAISE EXCEPTION 'fleet_root_input_invalid' USING ERRCODE = '22023';
  END IF;

  -- STABLE uses the invoking statement's snapshot for this read and the union
  -- below. There is no cursor spanning independently changing Auth/deletion
  -- pages. A larger fleet requires an explicitly designed snapshot mechanism.
  SELECT * INTO operation
  FROM public.hermes_fleet_operation_receipts AS receipt
  WHERE receipt.operation_id = p_operation_id
    AND receipt.target_binding_hash = p_target_binding_hash
    AND receipt.plan_hash = p_plan_hash
    AND receipt.revision = p_expected_revision;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'fleet_root_binding_mismatch' USING ERRCODE = '22023';
  END IF;

  WITH auth_ids AS MATERIALIZED (
    SELECT id AS user_id FROM auth.users ORDER BY id LIMIT p_limit + 1
  ), receipt_ids AS MATERIALIZED (
    SELECT user_id FROM public.account_deletion_receipts
    ORDER BY user_id LIMIT p_limit + 1
  ), tombstone_ids AS MATERIALIZED (
    SELECT user_id FROM public.account_deletion_tombstones
    ORDER BY user_id LIMIT p_limit + 1
  ), root_ids AS (
    -- Each source is unique and index-ordered. If any source exceeds the
    -- budget, its first limit+1 roots already prove the union is too large.
    SELECT user_id FROM auth_ids
    UNION
    SELECT user_id FROM receipt_ids
    UNION
    SELECT user_id FROM tombstone_ids
  ), bounded AS (
    SELECT user_id FROM root_ids ORDER BY user_id LIMIT p_limit + 1
  ), metadata AS (
    SELECT root.user_id,
      pg_catalog.jsonb_build_object(
        'account_id', root.user_id,
        'auth_present', auth_user.id IS NOT NULL,
        'deletion_receipt', CASE WHEN deletion.user_id IS NULL THEN NULL ELSE
          pg_catalog.jsonb_build_object(
            'operation_id', deletion.operation_id,
            'status', deletion.status,
            'updated_at', deletion.updated_at,
            'hermes_policy', deletion.hermes_policy,
            'hermes_target_origin', deletion.hermes_target_origin,
            'hermes_inventory_baseline_id', deletion.hermes_inventory_baseline_id,
            'hermes_verified', deletion.hermes_verified,
            'hermes_inventory_version', deletion.hermes_inventory_version
          ) END,
        'deletion_tombstone', CASE WHEN tombstone.user_id IS NULL THEN NULL ELSE
          pg_catalog.jsonb_build_object(
            'operation_id', tombstone.operation_id,
            'deleted_at', tombstone.deleted_at,
            'hermes_policy', tombstone.hermes_policy,
            'hermes_target_origin', tombstone.hermes_target_origin,
            'hermes_inventory_baseline_id', tombstone.hermes_inventory_baseline_id,
            'hermes_verified', tombstone.hermes_verified,
            'hermes_inventory_version', tombstone.hermes_inventory_version
          ) END
      ) AS value
    FROM bounded AS root
    LEFT JOIN auth.users AS auth_user ON auth_user.id = root.user_id
    LEFT JOIN public.account_deletion_receipts AS deletion
      ON deletion.user_id = root.user_id
    LEFT JOIN public.account_deletion_tombstones AS tombstone
      ON tombstone.user_id = root.user_id
  )
  SELECT pg_catalog.count(*)::INTEGER,
    COALESCE(pg_catalog.jsonb_agg(value ORDER BY user_id), '[]'::JSONB)
  INTO root_count, roots FROM metadata;

  -- Never return a plausible partial root list or silently drop deleted users.
  IF root_count > p_limit OR pg_catalog.octet_length(roots::TEXT) > 32768 THEN
    RAISE EXCEPTION 'fleet_root_snapshot_limit' USING ERRCODE = '54000';
  END IF;
  result := pg_catalog.jsonb_build_object(
    'version', 1,
    'operation_id', operation.operation_id,
    'target_binding_hash', operation.target_binding_hash,
    'plan_hash', operation.plan_hash,
    'operation_revision', operation.revision,
    'observed_at', pg_catalog.statement_timestamp(),
    'root_read_complete', TRUE,
    'inventory_qualified', FALSE,
    'roots', roots
  );
  IF pg_catalog.octet_length(result::TEXT) > 32768 THEN
    RAISE EXCEPTION 'fleet_root_snapshot_limit' USING ERRCODE = '54000';
  END IF;
  RETURN result;
END;
$$;

REVOKE ALL ON FUNCTION public.read_hermes_fleet_root_snapshot(
  UUID, TEXT, TEXT, BIGINT, INTEGER
) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.read_hermes_fleet_root_snapshot(
  UUID, TEXT, TEXT, BIGINT, INTEGER
) TO service_role;

COMMIT;
