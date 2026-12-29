// SPDX-License-Identifier: MIT
import { Database, constants } from 'bun:sqlite';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { parseHermesRelaySessionRoute } from '../../../relay/src/hermes-channel-routing';
import { CoreError, record } from '../shared/errors';

export interface ApprovalRoute { channelId: string; threadId: string | null; ownerId: string; rootMode: 'group' | 'dm'; }
export class ApprovalMappingUnavailable extends CoreError {
  constructor() { super('hermes_approval_mapping_read_failed', 503); }
}
/** The primary routing index selects the current session; chronology never does.
 * Both reads share a SQLite snapshot, including Hermes' live WAL. No migration,
 * writable fallback, mirror JSON, newest-row heuristic or lineage guessing.
 * Unreadable state throws ApprovalMappingUnavailable; null requires a readable
 * snapshot that cannot establish one valid route.
 */
export function readApprovalSession(home: string, route: ApprovalRoute, log: (code: string) => void): string | null {
  let db: Database | undefined;
  try {
    const uri = pathToFileURL(join(home, 'state.db')); uri.searchParams.set('mode', 'ro');
    db = new Database(uri.href, constants.SQLITE_OPEN_READONLY | constants.SQLITE_OPEN_URI);
    db.exec('PRAGMA query_only=ON; PRAGMA busy_timeout=100;');
    const source = db;
    return db.transaction(() => {
      const rows = source.query<{ session_key: string; entry_json: string | null }, []>(
        'SELECT session_key, CASE WHEN length(CAST(entry_json AS BLOB))<=1048576 THEN entry_json END entry_json FROM gateway_routing LIMIT 10001').all();
      if (rows.length > 10000) { log('hermes_approval_mapping_limit'); return null; }
      const matches = rows.filter(row => {
        const parsed = parseHermesRelaySessionRoute(row.session_key);
        return parsed?.chatId === route.channelId && parsed.threadId === route.threadId &&
          parsed.kind === (route.threadId === null ? route.rootMode : 'thread');
      });
      if (matches.length !== 1) { log(matches.length ? 'hermes_approval_mapping_ambiguous' : 'hermes_approval_mapping_missing'); return null; }
      const match = matches[0]!, entry = match.entry_json ? JSON.parse(match.entry_json) : null;
      const parsed = parseHermesRelaySessionRoute(match.session_key)!;
      if (!record(entry) || typeof entry.session_id !== 'string' || !entry.session_id || entry.session_id.length > 200 ||
        entry.session_key !== undefined && entry.session_key !== match.session_key || entry.platform !== 'relay' || entry.suspended === true ||
        !record(entry.origin) || entry.origin.platform !== 'relay' || entry.origin.chat_id !== route.channelId ||
        (entry.origin.thread_id ?? null) !== route.threadId || entry.origin.user_id !== route.ownerId ||
        parsed.ownerId !== null && parsed.ownerId !== route.ownerId) {
        log('hermes_approval_mapping_missing'); return null;
      }
      type Session = { id: string; source: string; chat_id: string; thread_id: string | null; parent_session_id: string | null; end_reason: string | null; fork: number };
      const read = source.query<Session, [string]>(`SELECT id,source,chat_id,thread_id,parent_session_id,end_reason,
        CASE WHEN model_config IS NULL THEN 0 WHEN NOT json_valid(model_config) THEN 1 ELSE
          (json_extract(model_config,'$._branched_from') IS NOT NULL OR json_extract(model_config,'$._delegate_from') IS NOT NULL OR json_extract(model_config,'$._reset_from') IS NOT NULL) END fork
        FROM sessions WHERE id=? LIMIT 2`);
      let current = entry.session_id;
      const seen = new Set<string>();
      for (;;) {
        if (seen.has(current) || seen.size >= 256) { log('hermes_approval_mapping_ambiguous'); return null; }
        seen.add(current);
        const sessions = read.all(current);
        if (sessions.length > 1) { log('hermes_approval_mapping_ambiguous'); return null; }
        const session = sessions[0];
        if (!session || session.source !== 'relay' || session.chat_id !== route.channelId || session.thread_id !== route.threadId) {
          log('hermes_approval_mapping_missing'); return null;
        }
        // Stock SessionAuthority.logical_owner keeps compression's admission
        // identity at the root. Explicit reset/branch/delegate forks are new
        // conversations; never walk their parent into an older consent scope.
        if (!session.fork && session.parent_session_id) {
          const parents = read.all(session.parent_session_id);
          if (parents.length > 1) { log('hermes_approval_mapping_ambiguous'); return null; }
          if (parents[0]?.end_reason === 'compression') { current = session.parent_session_id; continue; }
        }
        log('hermes_approval_mapping_ok'); return session.id;
      }
    })();
  } catch (error) {
    // SQLite messages can contain filesystem paths. Only this stable stage code
    // is retained. An unreadable snapshot cannot establish a missing route.
    log('hermes_approval_mapping_read_failed'); throw new ApprovalMappingUnavailable();
  } finally { db?.close(); }
}
