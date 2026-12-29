// SPDX-License-Identifier: MIT
import { Database, constants } from 'bun:sqlite';
import { realpathSync, statSync } from 'node:fs';
import { pathToFileURL } from 'node:url';
import { createHash } from 'node:crypto';

export type Session = { id: string; source: string; title: string | null; started_at: number; ended_at: number | null; message_count: number; parent_session_id: string | null; end_reason: string | null; model_config: string | null; thread_id: string | null; chat_id: string | null };
export type ImportSession = { session: string; conversation: string; importedFrom: string; title: string | null; startedAt: number; endedAt: number | null; messageCount: number; readOnly: true };
export type SourceMessage = { id: number; role: string; content: string | null; timestamp: number; tool_calls: string | null; tool_call_id: string | null; tool_name: string | null; identity: string | null; uid: string | null; oversized: number };
export const digest = (v: string) => createHash('sha256').update(v).digest('hex');

/** Never falls back to a writable connection, creates a DB, or changes journal mode. */
export class HermesHistorySource {
  readonly db: Database;
  readonly stamp: string;
  constructor(readonly path: string) {
    const real = realpathSync(path), info = statSync(real);
    if (!info.isFile()) throw Error('history_source_invalid');
    this.stamp = `${info.dev}:${info.ino}`;
    this.db = new Database(`${pathToFileURL(real).href}?mode=ro`, constants.SQLITE_OPEN_READONLY | constants.SQLITE_OPEN_URI);
    try {
      this.db.exec('PRAGMA query_only=ON; PRAGMA busy_timeout=1000;');
      const columns = (table: string) => new Set(this.db.query<{ name: string }, []>(`PRAGMA table_info(${table})`).all().map(c => c.name));
      for (const [table, required] of Object.entries({ sessions: ['id', 'source', 'title', 'started_at', 'ended_at', 'message_count', 'parent_session_id', 'end_reason', 'model_config', 'thread_id', 'chat_id'], messages: ['id', 'session_id', 'role', 'content', 'timestamp', 'tool_calls', 'tool_call_id', 'tool_name', '_compressed_summary', 'display_identity', 'active', 'compacted', 'display_metadata', 'message_uid'] })) {
        const actual = columns(table);
        if (required.some(c => !actual.has(c))) throw Error('history_schema_unsupported');
      }
    } catch (error) { this.db.close(); throw error; }
  }
  close(): void { this.db.close(); }
  inventory(knownThreads: ReadonlySet<string>): { descriptor: ImportSession; ids: string[] }[] {
    // Bound metadata work too. Refuse an over-cap inventory rather than silently omit history.
    const rows = this.db.query<Session, []>(`SELECT
      CASE WHEN length(id)<=200 THEN id ELSE char(0) END id,
      CASE WHEN length(source)<=64 THEN source ELSE char(0) END source,
      CASE WHEN length(title)<=255 OR title IS NULL THEN title ELSE char(0) END title,
      started_at,ended_at,message_count,
      CASE WHEN length(parent_session_id)<=200 OR parent_session_id IS NULL THEN parent_session_id ELSE char(0) END parent_session_id,
      CASE WHEN end_reason='compression' THEN 'compression' ELSE NULL END end_reason,
      CASE WHEN model_config IS NULL THEN '{}' WHEN json_valid(model_config) THEN
        json_object('_branched_from',json_extract(model_config,'$._branched_from') IS NOT NULL,
                    '_delegate_from',json_extract(model_config,'$._delegate_from') IS NOT NULL,
                    '_reset_from',json_extract(model_config,'$._reset_from') IS NOT NULL)
        ELSE 'invalid' END model_config,
      CASE WHEN length(thread_id)<=200 THEN thread_id END thread_id,
      CASE WHEN length(chat_id)<=200 THEN chat_id END chat_id
      FROM sessions LIMIT 10001`).all();
    if (rows.length > 10000) throw Error('history_inventory_limit');
    for (const s of rows) {
      if (!s.id || /[\x00-\x1f\x7f]/.test(s.id + s.source + (s.title ?? '') + (s.parent_session_id ?? ''))) throw Error('history_source_invalid');
    }
    const byId = new Map(rows.map(s => [s.id, s]));
    const parent = (s: Session): Session | undefined => {
      const p = s.parent_session_id ? byId.get(s.parent_session_id) : undefined;
      if (!p || p.end_reason !== 'compression' || s.source === 'tool') return undefined;
      const config = JSON.parse(s.model_config ?? '{}');
      return config?._branched_from || config?._delegate_from || config?._reset_from ? undefined : p;
    };
    const groups = new Map<string, Session[]>();
    for (const row of rows) {
      if (row.source === 'tool') continue;
      let root = row; const seen = new Set([row.id]);
      for (let p = parent(root); p; p = parent(root)) {
        if (seen.has(p.id) || seen.size >= 1000) throw Error('history_chain_invalid');
        seen.add(p.id); root = p;
      }
      const group = groups.get(root.id) ?? []; group.push(row); groups.set(root.id, group);
    }
    return [...groups].filter(([, g]) => !g.some(s => s.source === 'relay' && (knownThreads.has(s.thread_id ?? '') || knownThreads.has(s.chat_id ?? '')))).map(([id, g]) => {
      const root = byId.get(id)!;
      const tip = [...g].sort((a, b) => b.started_at - a.started_at || b.id.localeCompare(a.id))[0]!;
      if (g.length > 1000 || !/^[a-zA-Z0-9_-]{1,64}$/.test(root.source) || root.id.length > 200 || root.title && root.title.length > 255) throw Error('history_source_invalid');
      return { descriptor: { session: id, conversation: '', importedFrom: root.source, title: tip.title ?? root.title, startedAt: Math.round(root.started_at * 1000), endedAt: tip.ended_at === null ? null : Math.round(tip.ended_at * 1000), messageCount: g.reduce((n, s) => n + s.message_count, 0), readOnly: true as const }, ids: g.map(s => s.id) };
    }).sort((a, b) => a.descriptor.session < b.descriptor.session ? -1 : 1);
  }
  highWater(): number { return (this.db.query<{ n: number }, []>('SELECT COALESCE(MAX(id),0) n FROM messages').get()!).n; }
  messages(ids: string[], after: number, through: number): SourceMessage[] {
    const placeholders = ids.map(() => '?').join(',');
    return this.db.query<SourceMessage, (string | number)[]>(`SELECT id, CASE WHEN length(message_uid)<=200 THEN message_uid END uid, CASE WHEN length(role)<=32 THEN role ELSE '' END role, CASE WHEN length(CAST(content AS BLOB))<=262144 THEN content END content, timestamp, CASE WHEN length(tool_call_id)<=200 THEN tool_call_id END tool_call_id, CASE WHEN length(tool_name)<=200 THEN tool_name END tool_name, CASE WHEN length(CAST(tool_calls AS BLOB))<=262144 THEN tool_calls END tool_calls, CASE WHEN length(display_identity)<=32 THEN lower(hex(display_identity)) END identity, (COALESCE(length(message_uid),0)>200 OR length(role)>32 OR COALESCE(length(tool_call_id),0)>200 OR COALESCE(length(tool_name),0)>200 OR COALESCE(length(display_identity),0)>32 OR COALESCE(length(CAST(content AS BLOB)),0)>262144 OR COALESCE(length(CAST(tool_calls AS BLOB)),0)>262144) oversized FROM messages WHERE session_id IN (${placeholders}) AND id>? AND id<=? AND _compressed_summary=0 AND (active=1 OR compacted=1) AND COALESCE(json_extract(CASE WHEN json_valid(display_metadata) THEN display_metadata ELSE '{}' END,'$.model_only'),0)=0 ORDER BY id LIMIT 33`).all(...ids, after, through);
  }
}
