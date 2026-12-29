// SPDX-License-Identifier: MIT
import { MAX_RETAINED_EVENTS } from "../retained-history";

interface GatewaySchemaHost {
  storage: Pick<DurableObjectStorage, "sql" | "kv">;
  mutateSql<T extends Record<string, SqlStorageValue>>(
    query: string, ...bindings: SqlStorageValue[]
  ): SqlStorageCursor<T> & { readonly affectedRows: number };
  commitAlarmMutation<T>(work: () => T): T;
  backfillPushDeliveries(now: number): void;
  markSchemaReady(): void;
}

// SHA-256("unboundchat:gateway-push-failure-coverage:fresh-v15").
export const PUSH_FAILURE_CREATION_QUALIFICATION_REF =
  "5fb0398dbc1f7bf2d0e276600b2b40fa1c289d41811c9197d068f6a45c4a56df";

export const GATEWAY_PAYLOAD_TABLES = [
  "retention_push_counts",
  "retention_admission",
  "retention_push_supersessions",
  "retention_push_backfills",
  "retention_deleted_channels",
  "history_gap_counts",
  "retention_cleanup",
  "active_event_refs",
  "dispatch_fairness",
  "media_links",
  "media_actions",
  "media_objects",
  "media_object_writes",
  "event_recipients",
  "push_dispatches",
  "push_deliveries",
  "device_push_registrations",
  "push_provider_admission",
  "push_terminal_failure_state",
  "push_failure_coverage",
  "app_prompts",
  "app_prompt_answers",
  "app_control_actions",
  "outbound_requests",
  "user_submissions",
  "app_events",
  "inbound_queue",
  "messages",
  "devices",
  "channels",
  "rate_windows",
  "gateway_meta",
  "relay_conversations",
  "conversation_bucket_usage",
  "conversation_dispatch_cursors",
  "retained_usage",
  "retained_totals",
] as const;

const MEDIA_WRITE_COLUMNS_SQL = `(
      write_id TEXT PRIMARY KEY,
      media_id TEXT NOT NULL,
      r2_key TEXT NOT NULL,
      write_kind TEXT NOT NULL CHECK (write_kind IN ('INITIAL_MARKER','PAYLOAD','TERMINAL_MARKER','ROTATION_PAYLOAD')),
      state TEXT NOT NULL CHECK (state IN ('PREPARED','IN_PROGRESS','SETTLED','WRITE_UNKNOWN','CONDITION_FAILED')),
      condition_etag TEXT,
      result_etag TEXT,
      result_size INTEGER,
      writer_may_exist INTEGER NOT NULL CHECK (writer_may_exist IN (0,1)),
      qualification_id TEXT NOT NULL,
      lifecycle_revision INTEGER NOT NULL,
      object_revision INTEGER NOT NULL,
      created_at INTEGER NOT NULL,
      settled_at INTEGER
    )`;

export class GatewaySchema {
  constructor(private readonly host: GatewaySchemaHost) {}

  private get ctx(): GatewaySchemaHost { return this.host; }

