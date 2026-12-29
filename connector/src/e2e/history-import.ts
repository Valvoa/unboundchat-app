// SPDX-License-Identifier: MIT
import type { DeliveryStore } from '../core/store';
import { HermesHistorySource, digest, type ImportSession } from '../core/hermes-history-source';
import { hermesStatePath } from '../core/hermes-state-path';
import { E2EStore } from './store';
import { validateHistoryRequest, validateHistoryResult, type HistoryRequest, type ImportCursor } from '../../../protocol/reference/ts/history-import';

type Job = { owner: string; session: ImportSession; ids: string[]; stamp: string; through: number; state: 'active' | 'cancelled' | 'complete'; next: ImportCursor };
export type HistoricalEvent = { id: string; message: string; role: string; text: string; at: number; offset: number; final: boolean; unavailableMedia: number };

/** All receipts and job state live in the connector's existing encrypted store. */
export class HistoryImports {
  constructor(readonly core: DeliveryStore, readonly store: E2EStore, readonly binding: string, readonly source = () => {
    const b = core.bindings().find(b => b.id === binding);
    if (b?.kind !== 'hermes') throw Error('unsupported_operation');
    return new HermesHistorySource(hermesStatePath(b.profile));
  }) {}
  handle(owner: string, input: unknown): unknown {
    const started = performance.now();
    this.core.log('history_import_started');
    try {
      validateHistoryRequest(input);
      this.core.log({ list: 'history_import_list', begin: 'history_import_begin', page: 'history_import_page', cancel: 'history_import_cancel', resume: 'history_import_resume' }[input.command]);
      const result = this.store.transaction(() => {
        const reply = this.dispatch(owner, input);
        validateHistoryResult(reply);
        return reply;
      });
      this.core.log((result as { state?: string }).state === 'cancelled' ? 'history_import_cancelled' : 'history_import_ok');
      if ((result as { state?: string }).state === 'complete') this.core.log('history_import_complete');
      return result;
    } catch (error) {
      this.core.log('history_import_failed');
      this.core.log(error instanceof Error && error.name === 'SQLiteError' ? 'history_error_sqlite' : 'history_error_exception');
      const known = ['history_schema_unsupported', 'history_profile_invalid', 'history_source_invalid', 'history_inventory_limit', 'history_chain_invalid', 'history_message_limit', 'history_source_changed', 'history_job_unavailable', 'history_cursor_invalid', 'history_session_unavailable', 'history_job_limit', 'history_import_cancelled', 'idempotency_conflict', 'invalid_shape', 'storage_overflow', 'limit_exceeded', 'unsupported_operation'];
      const code = error instanceof Error && known.includes(error.message) ? error.message : 'history_source_unavailable';
      this.core.log(code);
      throw Error(code);
    } finally { this.core.log('history_import_elapsed', Math.round(performance.now() - started)); }
  }
  private inventory(source: HermesHistorySource) {
    const threads = this.core.db.query<{ id: string; thread_id: string | null }, [string]>('SELECT id,thread_id FROM conversations WHERE binding_id=? LIMIT 10001').all(this.binding);
    if (threads.length > 10000) throw Error('history_inventory_limit');
    return source.db.transaction(() => source.inventory(new Set([this.core.binding(this.binding).root_id, ...threads.flatMap(t => [t.id, ...(t.thread_id ? [t.thread_id] : [])])])))().map(s => ({ ...s, descriptor: { ...s.descriptor, conversation: `hi-${digest(`${this.binding}\0${s.descriptor.session}`)}` } }));
  }
  private dispatch(owner: string, r: HistoryRequest): unknown {
    if (r.command === 'cancel' || r.command === 'resume') {
      const job = this.job(owner, r.job);
      if (job.state !== 'complete') job.state = r.command === 'cancel' ? 'cancelled' : 'active';
      this.store.put(this.binding, 'history_job', r.job, job);
      return { command: r.command, job: r.job, state: job.state, session: job.session, cursor: job.next };
    }
    if (r.command === 'page') {
      const job = this.job(owner, r.job);
      if (job.state === 'cancelled') throw Error('history_import_cancelled');
      const key = `${r.job}_${r.cursor.after}_${r.cursor.offset}`;
      const saved = this.store.get(this.binding, 'history_page', key);
      if (saved) return saved;
      if (r.cursor.after !== job.next.after || r.cursor.offset !== job.next.offset || job.state === 'complete') throw Error('history_cursor_invalid');
      const source = this.source();
      try {
        if (source.stamp !== job.stamp) throw Error('history_source_changed');
        const rows = source.messages(job.ids, r.cursor.after, job.through);
        let next = { ...r.cursor }; const events: HistoricalEvent[] = [];
        let processed = 0;
        for (const row of rows.slice(0, 32)) {
          if (row.oversized) throw Error('history_message_limit');
          const identity = row.uid ? digest(`uid:${row.uid}`) : row.identity || digest(JSON.stringify([row.role, row.content, row.timestamp, row.tool_call_id, row.tool_calls, row.tool_name]));
          const identityKey = digest(`${job.session.conversation}\0${identity}`), rowKey = digest(`${job.session.conversation}\0row:${row.id}`);
          // UIDs survive stock cloning and edits. Old null-UID rows retain a
          // protected identity/row alias across jobs and compression generations.
          const byIdentity = this.store.get<string>(this.binding, 'history_identity', identityKey);
          const byRow = this.store.get<string>(this.binding, 'history_row', rowKey);
          const message = byIdentity ?? byRow ?? digest(`${job.session.conversation}\0${row.uid ? `uid:${row.uid}` : row.id}`);
          if (!byIdentity) this.store.put(this.binding, 'history_identity', identityKey, message);
          if (!byRow) this.store.put(this.binding, 'history_row', rowKey, message);
          const seen = `${r.job}_${identity}`;
          if (this.store.get(this.binding, 'history_seen', seen)) { next = { after: row.id, offset: 0 }; processed++; continue; }
          const content = displayText(row.content, row.tool_calls, code => this.core.log(code));
          const chars = [...content.text], offset = next.offset;
          if (offset > chars.length) throw Error('history_source_changed');
          const text = chars.slice(offset, offset + 6000).join(''), final = offset + 6000 >= chars.length;
          const event: HistoricalEvent = { id: digest(`${message}\0${offset}`), message, role: row.role, text, at: Math.round(row.timestamp * 1000), offset, final, unavailableMedia: content.unavailable };
          const candidate = final ? { after: row.id, offset: 0 } : { after: next.after, offset: offset + 6000 };
          const packed = { command: 'page', job: r.job, state: 'complete', session: job.session, cursor: r.cursor, next: candidate, events: [...events, event] };
          if (Buffer.byteLength(JSON.stringify(packed)) > 49152) {
            if (!events.length) throw Error('history_message_limit');
            break;
          }
          events.push(event); next = candidate;
          if (final) { this.store.put(this.binding, 'history_seen', seen, true); processed++; }
          if (!final || events.length >= 16) break;
        }
        const exhausted = rows.length < 33 && processed === rows.length;
        job.next = next; job.state = exhausted ? 'complete' : 'active';
        const result = { command: 'page', job: r.job, state: job.state, session: job.session, cursor: r.cursor, next, events };
        this.store.put(this.binding, 'history_page', key, result);
        this.store.put(this.binding, 'history_job', r.job, job);
        this.core.log('history_import_progress', events.length);
        return result;
      } finally { source.close(); }
    }
    if (r.command === 'begin') {
      const existing = this.store.get<Job>(this.binding, 'history_job', r.job);
      if (existing) {
        if (existing.owner !== owner || existing.session.session !== r.session) throw Error('idempotency_conflict');
        return { command: 'begin', job: r.job, state: existing.state, session: existing.session, cursor: { after: 0, offset: 0 } };
      }
      if ((this.store.db.query<{ n: number }, [string]>("SELECT COUNT(*) n FROM e2e_state WHERE binding=? AND kind='history_job'").get(this.binding)?.n ?? 0) >= 10000) throw Error('history_job_limit');
    }
    const source = this.source();
    try {
      const { inventory, through } = source.db.transaction(() => ({ inventory: this.inventory(source), through: source.highWater() }))();
      if (r.command === 'list') {
        const candidates = inventory.filter(s => s.descriptor.session > r.after), sessions = candidates.slice(0, r.limit).map(s => s.descriptor);
        return { command: 'list', sessions, next: candidates.length > r.limit ? sessions.at(-1)!.session : null };
      }
      if (r.command !== 'begin') throw Error('invalid_shape');
      const selected = inventory.find(s => s.descriptor.session === r.session);
      if (!selected) throw Error('history_session_unavailable');
      const job: Job = { owner, session: selected.descriptor, ids: selected.ids, stamp: source.stamp, through, state: 'active', next: { after: 0, offset: 0 } };
      this.store.put(this.binding, 'history_job', r.job, job);
      this.store.put(this.binding, 'import_readonly', job.session.conversation, true);
      this.core.log('history_import_read_only');
      return { command: 'begin', job: r.job, state: job.state, session: job.session, cursor: job.next };
    } finally { source.close(); }
  }
  private job(owner: string, id: string): Job {
    const job = this.store.get<Job>(this.binding, 'history_job', id);
    if (!job || job.owner !== owner) throw Error('history_job_unavailable');
    return job;
  }
}
function displayText(content: string | null, toolCalls: string | null, observed: (code: string) => void): { text: string; unavailable: number } {
  if (content === null) return { text: toolCalls ?? '', unavailable: 0 };
  // Stock _encode_content marks structured content; plain JSON chat text stays text.
  const prefix = '\0json:';
  if (!content.startsWith(prefix)) return { text: content, unavailable: 0 };
  let decoded: unknown;
  try { decoded = JSON.parse(content.slice(prefix.length)); }
  catch (error) { observed('history_literal_text'); return { text: content, unavailable: 0 }; }
  if (typeof decoded === 'string') return { text: decoded, unavailable: 0 };
  const blocks = Array.isArray(decoded) ? decoded : [decoded];
  const text: string[] = []; let unavailable = 0;
  for (const b of blocks) {
    if (b && typeof b === 'object' && ['text', 'input_text', 'output_text'].includes(b.type) && typeof b.text === 'string') text.push(b.text);
    else if (b && typeof b === 'object' && ['image', 'image_url', 'input_image', 'audio', 'input_audio', 'video', 'video_url', 'file', 'document'].includes(b.type)) unavailable++;
    else text.push(JSON.stringify(b));
  }
  return { text: text.join('\n'), unavailable };
}
