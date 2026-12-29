// SPDX-License-Identifier: MIT
// Facts for the parallel stock approval scenario when its first answer's effect
// does not arrive (#2731). Used only by stock-approval.scenario.ts and its test.
// The text states facts and no cause: fixed state and code names, C/D, numbers
// and flags. Anything else is counted or printed as `unknown`, never echoed.

const code = 'reverse_first_missing';
const limit = 2048;
const states = ['open', 'submitted', 'acknowledged', 'response_window_closed', 'outdated', 'outcome_unknown'];
const known = ['hermes_approval_answer_blocked', 'hermes_approval_answer_replayed', 'hermes_approval_answer_unknown',
  'hermes_approval_answer_stale', 'hermes_approval_answer_already_resolved', 'hermes_approval_answer_dispatched',
  'hermes_approval_answer_resolved', 'dispatch_blocked'];
const windowRows = 1000;

/** `Date.now()` when each step completed. */
export type ReverseFirstMarks = { open?: number; secondAccepted?: number; firstEffect?: number; firstAccepted?: number };

export type ReverseFirstReads = {
  /** `Date.now()` when the test started. */
  startedAt: number;
  marks: ReverseFirstMarks;
  /** The latest prompt-event state of the first and the second card. */
  cardStates: () => readonly unknown[];
  /** The effects file's lines. */
  effects: () => readonly unknown[];
  /** The connector's ops rows as stored: JSON `{at, code, count}`, at most 1,000. */
  ops: () => readonly unknown[];
};

/** Waits for both effects; on `reverse_first_missing` only, the error also carries the facts. */
export async function reverseFirstStep(wait: () => Promise<unknown>, reads: ReverseFirstReads): Promise<void> {
  try {
    await wait();
  } catch (error) {
    if (!(error instanceof Error) || error.message !== code) throw error;
    let text: string;
    // The original failure wins over any failure of its own diagnostic.
    try { text = describeReverseFirst(reads, Date.now()); } catch { throw error; }
    throw Error(text);
  }
}

function attempt<T>(read: () => T): T | undefined {
  try { return read(); } catch { return undefined; }
}

export function describeReverseFirst(reads: ReverseFirstReads, failedAt: number): string {
  let incomplete = false;
  const time = (value: unknown, base: unknown) => {
    if (typeof value === 'number' && Number.isFinite(value) && typeof base === 'number' && Number.isFinite(base)) return String(Math.round(value - base));
    incomplete = true; return 'unknown';
  };
  const read = attempt(() => [...reads.cardStates()]);
  const state = (index: number) => {
    const value = read?.[index];
    if (typeof value === 'string' && states.includes(value)) return value;
    incomplete = true; return 'unknown';
  };
  const cards = `first=${state(0)} second=${state(1)}`;
  const { marks, startedAt } = reads;
  const elapsed = `ms open=${time(marks.open, startedAt)} second_accepted=${time(marks.secondAccepted, startedAt)}` +
    ` first_effect=${time(marks.firstEffect, startedAt)} first_accepted=${time(marks.firstAccepted, startedAt)} failure=${time(failedAt, startedAt)}`;

  const lines = attempt(() => [...reads.effects()]);
  let effects: string;
  if (lines) {
    const labels = lines.filter(line => line === 'C' || line === 'D');
    effects = `effects=${labels.join(',') || 'none'} other_lines=${lines.filter(line => line !== '' && line !== 'C' && line !== 'D').length}`;
  } else { incomplete = true; effects = 'effects=unknown'; }

  let ops: string, entries: string[] = [];
  const rows = attempt(() => [...reads.ops()]);
  if (rows) {
    const parsed = rows.map(row => attempt(() => JSON.parse(String(row)) as { at?: unknown; code?: unknown }));
    const valid = parsed.filter((row): row is { at: number; code: unknown } => typeof row?.at === 'number' && Number.isFinite(row.at));
    if (valid.length !== rows.length) incomplete = true;
    const full = rows.length >= windowRows;
    const since = marks.secondAccepted;
    let selected: typeof valid = [];
    if (typeof since === 'number' && Number.isFinite(since)) {
      if (valid.length > 0 && Math.min(...valid.map(row => row.at)) > since) incomplete = true;
      selected = valid.filter(row => row.at >= since);
    } else incomplete = true;
    if (full) incomplete = true;
    const other = selected.filter(row => !known.includes(row.code as string)).length;
    for (const name of known) {
      const times = selected.filter(row => row.code === name).map(row => row.at);
      if (times.length > 0) entries.push(`${name}=${times.length}@${time(times[0], marks.firstAccepted)}..${time(times[times.length - 1], marks.firstAccepted)}`);
    }
    ops = `ops rows_read=${rows.length} window_full=${full ? 'yes' : 'no'} since_second_accepted=${selected.length} other_codes=${other}`;
  } else { incomplete = true; ops = 'ops=unknown'; }

  const build = (truncated: boolean, kept: string[]) => {
    const flags = [incomplete && 'incomplete', truncated && 'truncated'].filter(Boolean).join(',') || 'none';
    // Times after `@` are ms relative to answer(first) accepted.
    return [code, cards, `flags=${flags}`, elapsed, effects, ops, ...kept].join(' ');
  };
  const bytes = (text: string) => Buffer.byteLength(text, 'utf8');
  if (bytes(build(false, entries)) <= limit) return build(false, entries);
  // The code-row summary goes first; the head (code, card states, flags) is never cut.
  while (entries.length > 0 && bytes(build(true, entries)) > limit) entries = entries.slice(0, -1);
  const text = build(true, entries);
  return bytes(text) <= limit ? text : text.slice(0, limit);
}