  migrateSql(freshDatabase: boolean): void {
    const sql = this.ctx.storage.sql;
    sql.exec(`CREATE TABLE IF NOT EXISTS _sql_schema_migrations (
      version INTEGER PRIMARY KEY,
      applied_at INTEGER NOT NULL
    )`);
    const version = sql
      .exec<{ version: number }>(
        "SELECT COALESCE(MAX(version), 0) AS version FROM _sql_schema_migrations",
      )
      .one().version;
    if (!Number.isSafeInteger(version) || version > 19) {
      throw new Error("unsupported_gateway_schema");
    }
    if (
      version >= 13 &&
      !GATEWAY_PAYLOAD_TABLES.every((table) =>
        (table === "retention_push_counts" && (!tableExists(sql,"retention_cleanup") || sql.exec<{version:number}>("SELECT version FROM retention_cleanup WHERE singleton=1").one().version === 1)) ||
        (!tableExists(sql,"retention_cleanup") && ["retention_cleanup", "history_gap_counts", "retention_deleted_channels", "retention_push_backfills", "retention_push_supersessions"].includes(table)) ||
        (version < 19 && ["relay_conversations","conversation_bucket_usage","conversation_dispatch_cursors"].includes(table)) ||
        (version < 17 && ["active_event_refs","dispatch_fairness","retained_usage","retained_totals"].includes(table)) ||
        (version < 15 &&
          (table === "push_terminal_failure_state" ||
            table === "push_failure_coverage")) ||
        tableExists(sql, table)
      )
    ) {
      throw new Error("unsupported_fingerprint_schema");
    }
    if (version >= 5) {
      this.addDevicePushColumns();
      this.createDevicePushRegistrationsTable();
      this.createPushDeliveriesTable();
      this.createPushProviderAdmissionTable();
      if (version === 5) {
        this.ctx.backfillPushDeliveries(Date.now());
        sql.exec(
          "INSERT INTO _sql_schema_migrations (version, applied_at) VALUES (?, ?)",
          6,
          Date.now(),
        );
      }
      this.addGatewayTombstoneColumns();
      if (version < 7) {
        sql.exec(
          "INSERT INTO _sql_schema_migrations (version, applied_at) VALUES (?, ?)",
          7,
          Date.now(),
        );
      }
      this.addDeviceCapabilityColumns();
      if (version < 8) {
        sql.exec(
          "INSERT INTO _sql_schema_migrations (version, applied_at) VALUES (?, ?)",
          8,
          Date.now(),
        );
      }
      if (version < 9) {
        sql.exec(
          "INSERT INTO _sql_schema_migrations (version, applied_at) VALUES (?, ?)",
          9,
          Date.now(),
        );
      }
      this.createControlsTables();
      this.createPushFailureEvidenceTables(false);
      this.ctx.markSchemaReady();
      return;
    }
    if (version === 4) {
      this.addDevicePushColumns();
      this.createDevicePushRegistrationsTable();
      sql.exec(
        "INSERT INTO _sql_schema_migrations (version, applied_at) VALUES (?, ?)",
        5,
        Date.now(),
      );
      this.createPushDeliveriesTable();
      sql.exec(
        "INSERT INTO _sql_schema_migrations (version, applied_at) VALUES (?, ?)",
        6,
        Date.now(),
      );
      this.addGatewayTombstoneColumns();
      sql.exec(
        "INSERT INTO _sql_schema_migrations (version, applied_at) VALUES (?, ?)",
        7,
        Date.now(),
      );
      this.addDeviceCapabilityColumns();
      sql.exec(
        "INSERT INTO _sql_schema_migrations (version, applied_at) VALUES (?, ?)",
        8,
        Date.now(),
      );
      this.createPushProviderAdmissionTable();
      sql.exec(
        "INSERT INTO _sql_schema_migrations (version, applied_at) VALUES (?, ?)",
        9,
        Date.now(),
      );
      this.createControlsTables();
      this.createPushFailureEvidenceTables(false);
      this.ctx.markSchemaReady();
      return;
    }
    if (version === 3) {
      sql.exec(
        "ALTER TABLE gateway_meta ADD COLUMN hermes_socket_nonce TEXT NOT NULL DEFAULT ''",
      );
      sql.exec(
        "ALTER TABLE devices ADD COLUMN app_socket_nonce TEXT NOT NULL DEFAULT ''",
      );
      sql.exec(
        "INSERT INTO _sql_schema_migrations (version, applied_at) VALUES (?, ?)",
        4,
        Date.now(),
      );
      this.addDevicePushColumns();
      this.createDevicePushRegistrationsTable();
      sql.exec(
        "INSERT INTO _sql_schema_migrations (version, applied_at) VALUES (?, ?)",
        5,
        Date.now(),
      );
      this.createPushDeliveriesTable();
      sql.exec(
        "INSERT INTO _sql_schema_migrations (version, applied_at) VALUES (?, ?)",
        6,
        Date.now(),
      );
      this.addGatewayTombstoneColumns();
      sql.exec(
        "INSERT INTO _sql_schema_migrations (version, applied_at) VALUES (?, ?)",
        7,
        Date.now(),
      );
      this.addDeviceCapabilityColumns();
      sql.exec(
        "INSERT INTO _sql_schema_migrations (version, applied_at) VALUES (?, ?)",
        8,
        Date.now(),
      );
      this.createPushProviderAdmissionTable();
      sql.exec(
        "INSERT INTO _sql_schema_migrations (version, applied_at) VALUES (?, ?)",
        9,
        Date.now(),
      );
      this.createControlsTables();
      this.createPushFailureEvidenceTables(false);
      this.ctx.markSchemaReady();
      return;
    }

    // The spike was local-only. Its plaintext tables are intentionally dropped
    // instead of being copied into the first production content schema.
    for (const table of [
      "event_recipients",
      "push_dispatches",
      "push_deliveries",
      "device_push_registrations",
      "push_provider_admission",
      "app_prompts",
      "app_prompt_answers",
      "app_control_actions",
      "outbound_requests",
      "user_submissions",
      "app_events",
      "inbound_queue",
      "messages",
      "devices",
      "channels",
      "gateway_meta",
      "rate_windows",
      "gateway_tombstones",
    ]) {
      sql.exec(`DROP TABLE IF EXISTS ${table}`);
    }
    sql.exec(`CREATE TABLE gateway_meta (
      singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
      account_id TEXT NOT NULL,
      account_generation TEXT NOT NULL,
      gateway_id TEXT NOT NULL UNIQUE,
      gateway_generation TEXT NOT NULL,
      activation_id TEXT NOT NULL,
      credential_nonce BLOB NOT NULL,
      credential_ciphertext BLOB NOT NULL,
      credential_revision INTEGER NOT NULL,
      first_device_registered INTEGER NOT NULL DEFAULT 0,
      state TEXT NOT NULL CHECK (state IN ('PREPARED', 'ACTIVE', 'TOMBSTONED')),
      revision INTEGER NOT NULL,
      created_at INTEGER NOT NULL,
      hermes_socket_nonce TEXT NOT NULL DEFAULT ''
    )`);
    sql.exec(`CREATE TABLE channels (
      channel_id TEXT PRIMARY KEY,
      display_name TEXT NOT NULL,
      ordinal INTEGER NOT NULL UNIQUE,
      archived INTEGER NOT NULL DEFAULT 0,
      home INTEGER NOT NULL DEFAULT 0,
      created_at INTEGER NOT NULL,
      revision INTEGER NOT NULL,
      parent_channel_id TEXT,
      connector_initial_name TEXT,
      connector_title_owned INTEGER NOT NULL DEFAULT 0
        CHECK (connector_title_owned IN (0, 1)),
      root_routing_mode TEXT NOT NULL DEFAULT 'dm'
        CHECK (root_routing_mode IN ('dm', 'group'))
    )`);
    sql.exec("CREATE UNIQUE INDEX one_home_channel ON channels(home) WHERE home = 1");
    sql.exec("CREATE INDEX channel_parent ON channels(parent_channel_id)");
    sql.exec(`CREATE TABLE devices (
      device_id TEXT PRIMARY KEY,
      created_at INTEGER NOT NULL,
      expires_at INTEGER NOT NULL,
      revoked_at INTEGER,
      last_ack_cursor INTEGER NOT NULL DEFAULT 0,
      revision INTEGER NOT NULL,
      push_revision INTEGER NOT NULL DEFAULT 0,
      device_generation TEXT NOT NULL DEFAULT '',
      app_socket_nonce TEXT NOT NULL DEFAULT '',
      rich_app_socket_nonce TEXT NOT NULL DEFAULT '',
      capability_revision INTEGER NOT NULL DEFAULT 0,
      capability_names TEXT NOT NULL DEFAULT '',
      media_ack_replay_json TEXT,
      media_ack_replay_expires_at INTEGER NOT NULL DEFAULT 0
    )`);
    sql.exec(`CREATE TABLE messages (
      channel_id TEXT NOT NULL,
      message_id TEXT NOT NULL,
      direction TEXT NOT NULL CHECK (direction IN ('user', 'hermes')),
      content_hash TEXT NOT NULL,
      aad_version INTEGER NOT NULL,
      key_version INTEGER,
      nonce BLOB,
      ciphertext BLOB,
      expires_at INTEGER NOT NULL,
      created_at INTEGER NOT NULL,
      revision INTEGER NOT NULL,
      PRIMARY KEY (channel_id, message_id)
    )`);
    sql.exec(`CREATE TABLE inbound_queue (
      sequence INTEGER PRIMARY KEY AUTOINCREMENT,
      buffer_id TEXT NOT NULL UNIQUE,
      channel_id TEXT NOT NULL,
      client_message_id TEXT NOT NULL,
      aad_version INTEGER NOT NULL,
      direction TEXT NOT NULL CHECK (direction = 'app_to_hermes'),
      key_version INTEGER NOT NULL,
      nonce BLOB NOT NULL,
      ciphertext BLOB NOT NULL,
      expires_at INTEGER NOT NULL,
      created_at INTEGER NOT NULL,
      revision INTEGER NOT NULL,
      UNIQUE (channel_id, client_message_id)
    )`);
    sql.exec(`CREATE TABLE app_events (
      sequence INTEGER PRIMARY KEY AUTOINCREMENT,
      event_id TEXT NOT NULL UNIQUE,
      created_at INTEGER NOT NULL,
      event_type TEXT NOT NULL,
      channel_id TEXT NOT NULL,
      message_id TEXT NOT NULL,
      direction TEXT NOT NULL CHECK (
        direction IN ('app_to_hermes', 'hermes_to_app')
      ),
      aad_version INTEGER NOT NULL,
      key_version INTEGER NOT NULL,
      nonce BLOB NOT NULL,
      ciphertext BLOB NOT NULL,
      expires_at INTEGER NOT NULL,
      snapshot_count INTEGER NOT NULL,
      revision INTEGER NOT NULL
    )`);
    sql.exec(`CREATE TABLE event_recipients (
      event_sequence INTEGER NOT NULL,
      device_id TEXT NOT NULL,
      acknowledged INTEGER NOT NULL DEFAULT 0,
      PRIMARY KEY (event_sequence, device_id)
    )`);
    sql.exec(`CREATE TABLE user_submissions (
      channel_id TEXT NOT NULL,
      client_message_id TEXT NOT NULL,
      content_hash TEXT NOT NULL,
      buffer_id TEXT NOT NULL,
      event_id TEXT NOT NULL,
      event_sequence INTEGER NOT NULL,
      expires_at INTEGER NOT NULL,
      PRIMARY KEY (channel_id, client_message_id)
    )`);
    sql.exec(`CREATE TABLE outbound_requests (
      request_id TEXT PRIMARY KEY,
      channel_id TEXT,
      fingerprint_hash TEXT NOT NULL,
      result_json TEXT NOT NULL,
      expires_at INTEGER NOT NULL
    )`);
    sql.exec(`CREATE TABLE push_dispatches (
      sequence INTEGER PRIMARY KEY,
      payload_json TEXT NOT NULL,
      expires_at INTEGER NOT NULL
    )`);
    this.createDevicePushRegistrationsTable();
    this.createPushDeliveriesTable();
    this.createPushProviderAdmissionTable();
    sql.exec(`CREATE TABLE rate_windows (
      scope TEXT PRIMARY KEY,
      window_start INTEGER NOT NULL,
      request_count INTEGER NOT NULL
    )`);
    sql.exec(`CREATE TABLE gateway_tombstones (
      singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
      gateway_id TEXT NOT NULL,
      gateway_generation TEXT NOT NULL,
      account_id TEXT,
      account_generation TEXT,
      operation_id TEXT,
      terminal_proof_json TEXT,
      tombstoned_at INTEGER NOT NULL
    )`);
    sql.exec("CREATE INDEX app_events_expiry ON app_events(expires_at)");
    sql.exec("CREATE INDEX inbound_queue_expiry ON inbound_queue(expires_at)");
    sql.exec("CREATE INDEX messages_expiry ON messages(expires_at)");
    sql.exec("CREATE INDEX devices_expiry ON devices(expires_at)");
    sql.exec(
      "INSERT INTO _sql_schema_migrations (version, applied_at) VALUES (?, ?)",
      9,
      Date.now(),
    );
    this.createControlsTables();
    this.createPushFailureEvidenceTables(freshDatabase);
    this.ctx.markSchemaReady();
  }

