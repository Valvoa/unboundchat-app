// SPDX-License-Identifier: MIT
import { Database, constants } from 'bun:sqlite';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import type { ConversationDescriptor } from '../../../relay/src/conversation-protocol';
import type { DeliveryStore } from './store';

/** Pending/receipt RPCs deliberately omit producer provenance. Read stock's
 * canonical admission identity in its served profile, never a writable mirror. */
export function ownsAdmission(store: DeliveryStore, id: string, route: ConversationDescriptor,
  home: string, session: string, admission: string, input: string, generation: number): boolean {
  let db: Database | undefined;
  try {
    const uri = pathToFileURL(join(home, 'state.db')); uri.searchParams.set('mode', 'ro');
    db = new Database(uri.href, constants.SQLITE_OPEN_READONLY | constants.SQLITE_OPEN_URI);
    db.exec('PRAGMA query_only=ON; PRAGMA busy_timeout=100;');
    const row = db.query<{ principal_id: string }, [string, string, string, number]>(
      'SELECT principal_id FROM session_admissions WHERE admission_id=? AND target_session_id=? AND request_id=? AND generation=?')
      .get(admission, session, input, generation);
    if (!row) return false;
    const binding = store.binding(id);
    // Single-profile stock leaves source.profile null; multiplex stock stamps
    // the profile name. Both are anchored to this native connection's home.
    return [null, binding.profile].some(profile => {
      // Stock constructs this principal with Python's ASCII-escaped JSON.
      // Compare its exact identity even for non-ASCII profile names.
      const identity = JSON.stringify([profile, 'relay', route.channelId, route.threadId, binding.owner_id])
        .replace(/[\u007f-\uffff]/g, character => '\\u' + character.charCodeAt(0).toString(16).padStart(4, '0'));
      return row.principal_id === 'messaging:' + identity;
    });
  } catch (error) {
    store.log('hermes_crash_recovery_ownership_degraded'); return false;
  } finally { db?.close(); }
}
