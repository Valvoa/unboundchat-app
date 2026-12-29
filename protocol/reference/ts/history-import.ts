// SPDX-License-Identifier: MIT
/** history_import_v1 is carried only inside the authenticated app_v3 stream. */
export const historyImport = 'history_import_v1';
export type ImportCursor = { after: number; offset: number };
export type HistoryRequest =
  | { command: 'list'; after: string; limit: number }
  | { command: 'begin'; job: string; session: string }
  | { command: 'page'; job: string; cursor: ImportCursor }
  | { command: 'cancel' | 'resume'; job: string };
export function validateHistoryRequest(v: any): asserts v is HistoryRequest {
  const keys: Record<string, string[]> = { list: ['command', 'after', 'limit'], begin: ['command', 'job', 'session'], page: ['command', 'job', 'cursor'], cancel: ['command', 'job'], resume: ['command', 'job'] };
  const exact = (o: any, fields: string[]) => o && typeof o === 'object' && !Array.isArray(o) && Object.keys(o).sort().join() === [...fields].sort().join();
  const token = (s: any, cap: number) => typeof s === 'string' && s.length <= cap && !/[\x00-\x1f\x7f]/.test(s);
  const integer = (n: any) => Number.isSafeInteger(n) && n >= 0;
  if (!v || typeof v.command !== 'string' || !Object.hasOwn(keys, v.command) || !exact(v, keys[v.command]!)) throw Error('invalid_shape');
  if (v.command === 'list') {
    if (!token(v.after, 200) || !integer(v.limit) || v.limit < 1 || v.limit > 20) throw Error('invalid_shape');
  } else {
    if (typeof v.job !== 'string' || !/^[a-f0-9]{32}$/.test(v.job)) throw Error('invalid_shape');
    if (v.command === 'begin' && (!token(v.session, 200) || !v.session)) throw Error('invalid_shape');
    if (v.command === 'page' && (!exact(v.cursor, ['after', 'offset']) || !integer(v.cursor.after) || !integer(v.cursor.offset))) throw Error('invalid_shape');
  }
}

export function validateHistoryResult(v: any): void {
  const fail = () => { throw Error('invalid_shape'); };
  const exact = (o: any, keys: string[]) => { if (!o || typeof o !== 'object' || Array.isArray(o) || Object.keys(o).sort().join() !== [...keys].sort().join()) fail(); };
  const text = (s: any, cap: number, empty = true) => { if (typeof s !== 'string' || s.length > cap || !empty && !s || /[\x00-\x1f\x7f]/.test(s)) fail(); };
  const num = (n: any, cap = Number.MAX_SAFE_INTEGER) => { if (!Number.isSafeInteger(n) || n < 0 || n > cap) fail(); };
  const hex = (s: any, n: number) => { if (typeof s !== 'string' || !new RegExp(`^[a-f0-9]{${n * 2}}$`).test(s)) fail(); };
  const cursor = (c: any) => { exact(c, ['after', 'offset']); num(c.after); num(c.offset); };
  const session = (s: any) => {
    exact(s, ['session', 'conversation', 'importedFrom', 'title', 'startedAt', 'endedAt', 'messageCount', 'readOnly']);
    text(s.session, 200, false);
    if (!/^hi-[a-f0-9]{64}$/.test(s.conversation) || typeof s.importedFrom !== 'string' || !/^[a-zA-Z0-9_-]{1,64}$/.test(s.importedFrom)) fail();
    if (s.title !== null) text(s.title, 255);
    num(s.startedAt, 8640000000000000); if (s.endedAt !== null) num(s.endedAt, 8640000000000000);
    num(s.messageCount); if (s.readOnly !== true) fail();
  };
  if (!v || Buffer.byteLength(JSON.stringify(v)) > 49152) fail();
  if (v.command === 'list') {
    exact(v, ['command', 'sessions', 'next']);
    if (!Array.isArray(v.sessions) || v.sessions.length > 20) fail();
    v.sessions.forEach(session); if (v.next !== null) text(v.next, 200, false);
    return;
  }
  const page = v.command === 'page';
  if (!['begin', 'cancel', 'resume', 'page'].includes(v.command)) fail();
  exact(v, ['command', 'job', 'state', 'session', 'cursor', ...(page ? ['next', 'events'] : [])]);
  hex(v.job, 16); session(v.session); cursor(v.cursor);
  if (!['active', 'cancelled', 'complete'].includes(v.state)) fail();
  if (!page) return;
  cursor(v.next);
  if (!Array.isArray(v.events) || v.events.length > 16) fail();
  for (const e of v.events) {
    exact(e, ['id', 'message', 'role', 'text', 'at', 'offset', 'final', 'unavailableMedia']);
    hex(e.id, 32); hex(e.message, 32); text(e.role, 32, false);
    if (typeof e.text !== 'string' || [...e.text].length > 6000 || typeof e.final !== 'boolean') fail();
    num(e.at, 8640000000000000); num(e.offset); num(e.unavailableMedia, 10000);
  }
}