  private createPushFailureEvidenceTables(freshDatabase: boolean): void {
    const sql = this.ctx.storage.sql;
    const version = sql.exec<{ version: number }>(
      "SELECT MAX(version) AS version FROM _sql_schema_migrations",
    ).one().version;
    if (version >= 15) return;
    const now = Date.now();
    this.ctx.commitAlarmMutation(() => {
      sql.exec(`CREATE TABLE push_terminal_failure_state (
        device_id TEXT PRIMARY KEY,
        device_generation TEXT NOT NULL,
        failed_target_revision INTEGER NOT NULL
          CHECK (failed_target_revision > 0),
        failed_rows INTEGER NOT NULL
          CHECK (failed_rows > 0 AND failed_rows <= ${MAX_RETAINED_EVENTS}),
        last_failure_at INTEGER NOT NULL CHECK (last_failure_at >= 0),
        cleared_at INTEGER,
        clear_target_revision INTEGER,
        CHECK (
          (cleared_at IS NULL AND clear_target_revision IS NULL) OR
          (cleared_at IS NOT NULL AND cleared_at >= last_failure_at AND
            clear_target_revision > failed_target_revision)
        )
      )`);
      sql.exec(`CREATE TABLE push_failure_coverage (
        singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
        coverage_started_at INTEGER NOT NULL CHECK (coverage_started_at >= 0),
        history_complete INTEGER NOT NULL CHECK (history_complete IN (0, 1)),
        qualified_at INTEGER,
        qualification_ref_sha256 TEXT,
        CHECK (
          (history_complete = 0 AND qualified_at IS NULL AND
            qualification_ref_sha256 IS NULL) OR
          (history_complete = 1 AND qualified_at >= coverage_started_at AND
            length(qualification_ref_sha256) = 64)
        )
      )`);
      sql.exec(
        `INSERT INTO push_failure_coverage
         (singleton,coverage_started_at,history_complete,qualified_at,
          qualification_ref_sha256) VALUES (1,?,?,?,?)`,
        now,
        freshDatabase ? 1 : 0,
        freshDatabase ? now : null,
        freshDatabase ? PUSH_FAILURE_CREATION_QUALIFICATION_REF : null,
      );
      sql.exec(
        "INSERT INTO _sql_schema_migrations(version,applied_at) VALUES (15,?)",
        now,
      );
    });
  }

