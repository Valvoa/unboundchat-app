// SPDX-License-Identifier: MIT
import { PGlite } from "@electric-sql/pglite";

// Shared fixture for the admin console RPC contract tests. The tables mirror
// the production column snapshot (names and types) without constraints, so the
// admin migrations can be exercised in isolation.
export const adminMigrations = new URL("../../migrations/", import.meta.url);

export const adminRefreshMigrations = [
  "20260924110000_admin_activation_funnel.sql",
  "20260924110100_admin_subscription_summary.sql",
  "20260924110200_admin_costs_and_free_tier.sql",
  "20260924110300_admin_error_analytics.sql",
  "20260924110400_admin_legacy_rpcs_captured.sql",
  "20260924110500_admin_user_directory.sql",
  "20260924110600_admin_growth_analytics.sql",
  "20260924110700_admin_revenue_health.sql",
  "20260924110800_admin_ops_health.sql",
  "20260924111000_admin_customer_activity.sql",
];

const tables = `
  CREATE TABLE public.user_subscriptions (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id uuid,
    revenuecat_app_user_id text,
    plan_id text,
    is_pro boolean,
    subscription_started_at timestamp with time zone,
    subscription_expires_at timestamp with time zone,
    subscription_renewed_at timestamp with time zone,
    original_purchase_platform text,
    current_store text,
    status text,
    auto_renew_enabled boolean,
    has_promo_access boolean,
    promo_access_reason text,
    promo_access_expires_at timestamp with time zone,
    promo_granted_by text,
    promo_granted_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    trial_started_at timestamp with time zone,
    trial_expires_at timestamp with time zone,
    trial_platform text,
    billing_source text,
    billing_verified_at timestamp with time zone,
    revenuecat_product_id text,
    revenuecat_entitlement_id text,
    revenuecat_environment text,
    revenuecat_app_id text,
    revenuecat_observed_at_ms bigint,
    revenuecat_last_event_id text,
    revenuecat_last_event_at_ms bigint
  );
  CREATE TABLE public.user_sync_profiles (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    encryption_salt text,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    last_sync_at timestamp with time zone,
    device_count integer,
    sync_version integer,
    failed_decryption_attempts integer,
    is_deleted boolean NOT NULL DEFAULT false,
    encrypted_api_keys text,
    api_keys_nonce text,
    encrypted_model_settings text,
    model_settings_nonce text,
    encrypted_web_search_settings text,
    web_search_settings_nonce text,
    encrypted_title_gen_settings text,
    title_gen_settings_nonce text,
    encrypted_system_prompts text,
    system_prompts_nonce text,
    encrypted_chat_retention_settings text,
    chat_retention_settings_nonce text,
    verifier_ciphertext text,
    verifier_nonce text,
    reset_generation bigint,
    api_keys_revision bigint,
    model_settings_revision bigint,
    web_search_settings_revision bigint,
    title_gen_settings_revision bigint,
    system_prompts_revision bigint,
    chat_retention_settings_revision bigint
  );
  CREATE TABLE public.sync_conversations (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id uuid,
    sync_id text,
    encrypted_data text,
    nonce text,
    revision integer,
    is_deleted boolean NOT NULL DEFAULT false,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    base_revision integer,
    change_seq bigint
  );
  CREATE TABLE public.sync_messages (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id uuid,
    conversation_sync_id text,
    sync_id text,
    encrypted_data text,
    nonce text,
    revision integer,
    is_deleted boolean NOT NULL DEFAULT false,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    base_revision integer,
    change_seq bigint
  );
  CREATE TABLE public.sync_attachments (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id uuid,
    message_sync_id text,
    sync_id text,
    encrypted_metadata text,
    nonce text,
    storage_path text,
    file_size integer,
    is_deleted boolean NOT NULL DEFAULT false,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    revision integer,
    base_revision integer
  );
  CREATE TABLE public.sync_agent_runs (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id uuid,
    sync_id text,
    conversation_sync_id text,
    encrypted_data text,
    nonce text,
    is_deleted boolean NOT NULL DEFAULT false,
    revision bigint,
    base_revision bigint,
    change_seq bigint,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now()
  );
  CREATE TABLE public.user_milestones (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    device_id text,
    milestone text,
    reached_at timestamp with time zone,
    app_version text,
    platform text,
    os_version text,
    locale text,
    extra_data jsonb
  );
  CREATE TABLE public.daily_active_users (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    device_id text,
    active_date date,
    session_count integer,
    total_duration_seconds integer,
    messages_sent integer,
    app_version text,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now()
  );
  CREATE TABLE public.feature_usage (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    device_id text,
    feature_name text,
    usage_date date,
    usage_count integer,
    created_at timestamp with time zone DEFAULT now()
  );
  CREATE TABLE public.sync_cost_events (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id uuid,
    sync_id text,
    conversation_sync_id text,
    message_sync_id text,
    api_key_hash text,
    model_id text,
    cost double precision,
    search_cost double precision,
    prompt_tokens integer,
    completion_tokens integer,
    generation_id text,
    event_created_at timestamp with time zone,
    revision integer,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    change_seq bigint
  );
  CREATE TABLE public.free_tier_global_usage (
    usage_day date,
    request_count integer,
    estimated_cost_usd numeric,
    updated_at timestamp with time zone DEFAULT now(),
    reserved_cost_usd numeric
  );
  CREATE TABLE public.free_tier_request_reservations (
    request_id uuid,
    device_id text,
    client_hash text,
    usage_day date,
    reserved_cost_usd numeric,
    actual_cost_usd numeric,
    state text,
    created_at timestamp with time zone DEFAULT now(),
    settled_at timestamp with time zone,
    kind text,
    dispatch_started_at timestamp with time zone
  );
  CREATE TABLE public.free_tier_usage (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    device_id text,
    messages_used integer,
    total_cost_usd numeric,
    is_exhausted boolean,
    first_used_at timestamp with time zone,
    last_used_at timestamp with time zone,
    reserved_cost_usd numeric
  );
  CREATE TABLE public.free_tier_client_usage (
    client_hash text,
    messages_used integer,
    total_cost_usd numeric,
    is_exhausted boolean,
    first_used_at timestamp with time zone,
    last_used_at timestamp with time zone,
    reserved_cost_usd numeric
  );
  CREATE TABLE public.app_logs (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    created_at timestamp with time zone DEFAULT now(),
    level text,
    message text,
    error text,
    stack_trace text,
    device_id text,
    device_model text,
    os_version text,
    app_version text,
    extra_data jsonb,
    event text,
    error_code text,
    fields jsonb,
    stack_digest text,
    client_row_id uuid,
    session_id text
  );
  CREATE TABLE public.revenuecat_webhook_events (
    event_id text,
    event_timestamp_ms bigint,
    user_id uuid,
    app_id text,
    event_type text,
    outcome text,
    processed_at timestamp with time zone
  );
  CREATE TABLE public.user_devices (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id uuid,
    device_id text,
    device_name text,
    platform text,
    app_version text,
    is_active boolean,
    first_registered_at timestamp with time zone,
    last_active_at timestamp with time zone
  );
  CREATE TABLE public.developer_contacts (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    created_at timestamp with time zone DEFAULT now(),
    device_id text,
    user_id uuid,
    app_version text,
    platform text,
    os_version text,
    locale text,
    reason text,
    user_note text,
    provider text,
    model_id text,
    conversation_local_id bigint,
    message_local_id bigint,
    message_role text,
    message_status text,
    content_excerpt text,
    image_url text,
    logs text,
    metadata jsonb,
    session_id text
  );
  CREATE TABLE public.account_deletion_receipts (
    user_id uuid,
    capability_hash text,
    status text,
    created_at timestamp with time zone DEFAULT now(),
    completed_at timestamp with time zone,
    expires_at timestamp with time zone,
    operation_id uuid,
    caller_kind text,
    actor_user_id uuid,
    quiesce_until timestamp with time zone,
    attempt_count integer,
    last_error_code text,
    lease_token uuid,
    lease_expires_at timestamp with time zone,
    revenuecat_customer_ids jsonb,
    progress jsonb,
    updated_at timestamp with time zone DEFAULT now(),
    hermes_policy text,
    hermes_target_origin text,
    hermes_inventory_baseline_id text,
    hermes_verified boolean,
    hermes_inventory_version integer,
    hermes_expected_token_count bigint,
    hermes_expected_gateway_count bigint,
    hermes_started_at_ms bigint,
    hermes_verified_at_ms bigint
  );
  CREATE TABLE public.account_deletion_tombstones (
    user_id uuid,
    operation_id uuid,
    capability_hash text,
    caller_kind text,
    actor_user_id uuid,
    deleted_at timestamp with time zone,
    hermes_policy text,
    hermes_target_origin text,
    hermes_inventory_baseline_id text,
    hermes_verified boolean,
    hermes_inventory_version integer,
    hermes_expected_token_count bigint,
    hermes_expected_gateway_count bigint,
    hermes_started_at_ms bigint,
    hermes_verified_at_ms bigint
  );
  CREATE TABLE public.sync_entitlement_config (
    id boolean,
    apple_byok_free_sync_enabled boolean,
    apple_byok_free_sync_until timestamp with time zone,
    updated_at timestamp with time zone DEFAULT now()
  );
  CREATE TABLE public.telemetry_ingest_counters (
    scope text,
    day date,
    count integer
  );
  CREATE TABLE public.telemetry_runtime_state (
    key text,
    value jsonb,
    updated_at timestamp with time zone DEFAULT now()
  );
  CREATE TABLE public.ai_content_reports (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    created_at timestamp with time zone DEFAULT now(),
    device_id text,
    user_id uuid,
    app_version text,
    platform text,
    os_version text,
    locale text,
    reason text,
    user_note text,
    provider text,
    model_id text,
    conversation_local_id bigint,
    message_local_id bigint,
    message_role text,
    message_status text,
    content_excerpt text,
    image_url text,
    metadata jsonb
  );
  CREATE TABLE public.admin_operation_events (
    event_id uuid,
    operation_id uuid,
    actor_user_id uuid,
    action text,
    stage text,
    target_user_id uuid,
    target_ref text,
    error_code text,
    metadata jsonb,
    created_at timestamp with time zone DEFAULT now()
  );
`;

