// SPDX-License-Identifier: MIT
import { expect } from 'bun:test';
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { capabilities } from '../core/helpers';
import { stockHermesTest } from '../helpers/stock-hermes';
import { approvalTransport } from '../helpers/approval-harness';
import { createConnectorCore } from '../../src/core/index';
import { connectNative } from '../../src/core/hermes-native-client';
import { reverseFirstStep, type ReverseFirstMarks } from './stock-approval-reverse-first';
import type { DurableEvent } from '../../../relay/src/conversation-protocol';
import type { DeliveryStore } from '../../src/core/store';
import type { NativeConnection } from '../../src/core/hermes-native-client';

const approvalLine = 'Your reply may answer another waiting request. To answer, reply /approve or /deny.';
const approvalLines = [approvalLine, 'Your reply may answer another waiting request. To answer, reply /approve.',
  'Your reply may answer another waiting request. To answer, reply /deny.'];

function observeApprovalFallback(store: DeliveryStore) {
  const receiptTimes = new Map<string, number>();
  const eventTimes = new Map<string, number>();
  const receipt = store.receipt.bind(store);
  const addEvent = store.addEvent.bind(store);
  store.receipt = <T>(binding: string, scope: string, key: string, fingerprint: string) => {
    if (scope === 'hermes_native_stock_ack' && !receiptTimes.has(key)) receiptTimes.set(key, performance.now());
    return receipt<T>(binding, scope, key, fingerprint);
  };
  store.addEvent = (event, delivery) => {
    addEvent(event, delivery);
    if (event.type === 'message_created' && event.direction === 'hermes_to_app' &&
        event.metadata.contentKind === 'text' && event.metadata.textFormat === 'plain' &&
        receiptTimes.has(event.messageId)) eventTimes.set(event.eventId, performance.now());
  };
  return (events: DurableEvent[], conversation: string, labels: readonly string[]) => {
    const items = new Map(labels.map(label => [label, [] as { hasLine: boolean; msAfterPrompt: number }[]]));
    const unattributed: { hasLine: boolean; msAfterPrompt: number }[] = [];
    for (const event of events) {
      const published = eventTimes.get(event.eventId), received = receiptTimes.get(event.messageId);
      if (event.conversationId !== conversation || published === undefined || received === undefined) continue;
      // The durable message ID is the Relay request ID. Use the original
      // receipt body for fixture attribution and check only the appended bytes.
      const action = receipt<{ action: { op: string; prompt_kind: string; content: string } }>(
        event.gatewayId, 'hermes_native_stock_pending', event.messageId, 'state',
      )?.value.action;
      const body = action?.content;
      const label = action?.op === 'prompt' && action.prompt_kind === 'approval' &&
        labels.find(candidate => body?.includes(`printf '${candidate}\\n'`));
      const entries = (label && items.get(label)) || unattributed;
      entries.push({ hasLine: approvalLines.some(line => event.content === body + '\n\n' + line),
        msAfterPrompt: Math.round((published - received) * 1000) / 1000 });
    }
    const summarize = (fallbackItems: typeof unattributed) => ({
      fallbackItemCount: fallbackItems.length, fallbackItems,
    });
    console.log('stock_approval_fallback', JSON.stringify({
      children: [...items.values()].map((entries, index) => ({ child: `child-${index + 1}`, ...summarize(entries) })),
      unattributed: summarize(unattributed),
    }));
  };
}

export type StockApprovalScenario = 'minimum' | 'main' | 'parallel' | 'session' | 'always' | 'native-session' | 'native-always'
  | 'delegated-typed' | 'delegated-timeout' | 'delegated-oldest' | 'delegated-card-gap';

/** The fixture's first stdin line. Only `parallel` and the delegated cases add keys. */
export function stockApprovalSeed(scenario: StockApprovalScenario, env: Record<string, string>) {
  const delegated = scenario.startsWith('delegated-');
  return JSON.stringify({ bootstrap: scenario === 'minimum' ? 'minimum' : 'native', env,
    // Inline joins the children in the parent's turn, the path where stock still registers cards.
    ...(scenario === 'parallel' ? { delegation: { gateway_mode: 'inline' } } : {}),
    // The default background path, with one child (two for oldest) and the children's own tool results.
    ...(delegated ? { children: scenario === 'delegated-oldest' ? 2 : 1, toolResults: true } : {}),
    ...(scenario === 'delegated-oldest' ? { queueOrder: true } : {}),
  }) + '\n';
}