  private createControlsTables(): void {
    const sql = this.ctx.storage.sql;
    sql.exec(`CREATE TABLE IF NOT EXISTS app_prompts (
      prompt_id TEXT PRIMARY KEY, channel_id TEXT NOT NULL,
      prompt_message_id TEXT NOT NULL, action_fingerprint_hash TEXT NOT NULL,
      prompt_kind TEXT NOT NULL CHECK (prompt_kind IN ('approval','clarify')),
      owner_nonce TEXT NOT NULL, owner_connection_nonce TEXT NOT NULL,
      state TEXT NOT NULL CHECK (state IN ('open','submitted','acknowledged','response_window_closed','outdated','outcome_unknown')),
      owner_evidence TEXT NOT NULL CHECK (owner_evidence IN ('matching','unknown','different')),
      selected_option_id TEXT, aad_version INTEGER NOT NULL,
      key_version INTEGER, nonce BLOB, ciphertext BLOB,
      snapshot_created_at INTEGER NOT NULL, snapshot_expires_at INTEGER NOT NULL,
      snapshot_revision INTEGER NOT NULL, created_at INTEGER NOT NULL,
      expires_at INTEGER NOT NULL, revision INTEGER NOT NULL,
      UNIQUE(channel_id,prompt_message_id),
      CHECK ((key_version IS NULL AND nonce IS NULL AND ciphertext IS NULL) OR
             (key_version IS NOT NULL AND nonce IS NOT NULL AND ciphertext IS NOT NULL)),
      CHECK (snapshot_expires_at <= snapshot_created_at + 3600000)
    )`);
    sql.exec(`CREATE TABLE IF NOT EXISTS app_prompt_answers (
      answer_id TEXT PRIMARY KEY, prompt_id TEXT NOT NULL UNIQUE,
      channel_id TEXT NOT NULL, prompt_message_id TEXT NOT NULL, option_id TEXT NOT NULL,
      fingerprint_hash TEXT NOT NULL, device_id TEXT NOT NULL, device_generation TEXT NOT NULL,
      capability_revision INTEGER NOT NULL, control_message_id TEXT NOT NULL UNIQUE,
      buffer_id TEXT NOT NULL UNIQUE, delivery_connection_nonces_json TEXT NOT NULL,
      acked_connection_nonce TEXT, state TEXT NOT NULL CHECK (state IN ('submitted','acknowledged','outcome_unknown')),
      result_json TEXT NOT NULL, created_at INTEGER NOT NULL, expires_at INTEGER NOT NULL,
      revision INTEGER NOT NULL
    )`);
    sql.exec(`CREATE TABLE IF NOT EXISTS app_control_actions (
      client_action_id TEXT PRIMARY KEY, fingerprint_hash TEXT NOT NULL, channel_id TEXT NOT NULL,
      device_id TEXT NOT NULL, device_generation TEXT NOT NULL, capability_revision INTEGER NOT NULL,
      control_message_id TEXT NOT NULL UNIQUE, hermes_connection_nonce TEXT NOT NULL,
      state TEXT NOT NULL CHECK (state IN ('reserved','requested')), result_json TEXT,
      created_at INTEGER NOT NULL, expires_at INTEGER NOT NULL
    )`);
    sql.exec("CREATE INDEX IF NOT EXISTS app_prompts_snapshot_expiry ON app_prompts(snapshot_expires_at)");
    sql.exec("CREATE INDEX IF NOT EXISTS app_prompts_owner_connection ON app_prompts(owner_connection_nonce,owner_nonce)");
    sql.exec("CREATE INDEX IF NOT EXISTS app_prompts_record_expiry ON app_prompts(expires_at)");
    sql.exec("CREATE INDEX IF NOT EXISTS app_prompt_answers_expiry ON app_prompt_answers(expires_at)");
    sql.exec("CREATE INDEX IF NOT EXISTS app_control_actions_expiry ON app_control_actions(expires_at)");
    sql.exec("INSERT OR IGNORE INTO _sql_schema_migrations (version,applied_at) VALUES (10,?)", Date.now());
    this.addLinkedChannelColumns();
    sql.exec("INSERT OR IGNORE INTO _sql_schema_migrations (version,applied_at) VALUES (11,?)", Date.now());
    this.createMediaTables();
    sql.exec("INSERT OR IGNORE INTO _sql_schema_migrations (version,applied_at) VALUES (12,?)", Date.now());
    this.addOperationalKeyColumns();
    this.addFingerprintKeyColumns();
  }

