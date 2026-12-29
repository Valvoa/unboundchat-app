// SPDX-License-Identifier: MIT
import { PUSH_COUNT_COLUMNS } from "./retention-push-counts";
import { cleanupMetadataGuard, markRetentionGuards } from "./retention-guards";
import { budgetSql, sqlBudgetLabel } from "./sql-budget";
import { GATEWAY_HEALTH_SCHEMA_COLUMNS } from "./operation-health-protocol";
import { CLEANUP_BATCH_ROWS, MAX_APP_EVENTS, MAX_UNDELIVERED_BYTES, MAX_CHANNELS_PER_GATEWAY, MAX_INBOUND_QUEUE } from "./limits";
import { GATEWAY_RANK_BYTE_RESERVE, MAX_RETAINED_EVENTS, MAX_CHANNEL_RETAINED_EVENTS, MAX_RETAINED_RECEIPTS, MAX_CHANNEL_RETAINED_RECEIPTS, MAX_RETAINED_BYTES, MAX_CHANNEL_RETAINED_BYTES, MAX_CHANNEL_ACTIVE_EVENTS, MAX_CHANNEL_ACTIVE_BYTES, MAX_CHANNEL_INBOUND_QUEUE } from "./retained-limits";
export * from "./retained-limits";
const RESERVED_EVENTS = 16;
const RESERVED_BYTES = 64 * 1024;
const RESERVED_QUEUE = 8;
const RECEIPTS = new Set(["user_submissions", "outbound_requests", "app_prompts", "app_prompt_answers", "app_control_actions", "media_actions"]);
const TABLES = Object.entries(GATEWAY_HEALTH_SCHEMA_COLUMNS).filter(([name]) => !["_sql_schema_migrations", "gateway_tombstones", "media_admission_epochs", "active_event_refs", "dispatch_fairness", "retained_usage", "retained_totals", "relay_conversations", "conversation_bucket_usage", "conversation_dispatch_cursors"].includes(name));
const quote = (name: string) => `"${name}"`;
export const retainedByteExpression = (columns: readonly string[], prefix = "") => `128+${columns.map(column => `CASE typeof(${prefix}${quote(column)}) WHEN 'null' THEN 0 WHEN 'text' THEN LENGTH(CAST(${prefix}${quote(column)} AS BLOB)) WHEN 'blob' THEN LENGTH(${prefix}${quote(column)}) ELSE 8 END`).join("+")}`;
const bytes = retainedByteExpression;
const channel = (name: string, columns: readonly string[], prefix = "") => columns.includes("channel_id") ? `COALESCE(${prefix}channel_id,'')` : name === "event_recipients" ? `COALESCE((SELECT channel_id FROM app_events WHERE sequence=${prefix}event_sequence),'')` : "''";
/** One SQLite authority: retained ciphertext/receipts never depend on dispatch
 * refs. Ledger charges serialized column bytes plus fixed per-row overhead;
 * actual SQLite allocation is measured separately. All changes are in the
 * owning transaction, including quota failures and ACK demotion. */
