// SPDX-License-Identifier: MIT
/** Remove the additive v17/v18 owners from a synthetic predecessor snapshot.
 * Production never drops authority tables to repair an unknown migration. */
export function downgradeRetainedHistoryFixture(sql: SqlStorage): void {
    downgradeConversationFixture(sql);
    downgradePushCountsFixture(sql);
    for (const { name } of sql.exec<{
        name: string;
    }>("SELECT name FROM sqlite_master WHERE type='trigger'").toArray()) {
        if (name.startsWith("retained_") || name.startsWith("active_refs_") || name === "active_event_delete")
            sql.exec(`DROP TRIGGER "${name}"`);
    }
    sql.exec("DROP INDEX IF EXISTS outbound_requests_channel_expiry");
    sql.exec("DROP INDEX IF EXISTS user_submissions_channel_expiry");
    for (const name of ["retention_push_supersessions", "retention_push_backfills", "retention_deleted_channels", "retention_cleanup", "history_gap_counts", "active_event_refs", "dispatch_fairness", "retained_usage", "retained_totals"])
        sql.exec(`DROP TABLE IF EXISTS "${name}"`);
    if (sql.exec<{ name: string }>("PRAGMA table_info(device_push_registrations)").toArray().some(column => column.name === "registered_at"))
        sql.exec("ALTER TABLE device_push_registrations DROP COLUMN registered_at");
    sql.exec("DELETE FROM _sql_schema_migrations WHERE version IN (17,18)");
}

/** Roll a current ledger back to genuine18, retaining every other meter. */
export function downgradeRetentionCleanupFixture(sql: SqlStorage): void {
    downgradePushCountsFixture(sql);
    for (const table of ["retention_push_supersessions", "retention_push_backfills", "retention_deleted_channels", "history_gap_counts", "retention_cleanup"]) {
        sql.exec(`DELETE FROM ${table}`);
        for (const action of ["insert", "delete", "update"]) sql.exec(`DROP TRIGGER retained_${table}_${action}`);
        sql.exec(`DROP TABLE ${table}`);
    }
    sql.exec("DROP INDEX IF EXISTS outbound_requests_channel_expiry");
    sql.exec("DROP INDEX IF EXISTS user_submissions_channel_expiry");
}

/** Genuine pre-reserve guards, including their original hard ceilings. */
export function downgradeRetentionAdmissionFixture(sql: SqlStorage, kv: SyncKvStorage): void {
    for (const trigger of sql.exec<{ name:string; sql:string }>("SELECT name,sql FROM sqlite_master WHERE type='trigger'").toArray()) {
        if (!trigger.sql.includes("FROM retention_admission")) continue;
        const body = trigger.sql.replace(/\+COALESCE\(\(SELECT (?:bytes|events|receipts) FROM retention_admission WHERE channel_id=''\),0\)/g,"")
            .replace(/\+COALESCE\(\(SELECT a\.(?:bytes|events|receipts) FROM retention_admission a WHERE a.channel_id=retained_usage.channel_id\),0\)/g,"");
        if (body===trigger.sql) throw new Error("fixture_guard_not_downgraded");
        sql.exec(`DROP TRIGGER "${trigger.name}"`);
        sql.exec(body);
    }
    for (const action of ["insert","delete","update"]) sql.exec(`DROP TRIGGER retained_retention_admission_${action}`);
    sql.exec("DROP TABLE retention_admission");
    for (const [key] of kv.list({prefix:"retention-guards:v3:"})) kv.delete(key);
}

/** The approved counter is private cleanup v2, independent of wire v18. */
export function downgradePushCountsFixture(sql: SqlStorage): void {
    if(sql.exec("SELECT name FROM sqlite_master WHERE name='retention_push_counts'").toArray().length===0) return;
    for(const action of ["insert","delete","update"]) sql.exec(`DROP TRIGGER retention_push_count_${action}`);
    sql.exec("DELETE FROM retention_push_counts");
    sql.exec("DROP TABLE retention_push_counts");
    const row=sql.exec<{cursor:number;due:number}>("SELECT cursor,due FROM retention_cleanup WHERE singleton=1").toArray()[0];
    const triggers=sql.exec<{name:string;sql:string}>("SELECT name,sql FROM sqlite_master WHERE type='trigger' AND tbl_name='retention_cleanup'").toArray();
    for(const trigger of triggers) sql.exec(`DROP TRIGGER "${trigger.name}"`);
    sql.exec("DROP TABLE retention_cleanup");
    sql.exec("CREATE TABLE retention_cleanup(singleton INTEGER PRIMARY KEY CHECK(singleton=1),version INTEGER NOT NULL CHECK(version=1),cursor INTEGER NOT NULL,due INTEGER NOT NULL)");
    if(row!==undefined) sql.exec("INSERT INTO retention_cleanup VALUES(1,1,?,?)",row.cursor,row.due);
    for(const trigger of triggers) sql.exec(trigger.sql);
}

/** Remove only v19's additive owners to model a real encrypted predecessor. */
export function downgradeConversationFixture(sql: SqlStorage): void {
    if (sql.exec("SELECT 1 FROM sqlite_master WHERE type='table' AND name='relay_conversations'").toArray().length === 0) return;
    sql.exec("DROP VIEW IF EXISTS conversation_scopes");
    for (const {name} of sql.exec<{name:string}>("SELECT name FROM sqlite_master WHERE type='trigger' AND name GLOB 'conversation_*'").toArray()) sql.exec(`DROP TRIGGER "${name}"`);
    for (const name of ["conversation_dispatch_cursors","conversation_bucket_usage","relay_conversations"]) {
        sql.exec(`DELETE FROM ${name}`);
        sql.exec(`DROP TABLE ${name}`);
    }
    sql.exec("DELETE FROM _sql_schema_migrations WHERE version=19");
}