  addOperationalKeyColumns(): void {
    const sql = this.ctx.storage.sql;
    const version = sql.exec<{ version: number }>("SELECT MAX(version) AS version FROM _sql_schema_migrations").one().version;
    if (version >= 13) return;
    this.ctx.commitAlarmMutation(() => {
      for (
        const [table, prefix] of [["gateway_meta", "credential"], ["device_push_registrations", "token"]] as const
      ) {
        if (
          columnExists(sql, table, `${prefix}_format_version`) ||
          columnExists(sql, table, `${prefix}_key_version`)
        ) {
          throw new Error("unsupported_operational_schema");
        }
        sql.exec(`ALTER TABLE ${table} ADD COLUMN ${prefix}_format_version INTEGER NOT NULL DEFAULT 1`,
        );
        sql.exec(`ALTER TABLE ${table} ADD COLUMN ${prefix}_key_version INTEGER NOT NULL DEFAULT 0`,
        );
      }
      sql.exec("INSERT INTO _sql_schema_migrations(version,applied_at) VALUES (13,?)", Date.now());
    });
  }

  addFingerprintKeyColumns(): void {
    const sql = this.ctx.storage.sql;
    const version = sql.exec<{ version: number }>(
      "SELECT MAX(version) AS version FROM _sql_schema_migrations",
    ).one().version;
    if (version >= 14) return;
    this.ctx.commitAlarmMutation(() => {
      for (
        const table of [
          "messages",
          "user_submissions",
          "outbound_requests",
          "app_prompts",
          "app_prompt_answers",
          "app_control_actions",
          "media_actions",
          "devices",
        ]
      ) {
        const column = table === "devices"
          ? "media_ack_fingerprint_key_version"
          : "fingerprint_key_version";
        if (!tableExists(sql, table) || columnExists(sql, table, column)) {
          throw new Error("unsupported_fingerprint_schema");
        }
        sql.exec(
          `ALTER TABLE ${table} ADD COLUMN ${column} INTEGER NOT NULL DEFAULT 0`,
        );
      }
      sql.exec(
        "INSERT INTO _sql_schema_migrations(version,applied_at) VALUES (14,?)",
        Date.now(),
      );
    });
  }

