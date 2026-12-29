// SPDX-License-Identifier: MIT
import { AsyncLocalStorage } from "node:async_hooks";
import { ensureRetentionGuards } from "./retention-guards";

type Budget = {
  entry: string;
  op: string;
  totals: Map<string, number>;
  ops: Map<string, number>;
  rowsRead: number;
  rowsWritten: number;
  truncated: boolean;
  hasFrame: boolean;
};
const context = new AsyncLocalStorage<Budget>();
const labels = new AsyncLocalStorage<string>();
const MAX_LABELS = 32;
const OPS = new Set([
  "typing", "send", "prompt", "edit", "react", "send_media", "thread_create",
  "thread_rename", "get_chat_info", "delete", "pin", "unpin", "other",
]);

/** Labels and operations are fixed tokens. Never pass SQL, paths or wire text. */
export function sqlBudgetLabel<T>(label: string, work: () => T): T {
  return labels.run(label, work);
}

/** Observe only reads the owner already made; never drain or retain a cursor. */
export function observeSqlCursor<T extends Record<string, SqlStorageValue>>(
  cursor: SqlStorageCursor<T>, record: (delta: number) => void,
  failed: () => void, write: (delta: number) => void = () => {},
): SqlStorageCursor<T> {
  let observed = 0, written = 0;
  const sample = () => {
    try {
      const read = cursor.rowsRead;
      const changed=cursor.rowsWritten;
      if(!Number.isSafeInteger(read) || read<observed || !Number.isSafeInteger(changed) || changed<written) throw new Error("invalid_sql_cursor_counters");
      record(Math.max(0, read - observed));
      observed = read;
      write(Math.max(0,changed-written));
      written=changed;
    } catch (error) {
      // An incomplete measurement is reported as truncated, never a business failure.
      void error;
      failed();
    }
  };
  sample();
  const wrapIterator = <V>(iterator: IterableIterator<V>): IterableIterator<V> => ({
    next() { try { return iterator.next(); } finally { sample(); } },
    [Symbol.iterator]() { return this; },
  });
  return new Proxy(cursor, {
    get(target, property) {
      if (property === Symbol.iterator) return () => wrapIterator(target[Symbol.iterator]());
      if (property === "raw") return () => wrapIterator(target.raw());
      if (property === "toArray" || property === "one" || property === "next") {
        return () => { try { return target[property](); } finally { sample(); } };
      }
      return Reflect.get(target, property, target);
    },
  });
}

export function budgetSql(sql: SqlStorage): Pick<SqlStorage, "exec"> {
  return {
    exec<T extends Record<string, SqlStorageValue>>(query: string, ...bindings: SqlStorageValue[]): SqlStorageCursor<T> {
      ensureRetentionGuards(sql, query, budgetSql(sql));
      const cursor = sql.exec<T>(query, ...bindings);
      const budget = context.getStore();
      if (budget === undefined) return cursor;
      let label = labels.getStore() ?? "mutation";
      if (!budget.totals.has(label) && budget.totals.size >= MAX_LABELS - 1) {
        label = "other";
        budget.truncated = true;
      }
      const op = budget.op;
      return observeSqlCursor(cursor, (delta) => {
        budget.rowsRead += delta;
        budget.totals.set(label, (budget.totals.get(label) ?? 0) + delta);
        budget.ops.set(op, (budget.ops.get(op) ?? 0) + delta);
      }, () => { budget.truncated = true; },delta=>{budget.rowsWritten+=delta;});
    },
  };
}

export function sqlBudgetFrame(frame: unknown): void {
  const budget = context.getStore();
  if (budget === undefined || frame === null || typeof frame !== "object") return;
  const action: unknown = Reflect.get(frame, "action");
  const op: unknown = action !== null && typeof action === "object" ? Reflect.get(action, "op") : null;
  budget.op = typeof op === "string" && OPS.has(op) ? op : "other";
  if (!budget.hasFrame) {
    // The frame's admission/purge work happens before parsing its first line.
    const admission = budget.ops.get("other") ?? 0;
    budget.ops.delete("other");
    budget.ops.set(budget.op, admission);
    budget.hasFrame = true;
  }
}

export async function withSqlBudget<T>(entry: "fetch" | "webSocketMessage" | "alarm", work: () => Promise<T>): Promise<T> {
  if (context.getStore() !== undefined) return work();
  const budget: Budget = { entry, op: "other", totals: new Map(), ops: new Map(), rowsRead: 0, rowsWritten:0, truncated: false, hasFrame: false };
  return context.run(budget, async () => {
    try { return await work(); }
    finally {
      try {
        const top = [...budget.totals].sort((a, b) => b[1] - a[1]);
        const op = [...budget.ops].sort((a, b) => b[1] - a[1])[0]?.[0] ?? budget.op;
        if (budget.rowsRead > 2_000) console.log(JSON.stringify({
          kind: "sql_budget", entry, op, rowsRead: budget.rowsRead, rowsWritten:budget.rowsWritten, top,
          ...(budget.truncated ? { truncated: true } : {}),
        }));
      } catch (error) {
        // A broken log sink must not change the result of committed business work.
        void error;
        budget.truncated = true;
      }
    }
  });
}

/** Count physical KV records and calls without materializing unbounded lists.
 * Used by load tests alongside the same SQL cursor observer as production. */
export function observeKvStorage(kv: SyncKvStorage): () => {kvReads:number;kvWrites:number;kvCalls:number} {
  let kvReads=0,kvWrites=0,kvCalls=0;
  const get=kv.get,list=kv.list,put=kv.put,remove=kv.delete;
  kv.get=function<T>(key:string) {kvCalls++;kvReads++;return get.call(kv,key) as T|undefined;};
  kv.put=function<T>(key:string,value:T) {kvCalls++;kvWrites++;return put.call(kv,key,value);};
  kv.delete=function(key:string) {kvCalls++;kvWrites++;return remove.call(kv,key);};
  kv.list=function<T>(options?:SyncKvListOptions):Iterable<[string,T]> {
    kvCalls++;
    return {*[Symbol.iterator]() {for(const row of list.call(kv,options)) {kvReads++;yield row as [string,T];}}};
  };
  return ()=>{kv.get=get;kv.list=list;kv.put=put;kv.delete=remove;return {kvReads,kvWrites,kvCalls};};
}
