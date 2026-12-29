// SPDX-License-Identifier: MIT
/** Synchronous transactions keep admission fences and delivery receipts atomic. */
export interface MailboxStorage {
  get<T>(key: string): T | undefined;
  put(key: string, value: unknown, expires?: number): void;
  delete(key: string): void;
  scan<T>(prefix: string, limit: number, after?: string): { key: string; value: T }[];
  /** At most `limit` keys in [from, to), in order, without reading any value. */
  keys(from: string, to: string, limit: number): string[];
  expired(now: number, limit: number): string[];
  transaction<T>(work: () => T): T;
}
export class MemoryMailboxStorage implements MailboxStorage {
  private rows = new Map<string, Readonly<{ value: unknown; expires: number | null }>>();
  get<T>(key: string): T | undefined { return structuredClone(this.rows.get(key)?.value) as T | undefined; }
  put(key: string, value: unknown, expires?: number): void { this.rows.set(key, { value: structuredClone(value), expires: expires ?? null }); }
  delete(key: string): void { this.rows.delete(key); }
  scan<T>(prefix: string, limit: number, after = ""): { key: string; value: T }[] {
    return [...this.rows.keys()].filter(k => k.startsWith(prefix) && k > after).sort().slice(0, limit).map(key => ({ key, value: this.get<T>(key)! }));
  }
  keys(from: string, to: string, limit: number): string[] { return [...this.rows.keys()].filter(k => k >= from && k < to).sort().slice(0, limit); }
  expired(now: number, limit: number): string[] {
    return [...this.rows].filter(([, row]) => row.expires !== null && row.expires <= now).sort(([a], [b]) => a < b ? -1 : a > b ? 1 : 0).slice(0, limit).map(([key]) => key);
  }
  transaction<T>(work: () => T): T {
    // Reads return clones and writes replace whole rows, so rollback can
    // retain the old rows without copying every attachment on each write.
    const before = new Map(this.rows);
    try { return work(); } catch (error) { this.rows = before; throw error; }
  }
}
/** The same SQL adapter works with DO SQLite and an embedded SQLite executor. */
export class SqlMailboxStorage implements MailboxStorage {
  constructor(private readonly sql: SqlStorage, private readonly atomic: <T>(work: () => T) => T) {
    sql.exec("CREATE TABLE IF NOT EXISTS e2e_mailbox (key TEXT PRIMARY KEY, value TEXT NOT NULL, expires INTEGER)");
    sql.exec("CREATE INDEX IF NOT EXISTS e2e_mailbox_expiry ON e2e_mailbox(expires) WHERE expires IS NOT NULL");
  }
  get<T>(key: string): T | undefined {
    const row = this.sql.exec<{ value: string }>("SELECT value FROM e2e_mailbox WHERE key=?", key).toArray()[0];
    return row ? JSON.parse(row.value) as T : undefined;
  }
  put(key: string, value: unknown, expires?: number): void {
    this.sql.exec("INSERT INTO e2e_mailbox VALUES(?,?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value, expires=excluded.expires", key, JSON.stringify(value), expires ?? null);
  }
  delete(key: string): void { this.sql.exec("DELETE FROM e2e_mailbox WHERE key=?", key); }
  scan<T>(prefix: string, limit: number, after = ""): { key: string; value: T }[] {
    return this.sql.exec<{ key: string; value: string }>("SELECT key,value FROM e2e_mailbox WHERE key>=? AND key<? AND key>? ORDER BY key LIMIT ?", prefix, prefix + "\uffff", after, limit).toArray().map(row => ({ key: row.key, value: JSON.parse(row.value) as T }));
  }
  /** A range of the primary-key index; the value column is never read. */
  keys(from: string, to: string, limit: number): string[] {
    return this.sql.exec<{ key: string }>("SELECT key FROM e2e_mailbox WHERE key>=? AND key<? ORDER BY key LIMIT ?", from, to, limit).toArray().map(row => row.key);
  }
  expired(now: number, limit: number): string[] {
    return this.sql.exec<{ key: string }>("SELECT key FROM e2e_mailbox WHERE expires<=? ORDER BY expires,key LIMIT ?", now, limit).toArray().map(row => row.key);
  }
  transaction<T>(work: () => T): T { return this.atomic(work); }
}