  private createMediaTables(): void {
    const sql = this.ctx.storage.sql;
    for (const definition of [
      ["media_ack_replay_json", "TEXT"],
      ["media_ack_replay_expires_at", "INTEGER NOT NULL DEFAULT 0"],
    ] as const) {
      if (!columnExists(sql, "devices", definition[0])) {
        sql.exec(
          `ALTER TABLE devices ADD COLUMN ${definition[0]} ${definition[1]}`,
        );
      }
    }
    for (
      const definition of [
      ["device_generation", "TEXT NOT NULL DEFAULT ''"],
      ["capability_revision_at_event", "INTEGER NOT NULL DEFAULT 0"],
      ["responsibility", "TEXT NOT NULL DEFAULT 'fallback_only' CHECK (responsibility IN ('fallback_only','media_required'))"],
      ["disposition", "TEXT CHECK (disposition IN ('saved','failed','expired','revoked'))"],
      ["media_id", "TEXT"],
      ["disposition_size", "INTEGER"],
      ["disposition_sha256", "TEXT"],
      ["disposition_reason", "TEXT"],
    ] as const
    ) {
      if (!columnExists(sql, "event_recipients", definition[0])) {
        sql.exec(`ALTER TABLE event_recipients ADD COLUMN ${definition[0]} ${definition[1]}`,
        );
      }
    }
    sql.exec(`CREATE TABLE IF NOT EXISTS media_admission_epochs (
      singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
      account_id TEXT NOT NULL,
      account_generation TEXT NOT NULL,
      gateway_id TEXT NOT NULL,
      gateway_generation TEXT NOT NULL,
      epoch_id TEXT NOT NULL,
      qualification_id TEXT NOT NULL,
      admitted INTEGER NOT NULL CHECK (admitted IN (0,1)),
      created_at INTEGER NOT NULL,
      inventory_baseline_id TEXT
    )`);
    if (!sql.exec<{ name: string }>("PRAGMA table_info(media_admission_epochs)")
      .toArray().some((column) => column.name === "inventory_baseline_id")) {
      sql.exec("ALTER TABLE media_admission_epochs ADD COLUMN inventory_baseline_id TEXT");
    }
    sql.exec(`CREATE TABLE IF NOT EXISTS media_actions (
      media_action_id TEXT PRIMARY KEY,
      media_id TEXT UNIQUE,
      intent_fingerprint TEXT,
      state TEXT NOT NULL CHECK (state IN ('in_progress','outcome_unknown','cleanup_pending','retryable','ready','cancel_pending','cancelled','committed')),
      aad_version INTEGER,
      key_version INTEGER,
      nonce BLOB,
      ciphertext BLOB,
      device_id TEXT NOT NULL,
      device_generation TEXT NOT NULL,
      submission_event_sequence INTEGER,
      created_at INTEGER NOT NULL,
      expires_at INTEGER NOT NULL,
      revision INTEGER NOT NULL,
      CHECK (submission_event_sequence IS NULL OR
             (typeof(submission_event_sequence) = 'integer' AND
              submission_event_sequence > 0)),
      CHECK ((aad_version IS NULL AND key_version IS NULL AND nonce IS NULL AND ciphertext IS NULL) OR
             (aad_version IS NOT NULL AND key_version IS NOT NULL AND nonce IS NOT NULL AND ciphertext IS NOT NULL))
    )`);
    if (!columnExists(sql, "media_actions", "submission_event_sequence")) {
      sql.exec(
        `ALTER TABLE media_actions ADD COLUMN submission_event_sequence INTEGER
         CHECK (submission_event_sequence IS NULL OR
                (typeof(submission_event_sequence) = 'integer' AND
                 submission_event_sequence > 0))`,
      );
    }
    sql.exec(`CREATE TABLE IF NOT EXISTS media_objects (
      media_id TEXT PRIMARY KEY,
      media_action_id TEXT NOT NULL UNIQUE,
      r2_key TEXT NOT NULL UNIQUE,
      state TEXT NOT NULL CHECK (state IN ('PREPARING','READY_UNREFERENCED','READY_REFERENCED','DELETE_PENDING','FENCED')),
      direction TEXT NOT NULL CHECK (direction IN ('app_to_hermes','hermes_to_app')),
      plaintext_size INTEGER NOT NULL,
      encoded_size INTEGER NOT NULL,
      physical_attempt_id TEXT NOT NULL,
      envelope_key_version INTEGER NOT NULL,
      r2_etag TEXT,
      created_at INTEGER NOT NULL,
      expires_at INTEGER NOT NULL,
      revision INTEGER NOT NULL
    )`);
    this.migrateMediaWrites();
    sql.exec(`CREATE TABLE IF NOT EXISTS media_links (
      media_id TEXT NOT NULL,
      link_kind TEXT NOT NULL CHECK (link_kind IN ('prepared_action','inbound_queue','app_event','stock_safety','outbound_result')),
      link_id TEXT NOT NULL,
      expires_at INTEGER NOT NULL,
      PRIMARY KEY (media_id,link_kind,link_id)
    )`);
    // Index-only upgrades remain safe on every supported schema version.
    // Scrubbing one message must not scan all other retained channel events.
    sql.exec("CREATE INDEX IF NOT EXISTS app_events_channel_message ON app_events(channel_id,message_id)");
    for (const table of ["outbound_requests", "user_submissions", "push_dispatches", "push_deliveries"]) {
      sql.exec(`CREATE INDEX IF NOT EXISTS ${table}_expiry ON ${table}(expires_at)`);
    }
    sql.exec("CREATE INDEX IF NOT EXISTS event_recipients_device_ack ON event_recipients(device_id,acknowledged,event_sequence)");
    // A wide text ACK must not read every text row to find no media debt.
    sql.exec("CREATE INDEX IF NOT EXISTS event_recipients_media_ack ON event_recipients(device_id,event_sequence) WHERE acknowledged=0 AND responsibility='media_required'");
    sql.exec("CREATE INDEX IF NOT EXISTS push_deliveries_unleased_due ON push_deliveries(next_attempt_at,expires_at) WHERE lease_id IS NULL");
    sql.exec("CREATE INDEX IF NOT EXISTS push_deliveries_leased_due ON push_deliveries(next_attempt_at,lease_until,expires_at) WHERE lease_id IS NOT NULL");
    sql.exec("CREATE INDEX IF NOT EXISTS push_deliveries_lease ON push_deliveries(lease_until,expires_at) WHERE lease_id IS NOT NULL");
    // The residual-filter due index is superseded by physical delivery pages
    // and the partial clock indexes; retaining it only taxes every write.
    sql.exec("DROP INDEX IF EXISTS push_deliveries_due");
    sql.exec("CREATE INDEX IF NOT EXISTS app_prompts_live_snapshot ON app_prompts(snapshot_expires_at) WHERE key_version IS NOT NULL");
    sql.exec("CREATE INDEX IF NOT EXISTS devices_media_ack_expiry ON devices(media_ack_replay_expires_at) WHERE media_ack_replay_expires_at > 0");
    sql.exec("CREATE INDEX IF NOT EXISTS media_actions_expiry ON media_actions(expires_at)");
    sql.exec(
      `CREATE UNIQUE INDEX IF NOT EXISTS media_actions_submission_event_sequence
       ON media_actions(submission_event_sequence)
       WHERE submission_event_sequence IS NOT NULL`,
    );
    sql.exec(
      `CREATE INDEX IF NOT EXISTS user_submissions_event_sequence_expiry
       ON user_submissions(event_sequence,expires_at)`,
    );
    sql.exec("CREATE INDEX IF NOT EXISTS media_objects_expiry ON media_objects(expires_at)");
    sql.exec("CREATE INDEX IF NOT EXISTS media_objects_live_expiry ON media_objects(expires_at) WHERE state!='FENCED'");
    sql.exec("CREATE INDEX IF NOT EXISTS media_actions_unbound_created ON media_actions(created_at) WHERE media_id IS NULL");
    // Alarm probes must exclude retained receipts and live payload journals.
    // These index-only upgrades also run for existing schema-18 objects.
    sql.exec("CREATE INDEX IF NOT EXISTS media_actions_pending_cleanup ON media_actions(state,media_action_id) WHERE state IN ('cleanup_pending','cancel_pending')");
    sql.exec("CREATE INDEX IF NOT EXISTS media_objects_fenced ON media_objects(state,media_id) WHERE state='FENCED'");
    sql.exec("CREATE INDEX IF NOT EXISTS media_writes_settled_terminal ON media_object_writes(media_id,r2_key) WHERE write_kind='TERMINAL_MARKER' AND state='SETTLED' AND condition_etag IS NOT NULL");
    sql.exec("CREATE INDEX IF NOT EXISTS media_writes_key_state ON media_object_writes(r2_key,state)");
    sql.exec("CREATE INDEX IF NOT EXISTS media_links_expiry ON media_links(expires_at)");
    sql.exec("CREATE INDEX IF NOT EXISTS retention_media_link_owner ON media_links(link_kind,link_id)");
    sql.exec("CREATE INDEX IF NOT EXISTS retention_messages_identity ON messages(message_id)");
    sql.exec("CREATE INDEX IF NOT EXISTS retention_submissions_identity ON user_submissions(client_message_id)");
    sql.exec("CREATE INDEX IF NOT EXISTS retention_queue_identity ON inbound_queue(client_message_id)");
    sql.exec("CREATE INDEX IF NOT EXISTS retention_push_device ON push_deliveries(device_id,event_sequence)");
    sql.exec(`CREATE TRIGGER IF NOT EXISTS media_blocks_weak_gateway_delete
      BEFORE DELETE ON gateway_meta
      WHEN EXISTS (SELECT 1 FROM media_admission_epochs WHERE admitted = 1)
      BEGIN SELECT RAISE(ABORT, 'media_terminal_proof_required'); END`);
  }