export async function createAdminFixture(
  options: { legacyDelete?: boolean } = {},
): Promise<PGlite> {
  const db = new PGlite();
  await db.waitReady;
  await db.exec("SET TIME ZONE 'UTC'");
  await db.exec(`
    CREATE ROLE anon;
    CREATE ROLE authenticated;
    CREATE ROLE service_role BYPASSRLS;
    CREATE SCHEMA auth;
    CREATE TABLE auth.users(
      id uuid PRIMARY KEY,
      email varchar(255),
      created_at timestamptz DEFAULT now(),
      last_sign_in_at timestamptz
    );
    CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT NULL::uuid $$;
    GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
    GRANT USAGE ON SCHEMA auth TO service_role;
  `);
  await db.exec(tables);
  if (options.legacyDelete) {
    await db.exec(`
      CREATE FUNCTION public.admin_delete_user_data(target_user_id uuid)
      RETURNS boolean LANGUAGE sql AS $$ SELECT true $$;
    `);
  }
  for (const file of adminRefreshMigrations) {
    await db.exec(await Deno.readTextFile(new URL(file, adminMigrations)));
  }
  return db;
}

export async function rpc<T>(
  db: PGlite,
  sql: string,
  params: unknown[] = [],
): Promise<T> {
  const result = await db.query<{ value: T }>(sql, params);
  return result.rows[0].value;
}