const titles: Partial<Record<StockApprovalScenario, string>> = {
  minimum: 'stock minimum approval: native unavailable stays plain text and unanswered',
  // `parallel` keeps the default title on purpose: the PR gate checks it
  // (tool/ci/connector_tasks.dart). It runs with inline delegation, set in
  // stockApprovalSeed above.
  'delegated-typed': 'stock delegated approval (background delegation): one typed /approve runs the child command once',
  'delegated-timeout': 'stock delegated approval (background delegation): no answer refuses the child command at the time-out',
  'delegated-oldest': 'stock delegated approval (background delegation): one typed /approve answers only the oldest of two children',
  'delegated-card-gap': 'stock delegated approval (background delegation), known gap chatapp-yagur: no card, the conversation gets the text prompt',
};

export function stockApprovalScenario(scenario: StockApprovalScenario) {
  stockHermesTest(titles[scenario] ?? `stock native approval ${scenario}: exact targets through connector E2E, stock cards quarantined`, async ({ python, upstream }) => {
    const startedAt = Date.now();
    // Keep the direct socket within sun_path while confining every runtime write
    // to this worktree. Stock otherwise falls back to the system temporary dir.
    const dir = mkdtempSync(join(process.env.UNBOUND_CONNECTOR_TASK_ROOT ?? resolve(import.meta.dir, '..'), '.a-'));
    for (const name of ['h', 'home', 'tmp', 'config', 'cache', 'runtime', ...['A', 'B', 'C', 'D', 'E', 'F'].map(x => 'empty-' + x)]) mkdirSync(join(dir, name), { mode: 0o700 });
    let h!: Awaited<ReturnType<typeof approvalTransport>>;
    let reportFallback: ReturnType<typeof observeApprovalFallback> | undefined;
    let ops!: () => string[];
    const core = createConnectorCore({ async transport(store) {
      h = await approvalTransport(store);
      ops = () => store.logs(1000);
      if (process.env.UNBOUND_STOCK_APPROVAL_FALLBACK_COUNT === '1') reportFallback = observeApprovalFallback(store);
      return h.transport;
    } });
    const config = { dataDir: join(dir, 'connector'), hermes: { profileHomes: { default: join(dir, 'h') } }, listen: { host: '127.0.0.1', port: 0 } };
    const created = await core.createBinding(config, 'default'), running = await core.startConnector(config);
    const enrolled: any = await (await fetch(running.listenUrl + '/relay/enroll', { method: 'POST', body: JSON.stringify({ gatewayId: created.binding.id, enrollmentToken: created.enrollmentToken }) })).json();
    h.scope();
    const child = Bun.spawn([python, '-B', resolve(import.meta.dir, 'stock-approval.fixture.py')], { cwd: dir, stdin: 'pipe', stdout: 'pipe', stderr: 'pipe', env: {
      PATH: '/usr/bin:/bin', HOME: join(dir, 'home'), TMPDIR: join(dir, 'tmp'), HERMES_HOME: join(dir, 'h'), UNBOUND_APPROVAL_RUNTIME: dir,
      XDG_CONFIG_HOME: join(dir, 'config'), XDG_CACHE_HOME: join(dir, 'cache'), XDG_RUNTIME_DIR: join(dir, 'runtime'),
      PYTHONPATH: upstream, PYTHONDONTWRITEBYTECODE: '1', PYTHONUNBUFFERED: '1', NO_PROXY: '*',
      OPENAI_API_KEY: 'synthetic-loopback-only', HERMES_TELEMETRY_ENABLED: 'false',
    } });
    const stderr = new Response(child.stderr).text();
    const timer = setTimeout(() => child.kill(), 180000);
    let native: NativeConnection | undefined;
    const until = async <T>(read: () => T | Promise<T>, predicate: (value: T) => boolean, code: string, within = 45000) => {
      const end = performance.now() + within;
      while (performance.now() < end) { const value = await read(); if (predicate(value)) return value; await Bun.sleep(50); }
      throw Error(code);
    };
    const cards = () => {
      const latest = new Map<string, any>();
      for (const event of h.events()) if (event.metadata.contentKind === 'prompt') latest.set(event.messageId, event);
      return [...latest.values()];
    };
    const open = () => cards().filter(e => e.metadata.prompt.state === 'open');
    const effects = () => { try { return readFileSync(join(dir, 'effects'), 'utf8').trim().split('\n'); } catch (error) { if ((error as NodeJS.ErrnoException).code === 'ENOENT') return []; throw error; } };
    const root = created.binding.id;
    const receipts = () => h.encrypted.entries<any>(root, 'core_receipt').map(r => r.value.value);
    const nativeRecord = (event: any) => receipts().find(r => r?.promptId === event.metadata.prompt.promptId && r.target);
    let channel = '', conversation = '';
    const send = async (label: string) => {
      const result = await h.send('actions', { type: 'send_text', channelId: channel, conversationId: conversation, clientMessageId: crypto.randomUUID(), text: 'APPROVAL_' + label });
      expect(result.operation).toBe('actions_result');
    };
    const done = async (label: string) => until(() => h.events(), events => events.some(e => e.content === 'DONE_' + label), 'stock_turn_timeout');
    const answer = async (event: any, optionId = 'once', answerId = crypto.randomUUID()) => h.send('actions', {
      type: 'answer_prompt', channelId: channel, conversationId: conversation, promptMessageId: event.messageId,
      promptId: event.metadata.prompt.promptId, promptVersion: event.metadata.prompt.promptVersion, optionId, answerId,
    });
    try {
      child.stdin.write(stockApprovalSeed(scenario, { GATEWAY_RELAY_ID: enrolled.gatewayId, GATEWAY_RELAY_SECRET: enrolled.secret, GATEWAY_RELAY_URL: running.listenUrl }));
      const reader = child.stdout.getReader(); let buffer = '';
      while (!buffer.includes('\n')) { const part = await reader.read(); if (part.done) throw Error('stock_fixture_closed'); buffer += new TextDecoder().decode(part.value); }
      expect(JSON.parse(buffer.split('\n')[0]!)).toEqual({ ready: true });
      // Retained task evidence contains only fixture ownership, never enrollment
      // credentials or stock message contents. Readiness came from this child.
      const reports = process.env.UNBOUND_CONNECTOR_TEST_REPORT_DIR;
      if (reports) writeFileSync(join(reports, 'fixture.json'), JSON.stringify({
        scenario, python, upstream, pid: child.pid, root: dir, home: join(dir, 'home'),
        hermesHome: join(dir, 'h'), sqlite: join(config.dataDir, 'delivery.sqlite'),
        endpoint: running.listenUrl,
      }));
      if (scenario !== 'minimum') await until(() => h.codes(), codes => codes.includes('hermes_approval_bridge_attach_ok'), 'native_bridge_not_ready');
      const list = await h.send('conversations', { query: { protocolVersion: 3, accept: capabilities.join(','), ...h.scope(), after: 0, limit: 100 } });
      expect(list.operation).toBe('conversations_result');
      channel = list.body.conversations[0].channelId; conversation = crypto.randomUUID();
      if (scenario === 'minimum') {
        await send('A');
        // A real stock prompt receipt proves the guarded terminal call reached
        // stock's approval primitive; searching arbitrary text could pass vacuously.
        const stock = await until<any>(() => receipts().find(r => r?.action?.prompt_kind === 'approval'), Boolean, 'stock_approval_missing');
        const texts = () => h.phoneEvents().filter(e => e.content === stock.action.content + '\n\n' + approvalLine);
        await until(texts, values => values.length > 0, 'fallback_text_missing');
        const text = texts()[0];
        expect(text.metadata).toEqual({ version: 2, contentKind: 'text', textFormat: 'plain' });
        expect(text.content).toContain("rm -rf");
        expect((await h.send('actions', { type: 'answer_prompt', channelId: channel, conversationId: conversation,
          promptMessageId: text.messageId, promptId: stock.action.prompt_id, promptVersion: '0'.repeat(64),
          optionId: 'once', answerId: crypto.randomUUID() })).operation).toBe('error');
        // Cross multiple reconciliation polls: neither duplicate publication nor
        // a forged stock answer may resolve the pending command.
        await Bun.sleep(2200);
        expect(texts()).toHaveLength(1);
        expect(cards()).toHaveLength(0);
        expect(h.phoneEvents().filter(e => e.metadata.contentKind === 'prompt')).toHaveLength(0);
        expect(h.codes()).toContain('hermes_approval_native_unavailable');
        expect(h.codes()).toContain('hermes_approval_unavailable_mapping');
        expect(h.codes()).not.toContain('hermes_approval_stock_suppressed');
        expect(effects()).toEqual([]);
        expect(h.events().some(e => e.content === 'DONE_A')).toBe(false);
        child.stdin.write(JSON.stringify({ pending: true }) + '\n');
        let inspection = '';
        while (!inspection.includes('\n')) { const part = await reader.read(); if (part.done) throw Error('stock_fixture_closed'); inspection += new TextDecoder().decode(part.value); }
        expect(JSON.parse(inspection.split('\n')[0]!)).toEqual({ pendingApprovals: 1, resolvedPrompts: 0 });
        return;
      } else if (scenario.startsWith('delegated-')) {
        // Stock's default background delegation. The fixture keeps the parent's
        // second model call open, so no completion re-enters during the case.
        const labels = scenario === 'delegated-oldest' ? ['C', 'D'] : ['C'];
        const stockPrompt = (label: string) => receipts().find(r => r?.action?.prompt_kind === 'approval' &&
          String(r.action.content).includes(`printf '${label}\\n'`));
        // The durable text item exactly as published to the phone: the child's
        // stock prompt, then the instruction line (chatapp-yagur, #1239).
        const textIndex = (label: string) => {
          const content = stockPrompt(label)?.action.content;
          return content === undefined ? -1 : h.phoneEvents().findIndex((e: any) => e.metadata?.contentKind === 'text' &&
            approvalLines.some(line => e.content === content + '\n\n' + line));
        };
        const textItem = (label: string) => h.phoneEvents()[textIndex(label)];
        // Each child's own terminal result, as stock returned it to the child's model.
        const results = () => { try { return readFileSync(join(dir, 'tool-results'), 'utf8').trim().split('\n').map(line => JSON.parse(line) as { label: string; content: string }); } catch (error) { if ((error as NodeJS.ErrnoException).code === 'ENOENT') return []; throw error; } };
        const result = (label: string) => JSON.parse(results().find(r => r.label === label)!.content);
        const typed = async (text: string) => expect((await h.send('actions', { type: 'send_text', channelId: channel,
          conversationId: conversation, clientMessageId: crypto.randomUUID(), text })).operation).toBe('actions_result');
        await send('PAIR');
        if (scenario === 'delegated-card-gap') {
          const release = /v\d+\.\d+\.\d+/.exec(upstream)?.[0] ?? /__release_date__ = "([^"]+)"/.exec(readFileSync(join(upstream, 'hermes_cli', '__init__.py'), 'utf8'))?.[1] ?? 'unknown';
          const back = `chatapp-yagur: delegated-child approval cards are back on Hermes ${release}; retire this known-gap check and restore the background card assertions`;
          const neither = 'chatapp-yagur: the delegated-child approval reaches neither a card nor the conversation';
          const seen = await until(() => ({ cards: open().length, text: textIndex('C') >= 0 }), v => v.cards > 0 || v.text, neither).catch(() => { throw Error(neither); });
          if (seen.cards > 0) throw Error(back);
          // Cross several reconciliation polls: a late card still means the gap closed.
          await Bun.sleep(2200);
          if (open().length > 0) throw Error(back);
          expect(open()).toHaveLength(0);
          expect(textItem('C').metadata).toEqual({ version: 2, contentKind: 'text', textFormat: 'plain' });
          expect(effects()).toEqual([]);
          return;
        }
        await until(() => labels.map(textIndex), indexes => indexes.every(i => i >= 0), 'delegated_text_missing');
        expect(effects()).toEqual([]);
        if (scenario === 'delegated-typed') {
          await typed('/approve');
          await until(results, values => values.length === 1, 'delegated_result_missing');
          expect(result('C').exit_code).toBe(0);
          expect(effects()).toEqual(['C']);
          await Bun.sleep(2200);
          expect(effects()).toEqual(['C']);
          expect(results()).toHaveLength(1);
        } else if (scenario === 'delegated-timeout') {
          // approvals.timeout is 60 s in the fixture config.
          await until(results, values => values.length === 1, 'delegated_timeout_missing', 90000);
          expect(effects()).toEqual([]);
          expect(result('C')).toMatchObject({ status: 'blocked', exit_code: -1 });
        } else {
          // "Oldest" is Hermes's own queue order, recorded by the fixture when both approvals were
          // enqueued. The order the texts reached the phone can differ: it is set later, at notify.
          const queue = () => { try { return JSON.parse(readFileSync(join(dir, 'queue-order'), 'utf8')) as string[]; } catch (error) { if ((error as NodeJS.ErrnoException).code === 'ENOENT') return []; throw error; } };
          const [first, second] = await until(queue, order => order.length === 2, 'queue_order_missing') as [string, string];
          expect([first, second].sort()).toEqual(['C', 'D']);
          await typed('/approve');
          await until(effects, values => values.length === 1, 'oldest_effect_missing');
          await until(results, values => values.length === 2, 'oldest_second_timeout_missing', 90000);
          expect(effects()).toEqual([first]);
          expect(result(first).exit_code).toBe(0);
          expect(result(second)).toMatchObject({ status: 'blocked', exit_code: -1 });
        }
        return;
      } else if (scenario === 'parallel') {
        await send('PAIR');
        const marks: ReverseFirstMarks = {};
        const pair = await until(open, cards => cards.length === 2, 'parallel_cards_missing', 75000);
        marks.open = Date.now();
        const first = pair[0], second = pair[1];
        expect(nativeRecord(first).target.session_id).toBe(nativeRecord(second).target.session_id);
        expect(nativeRecord(first).target.execution_generation).toBe(nativeRecord(second).target.execution_generation);
        const label = (e: any) => e.content.includes("printf 'C\\n'") ? 'C' : 'D';
        expect(effects()).toEqual([]);
        expect((await answer(second)).operation).toBe('actions_result');
        marks.secondAccepted = Date.now();
        await until(effects, values => values.length === 1, 'reverse_second_missing');
        marks.firstEffect = Date.now();
        expect(effects()).toEqual([label(second)]);
        expect(open().map(e => e.messageId)).toEqual([first.messageId]);
        expect((await answer(second)).operation).toBe('error');
        expect((await answer(first)).operation).toBe('actions_result');
        marks.firstAccepted = Date.now();
        await reverseFirstStep(() => until(effects, values => values.length === 2, 'reverse_first_missing'), { startedAt, marks, effects, ops,
          cardStates: () => [first, second].map(card => cards().find(e => e.messageId === card.messageId)?.metadata.prompt.state) });
        expect(effects()).toEqual([label(second), label(first)]);
        writeFileSync(join(dir, 'pair-finished'), 'done\n'); await done('PAIR');
      } else if (scenario.endsWith('session') || scenario.endsWith('always')) {
        const choice = scenario.endsWith('session') ? 'session' : 'always';
        await send('A'); const a = (await until(open, cards => cards.length === 1, 'grant_card_missing'))[0];
        expect(a.metadata.prompt.options.map((o: any) => o.id)).toEqual(['once', 'session', 'always', 'deny']);
        if (scenario.startsWith('native-')) {
          native = await connectNative(join(dir, 'h'), () => {}, () => {});
          const target = nativeRecord(a).target;
          await native.rpc('session.resume', { session_id: target.session_id });
          expect((await native.rpc('approval.respond', { session_id: target.session_id,
            execution_generation: target.execution_generation, prompt_id: target.prompt_id, choice })).status).toBe('resolved');
        } else expect((await answer(a, choice)).operation).toBe('actions_result');
        await done('A'); expect(effects()).toEqual(['A']);
        await until(open, values => values.length === 0, 'grant_settlement_missing');
        // The same pattern in the same session now follows stock's scope grant.
        await send('B'); await done('B'); expect(effects()).toEqual(['A', 'B']);
        expect(cards()).toHaveLength(1);
        child.stdin.write(JSON.stringify({ inspect: true }) + '\n');
        let inspection = '';
        while (!inspection.includes('\n')) { const part = await reader.read(); if (part.done) throw Error('stock_fixture_closed'); inspection += new TextDecoder().decode(part.value); }
        expect(JSON.parse(inspection.split('\n')[0]!).persistentGrant).toBe(choice === 'always');
        conversation = crypto.randomUUID(); await send('E');
        if (choice === 'session') {
          const e = (await until(open, values => values.length === 1, 'session_scope_leaked'))[0];
          expect((await answer(e, 'deny')).operation).toBe('actions_result');
          await done('E'); expect(effects()).toEqual(['A', 'B']);
        } else {
          await done('E'); expect(effects()).toEqual(['A', 'B', 'E']);
          expect(cards()).toHaveLength(1);
        }
      } else {
        await send('A'); const a = (await until(open, cards => cards.length === 1, 'A_missing'))[0];
        expect(a.metadata.prompt.options.map((o: any) => o.id)).toEqual(['once', 'session', 'always', 'deny']);
        expect(a.metadata.prompt.promptVersion).toMatch(/^[a-f0-9]{64}$/);
        const answerId = crypto.randomUUID();
        expect((await answer(a, 'once', answerId)).operation).toBe('actions_result');
        await done('A'); expect(effects()).toEqual(['A']);
        expect((await answer(a, 'once', answerId)).operation).toBe('actions_result');
        expect(effects()).toEqual(['A']);
        await send('B'); const b = (await until(open, cards => cards.length === 1, 'B_missing'))[0];
        expect(b.messageId).not.toBe(a.messageId);
        expect((await answer(a)).operation).toBe('error');
        await Bun.sleep(300); expect(open().map(e => e.messageId)).toEqual([b.messageId]); expect(effects()).toEqual(['A']);
        expect((await answer(b, 'deny')).operation).toBe('actions_result'); await done('B'); expect(effects()).toEqual(['A']);
        await send('E'); const e = (await until(open, cards => cards.length === 1, 'E_missing'))[0];
        // A separate same-user native responder settles this exact request.
        native = await connectNative(join(dir, 'h'), () => {}, () => {});
        const saved = nativeRecord(e);
        expect(saved).toBeDefined();
        await native.rpc('session.resume', { session_id: saved.target.session_id });
        expect((await native.rpc('approval.respond', { session_id: saved.target.session_id, execution_generation: saved.target.execution_generation, prompt_id: saved.target.prompt_id, choice: 'deny' })).status).toBe('resolved');
        await until(open, cards => cards.length === 0, 'external_settlement_not_closed');
        await done('E'); expect(effects()).toEqual(['A']);
      }
      await until(() => h.codes(), codes => codes.includes('hermes_approval_stock_suppressed'), 'stock_suppression_missing');
      expect(cards().every(e => h.encrypted.get<any>(root, 'prompt', e.metadata.prompt.promptId)?.review.action.method === 'approval.respond')).toBe(true);
      // Stock identifiers are not published or reviewable, even with a native
      // version and message ID copied into a forged E2E answer.
      const nativeCard = cards()[0];
      const stockId = receipts().find(r => r?.action?.prompt_kind === 'approval')?.action.prompt_id;
      expect(stockId).toMatch(/^[a-f0-9]{6}\.[a-f0-9]{8}$/);
      expect(stockId).not.toBe(nativeCard.metadata.prompt.promptId);
      expect((await h.send('actions', { type: 'answer_prompt', channelId: channel, conversationId: conversation,
        promptMessageId: nativeCard.messageId, promptId: stockId, promptVersion: nativeCard.metadata.prompt.promptVersion, optionId: 'once', answerId: crypto.randomUUID() })).operation).toBe('error');
      expect(h.codes()).toContain('hermes_approval_mapping_ok');
      expect(h.codes()).toContain('hermes_approval_bridge_attach_ok');
      if (!scenario.startsWith('native-') || scenario.endsWith('session')) expect(h.codes()).toContain('hermes_approval_answer_resolved');
      expect(h.codes()).toContain('hermes_approval_settled');
      expect(h.codes()).not.toContain('hermes_approval_native_unavailable');
    } finally {
      clearTimeout(timer); native?.close(); child.stdin.end();
      if (child.exitCode === null) child.kill(); await child.exited; await stderr;
      try {
        reportFallback?.(h.events(), conversation, scenario === 'parallel' || scenario === 'delegated-oldest' ? ['C', 'D']
          : scenario.startsWith('delegated-') ? ['C'] : scenario === 'main' ? ['A', 'B', 'E'] : ['A']);
      } finally {
        await running.stop(); await h.close(); rmSync(dir, { recursive: true, force: true });
      }
    }
  }, 190000, scenario !== 'minimum');

}