  migrateMediaWrites(): void {
    const sql = this.ctx.storage.sql;
    const legacy = `CREATE TABLE media_object_writes ${MEDIA_WRITE_COLUMNS_SQL}`;
    const current = legacy.replace(
      "'TERMINAL_MARKER','ROTATION_PAYLOAD'",
      "'TERMINAL_MARKER','ROTATION_PAYLOAD','HEAD','DELETE'",
    );
    const normalize = (definition: string) => definition
      .replace(/\s+/g, "").replaceAll('"', "");
    this.ctx.commitAlarmMutation(() => {
      const existing = sql.exec<{ sql: string }>(
        "SELECT sql FROM sqlite_master WHERE type='table' AND name='media_object_writes'",
      ).toArray()[0];
      if (existing === undefined) {
        sql.exec(current);
        return;
      }
      if (normalize(existing.sql) === normalize(current)) return;
      if (normalize(existing.sql) !== normalize(legacy)) {
        throw new Error("unsupported_media_write_schema");
      }
      // Copy every journal field. A legacy read is never publishing evidence.
      sql.exec(current.replace("media_object_writes", "media_object_writes_upgrade"));
      sql.exec(`INSERT INTO media_object_writes_upgrade
        (write_id,media_id,r2_key,write_kind,state,condition_etag,result_etag,
         result_size,writer_may_exist,qualification_id,lifecycle_revision,
         object_revision,created_at,settled_at)
        SELECT write_id,media_id,r2_key,
          CASE WHEN write_kind='TERMINAL_MARKER' AND condition_etag IS NULL
            THEN 'HEAD' ELSE write_kind END,
          state,condition_etag,result_etag,result_size,writer_may_exist,
          qualification_id,lifecycle_revision,object_revision,created_at,settled_at
        FROM media_object_writes`);
      sql.exec("DROP TABLE media_object_writes");
      sql.exec("ALTER TABLE media_object_writes_upgrade RENAME TO media_object_writes");
      sql.exec("CREATE INDEX media_writes_key_state ON media_object_writes(r2_key,state)");
    });
  }

  private addLinkedChannelColumns(): void {
    if (!columnExists(this.ctx.storage.sql, "channels", "parent_channel_id")) {
      this.ctx.storage.sql.exec(
        "ALTER TABLE channels ADD COLUMN parent_channel_id TEXT",
      );
    }
    if (!columnExists(this.ctx.storage.sql, "channels", "connector_initial_name")) {
      this.ctx.storage.sql.exec(
        "ALTER TABLE channels ADD COLUMN connector_initial_name TEXT",
      );
    }
    if (!columnExists(this.ctx.storage.sql, "channels", "connector_title_owned")) {
      this.ctx.storage.sql.exec(
        `ALTER TABLE channels ADD COLUMN connector_title_owned
         INTEGER NOT NULL DEFAULT 0
         CHECK (connector_title_owned IN (0, 1))`,
      );
    }
    if (!columnExists(this.ctx.storage.sql, "channels", "root_routing_mode")) {
      this.ctx.storage.sql.exec(
        `ALTER TABLE channels ADD COLUMN root_routing_mode
         TEXT NOT NULL DEFAULT 'dm'
         CHECK (root_routing_mode IN ('dm', 'group'))`,
      );
    }
    this.ctx.storage.sql.exec(
      "CREATE INDEX IF NOT EXISTS channel_parent ON channels(parent_channel_id)",
    );
  }

  addGatewayTombstoneColumns(): void {
    if (!tableExists(this.ctx.storage.sql, "gateway_tombstones")) return;
    for (const column of [
      "account_id",
      "account_generation",
      "operation_id",
      "terminal_proof_json",
    ] as const) {
      if (!columnExists(this.ctx.storage.sql, "gateway_tombstones", column)) {
        this.ctx.storage.sql.exec(
          `ALTER TABLE gateway_tombstones ADD COLUMN ${column} TEXT`,
        );
      }
    }
  }

  recordGatewayTombstoneSchema(): void {
    if (!tableExists(this.ctx.storage.sql, "_sql_schema_migrations")) return;
    const version = this.ctx.storage.sql
      .exec<{ version: number }>(
        "SELECT COALESCE(MAX(version), 0) AS version FROM _sql_schema_migrations",
      )
      .one().version;
    if (version < 10) {
      this.ctx.mutateSql(
        `INSERT OR IGNORE INTO _sql_schema_migrations
         (version, applied_at) VALUES (10, ?)`,
        Date.now(),
      );
    }
    if (version < 11) {
      this.ctx.mutateSql(
        `INSERT OR IGNORE INTO _sql_schema_migrations
         (version, applied_at) VALUES (11, ?)`,
        Date.now(),
      );
    }
    if (version < 12) {
      this.ctx.mutateSql(
        `INSERT OR IGNORE INTO _sql_schema_migrations
         (version, applied_at) VALUES (12, ?)`,
        Date.now(),
      );
    }
  }