export class RetainedHistory {
    constructor(private readonly sql: SqlStorage, private readonly receiptLimit = MAX_RETAINED_RECEIPTS) {
        if (!Number.isSafeInteger(receiptLimit) || receiptLimit < 1 || receiptLimit > MAX_RETAINED_RECEIPTS)
            throw new Error("invalid_retained_receipt_limit");
    }
    hasReceiptRoom(slots = 1): boolean { return this.retainedReceipts() + slots <= this.receiptLimit; }
    migrate(): void {
        this.sql.exec(`CREATE TABLE retained_totals(singleton INTEGER PRIMARY KEY CHECK(singleton=1),bytes INTEGER NOT NULL,events INTEGER NOT NULL,receipts INTEGER NOT NULL,active_slots INTEGER NOT NULL,active_bytes INTEGER NOT NULL,queued INTEGER NOT NULL)`);
        // Fixed owner rows plus metered channel-ledger rows are included in the bound.
        this.sql.exec(`INSERT INTO retained_totals VALUES(1,512,0,0,0,0,0)`);
        this.sql.exec(`CREATE TABLE retained_usage(channel_id TEXT PRIMARY KEY,bytes INTEGER NOT NULL,events INTEGER NOT NULL,receipts INTEGER NOT NULL,active_slots INTEGER NOT NULL,active_bytes INTEGER NOT NULL,queued INTEGER NOT NULL)`);
        for (const [action, prefix, sign] of [["insert", "NEW.", 1], ["delete", "OLD.", -1]] as const) {
            this.sql.exec(`CREATE TRIGGER retained_ledger_${action} AFTER ${action.toUpperCase()} ON retained_usage BEGIN
        UPDATE retained_totals SET bytes=bytes+${sign}*(${prefix}bytes+176+LENGTH(CAST(${prefix}channel_id AS BLOB))),events=events+${sign}*${prefix}events,receipts=receipts+${sign}*${prefix}receipts,active_slots=active_slots+${sign}*${prefix}active_slots,active_bytes=active_bytes+${sign}*${prefix}active_bytes,queued=queued+${sign}*${prefix}queued WHERE singleton=1; END`);
        }
        this.sql.exec(`CREATE TRIGGER retained_ledger_update AFTER UPDATE ON retained_usage BEGIN
      UPDATE retained_totals SET bytes=bytes+NEW.bytes-OLD.bytes,events=events+NEW.events-OLD.events,receipts=receipts+NEW.receipts-OLD.receipts,active_slots=active_slots+NEW.active_slots-OLD.active_slots,active_bytes=active_bytes+NEW.active_bytes-OLD.active_bytes,queued=queued+NEW.queued-OLD.queued WHERE singleton=1; END`);
        this.sql.exec(`CREATE INDEX retained_active_channels ON retained_usage(channel_id) WHERE active_slots>0 OR active_bytes>0`);
        this.sql.exec(`CREATE INDEX retained_queued_channels ON retained_usage(channel_id) WHERE queued>0`);
        this.sql.exec(`CREATE TABLE active_event_refs(sequence INTEGER PRIMARY KEY,channel_id TEXT NOT NULL,byte_cost INTEGER NOT NULL)`);
        this.sql.exec(`CREATE INDEX active_event_refs_channel ON active_event_refs(channel_id,sequence)`);
        this.sql.exec(`CREATE TABLE dispatch_fairness(singleton INTEGER PRIMARY KEY CHECK(singleton=1),last_channel_id TEXT)`);
        this.sql.exec(`INSERT INTO dispatch_fairness VALUES(1,NULL)`);
        this.sql.exec(`CREATE INDEX IF NOT EXISTS app_events_channel_sequence ON app_events(channel_id,sequence)`);
        this.sql.exec(`CREATE INDEX IF NOT EXISTS inbound_queue_channel_sequence ON inbound_queue(channel_id,sequence)`);
        for (const [name, columns] of TABLES) {
            const events = name === "app_events" ? 1 : 0, receipts = RECEIPTS.has(name) ? 1 : 0;
            const active = (prefix = "") => name === "app_prompts" ? `CASE WHEN ${prefix}key_version IS NULL THEN 0 ELSE 1 END` : "0";
            const activeBytes = (prefix = "") => name === "inbound_queue" ? `2*(LENGTH(${prefix}nonce)+LENGTH(${prefix}ciphertext))` : name === "app_prompts" ? `CASE WHEN ${prefix}key_version IS NULL THEN 0 ELSE 3*(LENGTH(${prefix}nonce)+LENGTH(${prefix}ciphertext))+512 END` : "0";
            const queued = name === "inbound_queue" ? 1 : 0;
            this.sql.exec(`INSERT INTO retained_usage SELECT ${channel(name, columns)},SUM(${bytes(columns)}),COUNT(*)*${events},COUNT(*)*${receipts},SUM(${active()}),SUM(${activeBytes()}),COUNT(*)*${queued} FROM ${quote(name)} GROUP BY ${channel(name, columns)}
        ON CONFLICT(channel_id) DO UPDATE SET bytes=bytes+excluded.bytes,events=events+excluded.events,receipts=receipts+excluded.receipts,active_slots=active_slots+excluded.active_slots,active_bytes=active_bytes+excluded.active_bytes,queued=queued+excluded.queued`);
            this.installMeter(name, columns);
        }
        for (const [action, sign, prefix] of [["insert", 1, "NEW."], ["delete", -1, "OLD."]] as const) {
            this.sql.exec(`CREATE TRIGGER active_refs_${action} AFTER ${action.toUpperCase()} ON active_event_refs BEGIN
        INSERT INTO retained_usage VALUES(${prefix}channel_id,${sign}*(192+LENGTH(CAST(${prefix}channel_id AS BLOB))),0,0,${sign},${sign}*${prefix}byte_cost,0)
        ON CONFLICT(channel_id) DO UPDATE SET bytes=bytes+excluded.bytes,active_slots=active_slots+excluded.active_slots,active_bytes=active_bytes+excluded.active_bytes;
        DELETE FROM retained_usage WHERE channel_id=${prefix}channel_id AND bytes=0 AND events=0 AND receipts=0 AND active_slots=0 AND active_bytes=0 AND queued=0;
        END`);
        }
        // Existing positive owed ACK is the only migration demotion evidence.
        this.sql.exec(`INSERT INTO active_event_refs SELECT e.sequence,e.channel_id,
      LENGTH(e.nonce)+LENGTH(e.ciphertext)+COALESCE(LENGTH(m.nonce)+LENGTH(m.ciphertext),0)
      FROM app_events e LEFT JOIN messages m ON m.channel_id=e.channel_id AND m.message_id=e.message_id
      WHERE NOT EXISTS(SELECT 1 FROM event_recipients r WHERE r.event_sequence=e.sequence AND r.acknowledged=1)`);
        this.sql.exec(`CREATE TRIGGER active_event_delete BEFORE DELETE ON app_events BEGIN DELETE FROM active_event_refs WHERE sequence=OLD.sequence; END`);
    }
    /** Called inside the schema migration transaction after ALTER. It never
     * recounts retained debt or replaces another table's accounting. */
    refreshPushRegistrationMeter(): void {
        const columns = GATEWAY_HEALTH_SCHEMA_COLUMNS.device_push_registrations;
        for (const action of ["insert", "delete", "update"])
            this.sql.exec(`DROP TRIGGER retained_device_push_registrations_${action}`);
        this.installMeter("device_push_registrations", columns);
    }
    addConversationMeters(): void {
        for (const name of ["relay_conversations", "conversation_bucket_usage", "conversation_dispatch_cursors"] as const) {
            const columns = GATEWAY_HEALTH_SCHEMA_COLUMNS[name];
            this.sql.exec(`INSERT INTO retained_usage SELECT ${channel(name,columns)},SUM(${bytes(columns)}),0,0,0,0,0 FROM ${name} GROUP BY ${channel(name,columns)}
              ON CONFLICT(channel_id) DO UPDATE SET bytes=bytes+excluded.bytes`);
            this.installMeter(name,columns);
        }
    }
    /** Failure evidence has one row per device. Its bound follows retained
     * events now, not the smaller dispatch window; no data is recounted. */
    upgradePushFailureBound(): void {
        sqlBudgetLabel("retentionFailureSchema", () => {
            const sql = budgetSql(this.sql);
            const definition = sql.exec<{ sql: string }>("SELECT sql FROM sqlite_master WHERE type='table' AND name='push_terminal_failure_state'").one().sql;
            if (!definition.includes("failed_rows <= 2000")) return;
            if (sql.exec<{ n: number }>("SELECT COUNT(*) AS n FROM push_terminal_failure_state").one().n > CLEANUP_BATCH_ROWS)
                throw new Error("push_failure_migration_budget_exceeded");
            const triggers = sql.exec<{ name: string; sql: string }>("SELECT name,sql FROM sqlite_master WHERE type='trigger' AND tbl_name='push_terminal_failure_state'").toArray();
            for (const trigger of triggers) sql.exec(`DROP TRIGGER "${trigger.name}"`);
            sql.exec("ALTER TABLE push_terminal_failure_state RENAME TO retention_terminal_failures_old");
            sql.exec(definition.replace("failed_rows <= 2000", `failed_rows <= ${MAX_RETAINED_EVENTS}`));
            sql.exec("INSERT INTO push_terminal_failure_state SELECT * FROM retention_terminal_failures_old");
            sql.exec("DROP TABLE retention_terminal_failures_old");
            for (const trigger of triggers) sql.exec(trigger.sql);
        });
    }
    /** Carry the predecessor's byte debt before any new metered owner row.
     * The existing bounded grant is reclaimed by the normal paged drain. */
    carryUpgradeByteDebt(): boolean {
        const current = this.retainedUsage().bytes;
        if (current <= MAX_RETAINED_BYTES - 65536) return false;
        this.sql.exec(`INSERT INTO retention_admission VALUES('',0,0,?)
          ON CONFLICT(channel_id) DO UPDATE SET bytes=MAX(bytes,excluded.bytes)`,
          Math.min(GATEWAY_RANK_BYTE_RESERVE,Math.max(0,current-MAX_RETAINED_BYTES)+65536+152));
        return true;
    }
    addAdmissionMeter(): void {
        this.installMeter("retention_admission", GATEWAY_HEALTH_SCHEMA_COLUMNS.retention_admission);
    }
    addCleanupMeters(): void {
        for (const name of ["retention_cleanup", "history_gap_counts", "retention_deleted_channels", "retention_push_backfills", "retention_push_supersessions"] as const) {
            const columns = GATEWAY_HEALTH_SCHEMA_COLUMNS[name];
            this.sql.exec(`INSERT INTO retained_usage SELECT ${channel(name, columns)},SUM(${bytes(columns)}),0,0,0,0,0
              FROM ${name} GROUP BY ${channel(name, columns)}
              ON CONFLICT(channel_id) DO UPDATE SET bytes=bytes+excluded.bytes`);
            this.installMeter(name, columns);
        }
    }
    /** Private cleanup v2 adds a metered counter table. The singleton's
     * serialized byte charge is unchanged; never recount the payload ledger. */
    upgradePushCounts(): void {
        const row = this.sql.exec<{ cursor:number; due:number }>("SELECT cursor,due FROM retention_cleanup WHERE singleton=1").one();
        for (const action of ["insert","delete","update"]) this.sql.exec(`DROP TRIGGER retained_retention_cleanup_${action}`);
        this.sql.exec("DROP TABLE retention_cleanup");
        this.sql.exec("CREATE TABLE retention_cleanup(singleton INTEGER PRIMARY KEY CHECK(singleton=1),version INTEGER NOT NULL CHECK(version=2),cursor INTEGER NOT NULL,due INTEGER NOT NULL)");
        this.sql.exec("INSERT INTO retention_cleanup VALUES(1,2,?,?)",row.cursor,row.due);
        this.installMeter("retention_cleanup",GATEWAY_HEALTH_SCHEMA_COLUMNS.retention_cleanup);
        this.installMeter("retention_push_counts",PUSH_COUNT_COLUMNS);
        this.sql.exec("INSERT INTO retention_push_counts VALUES('',0,0)");
    }
    private installMeter(name: string, columns: readonly string[]): void {
            const events = name === "app_events" ? 1 : 0, receipts = RECEIPTS.has(name) ? 1 : 0;
            const active = (prefix = "") => name === "app_prompts" ? `CASE WHEN ${prefix}key_version IS NULL THEN 0 ELSE 1 END` : "0";
            const activeBytes = (prefix = "") => name === "inbound_queue" ? `2*(LENGTH(${prefix}nonce)+LENGTH(${prefix}ciphertext))` : name === "app_prompts" ? `CASE WHEN ${prefix}key_version IS NULL THEN 0 ELSE 3*(LENGTH(${prefix}nonce)+LENGTH(${prefix}ciphertext))+512 END` : "0";
            const queued = name === "inbound_queue" ? 1 : 0;
            const change = (prefix: string, sign: number) => `INSERT INTO retained_usage VALUES(${channel(name, columns, prefix)},${sign}*(${bytes(columns, prefix)}),${sign * events},${sign * receipts},${sign}*(${active(prefix)}),${sign}*(${activeBytes(prefix)}),${sign * queued})
        ON CONFLICT(channel_id) DO UPDATE SET bytes=bytes+excluded.bytes,events=events+excluded.events,receipts=receipts+excluded.receipts,active_slots=active_slots+excluded.active_slots,active_bytes=active_bytes+excluded.active_bytes,queued=queued+excluded.queued;
        DELETE FROM retained_usage WHERE channel_id=${channel(name, columns, prefix)} AND bytes=0 AND events=0 AND receipts=0 AND active_slots=0 AND active_bytes=0 AND queued=0;`;
            const assert = (ceiling: number) => name === "retention_admission" ? "" : cleanupMetadataGuard(name) ?? `SELECT CASE WHEN (SELECT bytes FROM retained_totals WHERE singleton=1)>${ceiling}+COALESCE((SELECT bytes FROM retention_admission WHERE channel_id=''),0) THEN RAISE(ABORT,'retained_byte_quota_exceeded')
        WHEN (SELECT events FROM retained_totals WHERE singleton=1)>${MAX_RETAINED_EVENTS}+COALESCE((SELECT events FROM retention_admission WHERE channel_id=''),0) THEN RAISE(ABORT,'retained_event_quota_exceeded')
        WHEN (SELECT receipts FROM retained_totals WHERE singleton=1)>${MAX_RETAINED_RECEIPTS}+COALESCE((SELECT receipts FROM retention_admission WHERE channel_id=''),0) THEN RAISE(ABORT,'retained_receipt_quota_exceeded')
        WHEN EXISTS(SELECT 1 FROM retained_usage WHERE channel_id=${channel(name, columns, 'NEW.')} AND channel_id!='' AND (bytes>${MAX_CHANNEL_RETAINED_BYTES}+COALESCE((SELECT a.bytes FROM retention_admission a WHERE a.channel_id=retained_usage.channel_id),0)
          OR events>${MAX_CHANNEL_RETAINED_EVENTS}+COALESCE((SELECT a.events FROM retention_admission a WHERE a.channel_id=retained_usage.channel_id),0)
          OR receipts>${MAX_CHANNEL_RETAINED_RECEIPTS}+COALESCE((SELECT a.receipts FROM retention_admission a WHERE a.channel_id=retained_usage.channel_id),0))) THEN RAISE(ABORT,'channel_retention_quota_exceeded') END;`;
            this.sql.exec(`CREATE TRIGGER retained_${name}_insert AFTER INSERT ON ${quote(name)} BEGIN ${change("NEW.", 1)} ${assert(MAX_RETAINED_BYTES - 64 * 1024)} END`);
            this.sql.exec(`CREATE TRIGGER retained_${name}_delete BEFORE DELETE ON ${quote(name)} BEGIN ${change("OLD.", -1)} END`);
            // Counters and cleanup cursors have a fixed integer charge. They must
            // still advance while old debt drains; a no-growth update admits no bytes.
            // Keep full accounting when its actual serialized charge changes.
            const chargeChanged = ["conversation_bucket_usage", "retention_push_counts", "rate_windows", "retention_cleanup", "history_gap_counts", "retention_deleted_channels", "retention_push_backfills", "retention_push_supersessions"].includes(name)
                ? ` WHEN (${bytes(columns, "OLD.")}) IS NOT (${bytes(columns, "NEW.")}) OR (${channel(name,columns,"OLD.")}) IS NOT (${channel(name,columns,"NEW.")})`
                : "";
            this.sql.exec(`CREATE TRIGGER retained_${name}_update AFTER UPDATE ON ${quote(name)}${chargeChanged} BEGIN ${change("OLD.", -1)} ${change("NEW.", 1)} ${assert(MAX_RETAINED_BYTES)} END`);
            markRetentionGuards(this.sql,name);
    }
    assertCoverage(): void {
        const names = [...TABLES.flatMap(([name]) => ["insert", "delete", "update"].map(action => `retained_${name}_${action}`)), "active_refs_insert", "active_refs_delete", "active_event_delete", "retained_ledger_insert", "retained_ledger_delete", "retained_ledger_update"];
        names.push(...["relay_conversations","conversation_bucket_usage","conversation_dispatch_cursors"].flatMap(table => ["insert","delete","update"].map(action => `retained_${table}_${action}`)),"conversation_bucket_insert","conversation_bucket_delete","conversation_bucket_update","conversation_channel_bucket","conversation_identity_insert","conversation_identity_delete","conversation_identity_lifecycle","conversation_gap_insert","conversation_gap_delete");
        names.push(...["insert","delete","update"].flatMap(action=>[`retained_retention_push_counts_${action}`,`retention_push_count_${action}`]));
        const count = this.sql.exec<{
            count: number;
        }>(`SELECT COUNT(*) AS count FROM sqlite_master WHERE type='trigger' AND name IN (SELECT value FROM json_each(?))`, JSON.stringify(names)).one().count;
        const bad = this.sql.exec<{
            count: number;
        }>("SELECT 1 AS count FROM retained_usage WHERE bytes<0 OR events<0 OR receipts<0 OR active_slots<0 OR active_bytes<0 OR queued<0 LIMIT 1").toArray()[0]?.count ?? 0;
        const totals = this.sql.exec("SELECT * FROM retained_totals WHERE singleton=1").toArray();
        if (count !== names.length || bad !== 0 || totals.length !== 1 || this.sql.exec("SELECT 1 FROM conversation_bucket_usage WHERE channel_id=''").toArray().length !== 1)
            throw new Error("retained_authority_unavailable");
    }
    private activeUsage(): {
        channel_id: string;
        slots: number;
        bytes: number;
    }[] {
        return this.sql.exec<{
            channel_id: string;
            slots: number;
            bytes: number;
        }>("SELECT u.channel_id,u.active_slots AS slots,u.active_bytes AS bytes FROM channels c CROSS JOIN conversation_bucket_usage u ON u.channel_id=c.channel_id WHERE u.active_slots>0 OR u.active_bytes>0 LIMIT 32").toArray();
    }
    activeCount(): number {
        return this.sql.exec<{
            count: number;
        }>("SELECT COUNT(*) AS count FROM active_event_refs").one().count;
    }
    activeBytes(): number { return this.sql.exec<{bytes:number}>("SELECT active_bytes AS bytes FROM retained_totals WHERE singleton=1").one().bytes; }
    hasActiveRoom(bytes: number, slots = 1, channelId?: string): boolean {
        if (!Number.isSafeInteger(bytes) || !Number.isSafeInteger(slots))
            return false;
        const rows = this.activeUsage();
        const total = this.sql.exec<{slots:number;bytes:number}>("SELECT active_slots AS slots,active_bytes AS bytes FROM retained_totals WHERE singleton=1").one();
        const totalSlots = total.slots + slots;
        const totalBytes = total.bytes + bytes;
        if (totalSlots < 0 || totalBytes < 0 || totalSlots > MAX_APP_EVENTS || totalBytes > MAX_UNDELIVERED_BYTES)
            return false;
        if (channelId === undefined)
            return true;
        channelId = this.bucket(channelId);
        const previous = rows.find(row => row.channel_id === channelId);
        const projected = { channel_id: channelId, slots: (previous?.slots ?? 0) + slots, bytes: (previous?.bytes ?? 0) + bytes };
        if (projected.slots < 0 || projected.bytes < 0 || projected.slots > MAX_CHANNEL_ACTIVE_EVENTS || projected.bytes > MAX_CHANNEL_ACTIVE_BYTES)
            return false;
        const next = [...rows.filter(row => row.channel_id !== channelId), projected];
        return next.reduce((sum, row) => sum + Math.max(0, row.slots - RESERVED_EVENTS), 0) <= MAX_APP_EVENTS - MAX_CHANNELS_PER_GATEWAY * RESERVED_EVENTS &&
            next.reduce((sum, row) => sum + Math.max(0, row.bytes - RESERVED_BYTES), 0) <= MAX_UNDELIVERED_BYTES - MAX_CHANNELS_PER_GATEWAY * RESERVED_BYTES;
    }
    add(sequence: number, channelId: string, byteCost: number): void {
        this.sql.exec("INSERT INTO active_event_refs VALUES(?,?,?)", sequence, channelId, byteCost);
        const rows = this.activeUsage(), current = rows.find(row => row.channel_id === this.bucket(channelId));
        const reserve = new Map(this.sql.exec<{ channel_id: string; bytes: number }>("SELECT channel_id,bytes FROM retention_admission WHERE channel_id IN ('',?)",channelId).toArray().map(row=>[row.channel_id,row.bytes]));
        if (this.retainedUsage().bytes > MAX_RETAINED_BYTES - 64 * 1024 + (reserve.get("") ?? 0))
            throw new Error("retained_byte_quota_exceeded");
        const retainedChannel = this.sql.exec<{
            bytes: number;
        }>("SELECT bytes FROM retained_usage WHERE channel_id=?", channelId).one();
        if (retainedChannel.bytes > MAX_CHANNEL_RETAINED_BYTES+(reserve.get(channelId) ?? 0))
            throw new Error("channel_retention_quota_exceeded");
        const total = this.sql.exec<{slots:number;bytes:number}>("SELECT active_slots AS slots,active_bytes AS bytes FROM retained_totals WHERE singleton=1").one();
        if (current === undefined || current.slots > MAX_CHANNEL_ACTIVE_EVENTS || current.bytes > MAX_CHANNEL_ACTIVE_BYTES ||
            total.slots > MAX_APP_EVENTS || total.bytes > MAX_UNDELIVERED_BYTES ||
            rows.reduce((sum, row) => sum + Math.max(0, row.slots - RESERVED_EVENTS), 0) > MAX_APP_EVENTS - MAX_CHANNELS_PER_GATEWAY * RESERVED_EVENTS ||
            rows.reduce((sum, row) => sum + Math.max(0, row.bytes - RESERVED_BYTES), 0) > MAX_UNDELIVERED_BYTES - MAX_CHANNELS_PER_GATEWAY * RESERVED_BYTES)
            throw new Error("active_dispatch_quota_exceeded");
    }
    demote(deviceId: string, generation: string, after: number, through: number): number[] {
        return this.sql.exec<{sequence:number}>(`DELETE FROM active_event_refs WHERE sequence IN (SELECT event_sequence FROM event_recipients
      WHERE device_id=? AND device_generation=? AND acknowledged=1 AND event_sequence>? AND event_sequence<=? LIMIT ${CLEANUP_BATCH_ROWS}) RETURNING sequence`, deviceId, generation, after, through).toArray().map(row=>row.sequence);
    }
    assertQueueRoom(channelId: string): void {
        const rows = this.sql.exec<{
            channel_id: string;
            count: number;
        }>("SELECT u.channel_id,u.queued AS count FROM channels c CROSS JOIN conversation_bucket_usage u ON u.channel_id=c.channel_id WHERE u.queued>0 LIMIT 32").toArray();
        const count = rows.find(row => row.channel_id === this.bucket(channelId))?.count ?? 0;
        if (count >= MAX_CHANNEL_INBOUND_QUEUE || this.sql.exec<{count:number}>("SELECT queued AS count FROM retained_totals WHERE singleton=1").one().count >= MAX_INBOUND_QUEUE ||
            count >= RESERVED_QUEUE && rows.reduce((sum, row) => sum + Math.max(0, row.count - RESERVED_QUEUE), 0) >= MAX_INBOUND_QUEUE - MAX_CHANNELS_PER_GATEWAY * RESERVED_QUEUE)
            throw new Error("inbound_queue_quota_exceeded");
    }
    private bucket(id: string): string {
        return this.sql.exec<{ bucket: string }>("SELECT COALESCE(legacy_channel_id,root_channel_id) AS bucket FROM relay_conversations WHERE conversation_id=?",id).toArray()[0]?.bucket ?? id;
    }
    retainedUsage(): {
        bytes: number;
        events: number;
        receipts: number;
    } {
        return this.sql.exec<{
            bytes: number;
            events: number;
            receipts: number;
        }>("SELECT bytes,events,receipts FROM retained_totals WHERE singleton=1").one();
    }
    retainedReceipts(): number {
        return this.sql.exec<{
            count: number;
        }>("SELECT receipts AS count FROM retained_totals WHERE singleton=1").one().count;
    }
}
