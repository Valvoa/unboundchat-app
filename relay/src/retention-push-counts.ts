// SPDX-License-Identifier: MIT
import { budgetSql } from "./sql-budget";

export const PUSH_COUNT_COLUMNS = ["device_id", "delivery_count", "cursor"] as const;
const PUSH_COUNT_PAGE = 80;

/** The empty ID owns the shared history cursor; real device IDs are nonempty.
 * Counts cover rowids <= cursor until -1 marks completion. Triggers use that
 * same frontier, so concurrent writes cannot be missed or counted twice. */
export class RetentionPushCounts {
  private readonly sql: Pick<SqlStorage,"exec">;
  constructor(sql: SqlStorage) { this.sql=budgetSql(sql); }

  install(): void {
    this.sql.exec(`CREATE TABLE retention_push_counts(device_id TEXT PRIMARY KEY NOT NULL,
      delivery_count INTEGER NOT NULL CHECK(delivery_count>=0),cursor INTEGER,
      CHECK((device_id='' AND delivery_count=0 AND cursor IS NOT NULL AND cursor>=-1) OR (device_id!='' AND cursor IS NULL)))`);
    const covered=(prefix:string)=>`EXISTS(SELECT 1 FROM retention_push_counts WHERE device_id='' AND (cursor=-1 OR ${prefix}rowid<=cursor))`;
    const add=(prefix:string)=>`INSERT INTO retention_push_counts(device_id,delivery_count,cursor)
      SELECT ${prefix}device_id,1,NULL WHERE ${covered(prefix)}
      ON CONFLICT(device_id) DO UPDATE SET delivery_count=delivery_count+1;`;
    const remove=(prefix:string)=>`UPDATE retention_push_counts SET delivery_count=delivery_count-1
      WHERE device_id=${prefix}device_id AND ${covered(prefix)};
      DELETE FROM retention_push_counts WHERE device_id=${prefix}device_id AND delivery_count=0;`;
    this.sql.exec(`CREATE TRIGGER retention_push_count_insert AFTER INSERT ON push_deliveries BEGIN ${add("NEW.")} END`);
    this.sql.exec(`CREATE TRIGGER retention_push_count_delete BEFORE DELETE ON push_deliveries BEGIN ${remove("OLD.")} END`);
    this.sql.exec(`CREATE TRIGGER retention_push_count_update AFTER UPDATE OF device_id,rowid ON push_deliveries
      WHEN OLD.device_id!=NEW.device_id OR OLD.rowid!=NEW.rowid BEGIN ${remove("OLD.")} ${add("NEW.")} END`);
  }

  /** Caller owns the transaction. One physical page, even if every job belongs
   * to one device. The last short page commits completion with its counts. */
  advance(): void {
    const cursor=this.sql.exec<{cursor:number}>("SELECT cursor FROM retention_push_counts WHERE device_id=''").one().cursor;
    if(cursor===-1) return;
    const rows=this.sql.exec<{rowid:number;device_id:string}>("SELECT rowid,device_id FROM push_deliveries WHERE rowid>? ORDER BY rowid LIMIT ?",cursor,PUSH_COUNT_PAGE).toArray();
    const counts=new Map<string,number>();
    for(const row of rows) counts.set(row.device_id,(counts.get(row.device_id) ?? 0)+1);
    for(const [device,count] of counts) this.sql.exec(`INSERT INTO retention_push_counts VALUES(?,?,NULL)
      ON CONFLICT(device_id) DO UPDATE SET delivery_count=delivery_count+excluded.delivery_count`,device,count);
    this.sql.exec("UPDATE retention_push_counts SET cursor=? WHERE device_id=''",rows.length<PUSH_COUNT_PAGE ? -1 : rows.at(-1)!.rowid);
  }

  pending(): boolean {
    return this.sql.exec<{cursor:number}>("SELECT cursor FROM retention_push_counts WHERE device_id=''").one().cursor!==-1;
  }

  /** A bounded fallback is exact for small devices. Large unfinished counts
   * return unknown; the caller keeps the job and retries after more pages.
   * Never publish a partial count as terminal failure evidence. */
  exact(device:string): number | null {
    if(!this.pending()) return this.sql.exec<{delivery_count:number}>("SELECT delivery_count FROM retention_push_counts WHERE device_id=?",device).toArray()[0]?.delivery_count ?? 0;
    const rows=this.sql.exec("SELECT event_sequence FROM push_deliveries WHERE device_id=? LIMIT ?",device,PUSH_COUNT_PAGE+1).toArray();
    return rows.length<=PUSH_COUNT_PAGE ? rows.length : null;
  }
}