  migrateUnifiedPushProviders(): void {
    const sql = this.ctx.storage.sql;
    for (const table of ["device_push_registrations", "push_provider_admission"]) {
      const definition = sql.exec<{sql: string}>("SELECT sql FROM sqlite_master WHERE type='table' AND name=?", table).one().sql;
      if (definition.includes("'unifiedpush'")) continue;
      const dependents = sql.exec<{sql: string}>("SELECT sql FROM sqlite_master WHERE tbl_name=? AND type IN ('trigger','index') AND sql IS NOT NULL", table).toArray();
      const columns = sql.exec<{name: string}>(`PRAGMA table_info(${table})`).toArray().map(c => c.name).join(",");
      const upgraded = definition.replace(/CREATE TABLE(?: IF NOT EXISTS)? ["`]?\w+["`]?/i, `CREATE TABLE ${table}_up_unifiedpush`)
        .replace(/'fcm',\s*'apns'/, "'fcm', 'apns', 'unifiedpush'");
      if (!upgraded.includes("'unifiedpush'")) throw new Error("push_schema_unrecognized");
      sql.exec(upgraded);
      sql.exec(`INSERT INTO ${table}_up_unifiedpush (${columns}) SELECT ${columns} FROM ${table}`);
      sql.exec(`DROP TABLE ${table}`);
      sql.exec(`ALTER TABLE ${table}_up_unifiedpush RENAME TO ${table}`);
      for (const dependent of dependents) sql.exec(dependent.sql);
    }
    sql.exec("INSERT OR IGNORE INTO push_provider_admission VALUES ('unifiedpush',0,0,0)");
    // This runs on every activation. Write the marker once: a repeated put is
    // still a storage write, and a cold wake of a migrated object must write nothing.
    if (this.ctx.storage.kv.get("push-provider-schema:v1") !== 1) {
      this.ctx.storage.kv.put("push-provider-schema:v1", 1);
    }
  }

  private createDevicePushRegistrationsTable(): void {
    this.ctx.storage.sql.exec(`CREATE TABLE IF NOT EXISTS device_push_registrations (
      device_id TEXT PRIMARY KEY,
      provider TEXT NOT NULL CHECK (provider IN ('fcm', 'apns', 'unifiedpush')),
      token_nonce BLOB NOT NULL,
      token_ciphertext BLOB NOT NULL,
      token_revision INTEGER NOT NULL
    )`);
  }

  private createPushDeliveriesTable(): void {
    this.ctx.storage.sql.exec(`CREATE TABLE IF NOT EXISTS push_deliveries (
      event_sequence INTEGER NOT NULL,
      device_id TEXT NOT NULL,
      attempt_count INTEGER NOT NULL DEFAULT 0,
      next_attempt_at INTEGER NOT NULL,
      expires_at INTEGER NOT NULL,
      target_revision INTEGER NOT NULL,
      lease_id TEXT,
      lease_until INTEGER NOT NULL DEFAULT 0,
      PRIMARY KEY (event_sequence, device_id)
    )`);
    // The physical-page dispatcher uses the partial indexes installed by
    // createMediaTables. Rebuilding its retired due index on each wake would
    // scan and rewrite every retained push job before private migration starts.
  }

  private createPushProviderAdmissionTable(): void {
    this.ctx.storage.sql.exec(`CREATE TABLE IF NOT EXISTS push_provider_admission (
      provider TEXT PRIMARY KEY CHECK (provider IN ('fcm', 'apns', 'unifiedpush')),
      not_before INTEGER NOT NULL,
      failure_count INTEGER NOT NULL CHECK (failure_count BETWEEN 0 AND 31),
      revision INTEGER NOT NULL
    )`);
    this.ctx.mutateSql(
      `INSERT OR IGNORE INTO push_provider_admission
       (provider, not_before, failure_count, revision) VALUES ('fcm', 0, 0, 0), ('apns', 0, 0, 0)`,
    );
  }

  ensurePushBackfillTable(): void {
    this.ctx.storage.sql.exec(`CREATE TABLE IF NOT EXISTS retention_push_backfills(device_id TEXT PRIMARY KEY,device_generation TEXT NOT NULL,
      target_revision INTEGER NOT NULL,cursor INTEGER NOT NULL,through_cursor INTEGER NOT NULL,next_at INTEGER NOT NULL)`);
    this.ctx.storage.sql.exec("CREATE INDEX IF NOT EXISTS retention_backfill_due ON retention_push_backfills(next_at)");
  }

  private addDevicePushColumns(): void {
    if (!columnExists(this.ctx.storage.sql, "devices", "push_revision")) {
      this.ctx.storage.sql.exec(
        "ALTER TABLE devices ADD COLUMN push_revision INTEGER NOT NULL DEFAULT 0",
      );
    }
    if (!columnExists(this.ctx.storage.sql, "devices", "device_generation")) {
      this.ctx.storage.sql.exec(
        "ALTER TABLE devices ADD COLUMN device_generation TEXT NOT NULL DEFAULT ''",
      );
    }
    const missing = this.ctx.storage.sql
      .exec<{ device_id: string }>(
        "SELECT device_id FROM devices WHERE device_generation = ''",
      )
      .toArray();
    for (const device of missing) {
      this.ctx.mutateSql(
        `UPDATE devices SET device_generation = ?
         WHERE device_id = ? AND device_generation = ''`,
        crypto.randomUUID(),
        device.device_id,
      );
    }
  }

  private addDeviceCapabilityColumns(): void {
    if (!columnExists(this.ctx.storage.sql, "devices", "rich_app_socket_nonce")) {
      this.ctx.storage.sql.exec(
        `ALTER TABLE devices ADD COLUMN rich_app_socket_nonce
         TEXT NOT NULL DEFAULT ''`,
      );
    }
    if (!columnExists(this.ctx.storage.sql, "devices", "capability_revision")) {
      this.ctx.storage.sql.exec(
        `ALTER TABLE devices ADD COLUMN capability_revision
         INTEGER NOT NULL DEFAULT 0`,
      );
    }
    if (!columnExists(this.ctx.storage.sql, "devices", "capability_names")) {
      this.ctx.storage.sql.exec(
        `ALTER TABLE devices ADD COLUMN capability_names
         TEXT NOT NULL DEFAULT ''`,
      );
    }
  }

}

export function tableExists(sql: SqlStorage, name: string): boolean {
  return sql
    .exec<{ present: number }>(
      `SELECT 1 AS present FROM sqlite_master
       WHERE type = 'table' AND name = ? LIMIT 1`,
      name,
    )
    .toArray()[0] !== undefined;
}

export function columnExists(sql: SqlStorage, table: string, column: string): boolean {
  if (!/^[a-z_][a-z0-9_]*$/.test(column) ||
      (table !== "devices" && table !== "gateway_tombstones" &&
        table !== "channels" && table !== "event_recipients" &&
        table !== "media_actions" && table !== "gateway_meta" &&
        table !== "device_push_registrations")) {
    return false;
  }
  return sql
    .exec<{ name: string }>(`PRAGMA table_info(${table})`)
    .toArray()
    .some((entry) => entry.name === column);
}
