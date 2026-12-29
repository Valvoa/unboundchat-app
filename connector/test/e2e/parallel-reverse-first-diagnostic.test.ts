// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { reverseFirstStep, type ReverseFirstMarks, type ReverseFirstReads } from './stock-approval-reverse-first';

// Synthetic inputs only: no stock Hermes, no Python, no network (#2967, #2731).
// Relay-secret-shaped: the enrolled secret is hex.
const secret = 'sentinel' + '5e'.repeat(28);
const path = '/home/sentinel/.hermes/SENTINEL_PATH/effects';
const card = (messageId: string, promptId: string, label: string, state: string) => ({
  messageId, content: `SENTINEL_CARD_CONTENT printf '${label}\\n' --token ${secret} > ${path}`,
  metadata: { contentKind: 'prompt', prompt: { promptId, state, body: 'SENTINEL_PROMPT_BODY',
    options: [{ id: 'once', label: 'SENTINEL_OPTION_LABEL' }] } },
});
const firstId = 'SENTINEL_MESSAGE_ID_FIRST', secondId = 'SENTINEL_MESSAGE_ID_SECOND';
const first = card(firstId, 'SENTINEL_PROMPT_ID_FIRST', 'C', 'open'), second = card(secondId, 'SENTINEL_PROMPT_ID_SECOND', 'D', 'open');

const startedAt = Date.now() - 60000;
const marks: ReverseFirstMarks = { open: startedAt + 10000, secondAccepted: startedAt + 11000, firstEffect: startedAt + 12500, firstAccepted: startedAt + 13000 };
const row = (code: string, at: number) => JSON.stringify({ at, code, count: 1 });
const relFirst = (ms: number) => marks.firstAccepted! + ms;

/** Drives the step the scenario runs, its wait forced to fail as the scenario's `until` does. */
async function fail(events: () => readonly unknown[], effects: () => readonly unknown[], ops: () => readonly unknown[], reads: Partial<ReverseFirstReads> = {}) {
  // The scenario's own card read: the latest prompt event of each card.
  const cardStates = () => [first, second].map(c => [...(events() as any[])].reverse().find(e => e.messageId === c.messageId)?.metadata.prompt.state);
  // The wait sees the effects file as stuck; the unreadable case is about the diagnostic's own read.
  const wait = async () => { let seen = 0; try { seen = effects().length; } catch {} if (seen !== 2) throw Error('reverse_first_missing'); };
  const error = await reverseFirstStep(wait, { startedAt, marks, cardStates, effects, ops, ...reads }).then(() => undefined, (e: unknown) => e);
  expect(error).toBeInstanceOf(Error);
  return (error as Error).message;
}
const settled = (firstState: string, secondState: string) => () => [first, second,
  card(secondId, 'SENTINEL_PROMPT_ID_SECOND', 'D', secondState), card(firstId, 'SENTINEL_PROMPT_ID_FIRST', 'C', firstState)];
const secondResolved = [row('hermes_approval_bridge_attach_ok', startedAt + 500), row('hermes_approval_answer_dispatched', relFirst(-1900)), row('hermes_approval_answer_resolved', relFirst(-1500))];

test('three outcomes give three diagnostics with both card states', async () => {
  const acknowledged = await fail(settled('acknowledged', 'acknowledged'), () => ['D'], () => [
    ...secondResolved,
    row('hermes_approval_answer_dispatched', relFirst(100)), row('hermes_approval_answer_resolved', relFirst(300))]);
  const closed = await fail(settled('response_window_closed', 'acknowledged'), () => ['D'], () => [
    ...secondResolved, row('hermes_approval_answer_already_resolved', relFirst(200))]);
  const submitted = await fail(settled('submitted', 'acknowledged'), () => ['D'], () => [
    ...secondResolved, row('dispatch_blocked', relFirst(150))]);

  for (const text of [acknowledged, closed, submitted]) {
    expect(text.split(' ')[0]).toBe('reverse_first_missing');
    expect(text).toContain(' flags=none ');
    expect(text).toContain('ms open=10000 second_accepted=11000 first_effect=12500 first_accepted=13000 failure=');
    expect(text).toContain('effects=D other_lines=0');
  }
  expect(acknowledged).toContain('first=acknowledged second=acknowledged');
  expect(acknowledged).toContain('ops rows_read=5 window_full=no since_second_accepted=4 other_codes=0');
  expect(acknowledged).toContain('hermes_approval_answer_dispatched=2@-1900..100');
  expect(acknowledged).toContain('hermes_approval_answer_resolved=2@-1500..300');

  expect(closed).toContain('first=response_window_closed second=acknowledged');
  expect(closed).toContain('hermes_approval_answer_already_resolved=1@200..200');
  expect(closed).toContain('hermes_approval_answer_resolved=1@-1500..-1500');

  expect(submitted).toContain('first=submitted second=acknowledged');
  expect(submitted).toContain('dispatch_blocked=1@150..150');
  expect(submitted).toContain('hermes_approval_answer_resolved=1@-1500..-1500');
  expect(submitted).not.toContain('already_resolved');
  expect(new Set([acknowledged, closed, submitted]).size).toBe(3);
});

test('a full ops window or an unreadable card state is unknown and incomplete', async () => {
  const full = await fail(settled('submitted', 'acknowledged'), () => ['D'],
    () => Array.from({ length: 1000 }, (_, i) => row('hermes_approval_answer_dispatched', relFirst(i - 3000))));
  expect(full).toContain('first=submitted second=acknowledged flags=incomplete ');
  expect(full).toContain('ops rows_read=1000 window_full=yes');

  const unreadable = await fail(() => [second], () => ['D'], () => secondResolved);
  expect(unreadable).toContain('first=unknown second=open flags=incomplete ');

  const thrown = await fail(() => { throw Error('SENTINEL_ERROR_MESSAGE'); }, () => { throw Error('SENTINEL_ERROR_MESSAGE'); },
    () => { throw Error('SENTINEL_ERROR_MESSAGE'); });
  expect(thrown).toContain('first=unknown second=unknown flags=incomplete ');
  expect(thrown).toContain('effects=unknown ops=unknown');

  // Rows older than answer(second) accepted were pruned: the window does not cover it.
  const late = await fail(settled('submitted', 'acknowledged'), () => ['D'], () => [row('dispatch_blocked', relFirst(150))]);
  expect(late).toContain('flags=incomplete ');

  const noMark = await fail(settled('submitted', 'acknowledged'), () => ['D'], () => secondResolved,
    { marks: { ...marks, firstAccepted: undefined as unknown as number } });
  expect(noMark).toContain('first_accepted=unknown');
  expect(noMark).toContain('hermes_approval_answer_resolved=1@unknown..unknown');
  expect(noMark).toContain('flags=incomplete ');
});

test('an oversized input stays within 2,048 bytes and keeps the head', async () => {
  const text = await fail(settled('submitted', 'acknowledged'), () => [...Array(5000).fill('D'), ...Array(5000).fill('C')],
    () => [...secondResolved, row('dispatch_blocked', relFirst(150))]);
  expect(Buffer.byteLength(text, 'utf8')).toBeLessThanOrEqual(2048);
  expect(text.startsWith('reverse_first_missing first=submitted second=acknowledged flags=truncated ')).toBe(true);
});

test('the diagnostic is content-free', async () => {
  const text = await fail(() => [first, second, card(firstId, 'SENTINEL_PROMPT_ID_FIRST', 'C', 'SENTINEL_STATE')],
    () => ['D', path, secret, 'SENTINEL_EFFECT_LINE'],
    () => [...secondResolved, row('sentinel_unlisted_code', relFirst(10)), 'SENTINEL_ERROR_MESSAGE not json',
      JSON.stringify({ at: relFirst(20), code: 'dispatch_blocked', count: 1, error: 'SENTINEL_ERROR_MESSAGE' })]);
  for (const sentinel of ['SENTINEL', 'sentinel', secret, path, firstId, secondId, 'printf', 'once', 'token']) expect(text).not.toContain(sentinel);
  expect(text).toContain('first=unknown second=open flags=incomplete ');
  expect(text).toContain('effects=D other_lines=3');
  expect(text).toContain('other_codes=1');
  expect(text).toMatch(/^[a-z0-9_=,.@ CD-]+$/);
});

test('a failing diagnostic leaves the original error, and other outcomes are untouched', async () => {
  const original = Error('reverse_first_missing');
  const reads = { get startedAt(): number { throw Error('SENTINEL_DIAGNOSTIC_FAILURE'); }, marks,
    cardStates: () => [], effects: () => [], ops: () => [] };
  expect(await reverseFirstStep(async () => { throw original; }, reads).catch(e => e)).toBe(original);
  expect(original.message).toBe('reverse_first_missing');

  const other = Error('reverse_second_missing');
  expect(await reverseFirstStep(async () => { throw other; }, reads).catch(e => e)).toBe(other);
  expect(other.message).toBe('reverse_second_missing');
  // A passing wait reads nothing.
  await reverseFirstStep(async () => {}, reads);
});
