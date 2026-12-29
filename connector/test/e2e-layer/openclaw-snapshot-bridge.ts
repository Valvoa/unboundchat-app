// SPDX-License-Identifier: MIT
import { createInterface } from 'node:readline';
import { DeliveryStore } from '../../src/core/store';
import { Application } from '../../src/core/application';
import { MediaService } from '../../src/core/media';
import { OpenClawBindings } from '../../src/core/engines';
import type { AppTransport } from '../../src/core/app-transport';
import { E2EStore } from '../../src/e2e/store';
import { E2EAppTransport } from '../../src/e2e/transport';
import { queueAppSnapshot } from '../../src/e2e/state-snapshot';
import { createIdentity } from '../../src/e2e/pairing';
import { hex, publicKey, random } from '../../src/e2e/crypto';
import { openEnvelope, signList } from '../../src/e2e/wire';
import { FakeGateway } from '../openclaw/fake-gateway';

async function until(check: () => boolean) {
  const end = performance.now() + 5000;
  while (!check()) {
    if (performance.now() > end) throw Error('fixture_timeout');
    await Bun.sleep(5);
  }
}

/** Uses the hosted creation path, not the legacy test shortcut that deletes
 * the initial root. Only loopback traffic and synthetic private test content. */
export async function openclawSnapshot(directory: string, binding: string) {
  const core = new DeliveryStore(directory), gateway = new FakeGateway();
  core.createOpenClawBinding('fixture-openclaw', gateway.url, binding);
  const store = new E2EStore(core.db, random(32)), self = createIdentity(), phone = createIdentity(true), owner = random(32);
  const list = signList({ v: 1, binding, epoch: 1, previous: '00'.repeat(32), owner_key: hex(publicKey('Ed25519', owner)), connector: self.device, devices: [phone.device] }, 'owner', owner);
  store.install(list, list.body.owner_key);
  const transport = new E2EAppTransport(store, binding, self, { send: async () => {}, receive: async () => null, close: async () => {} }, () => {});
  // Snapshot encryption is real; this seam sends the phone's admitted action
  // directly, as in the adapter tests. Witnessed dispatch has its own tests.
  // Prompt events need their E2E review, as on the real path; without one the
  // transport shows a prompt as plain text.
  const local: AppTransport = { attach() {}, publish: d => transport.publish(d), reviewPrompt: review => transport.reviewPrompt(review), transient() {}, async close() {} };
  const media = new MediaService(core), app = new Application(core, local, media, () => {});
  const engines = new OpenClawBindings(core, media, local); app.engines = engines; transport.attach(app);
  const scope = transport.enrollScope(phone.device.id);
  const query = { protocolVersion: 3 as const, ...scope, accept: store.get<any>(binding, 'scope', phone.device.id).accept };
  const opened = () => store.outgoing(binding, self.device.id).map(e => openEnvelope(e, phone.device.id, phone.encryption, list));
  try {
    engines.sync(); await until(() => engines.state(binding) === 'connected' && core.conversations(binding).some(c => c.origin === 'agent_thread'));
    queueAppSnapshot(store, binding, self, transport, app);
    return {
      snapshot: opened().filter(p => p.operation === 'conversations_result').map(p => p.body), scope,
      async send(action: any) {
        const accepted = await app.submit(binding, query, action);
        const session = gateway.requests.filter(r => r.method === 'chat.send').at(-1)!.params.sessionKey;
        gateway.chat(session, `run-${action.clientMessageId}`, 'delta', 1, { deltaText: 'OpenClaw ' });
        gateway.chat(session, `run-${action.clientMessageId}`, 'final', 2, { deltaText: 'reply' });
        await until(() => core.number(binding, 'feed') === 3);
        const conversation = core.conversation(binding, action.conversationId);
        await app.mutate(binding, query, conversation.conversationId, { channelId: conversation.channelId, expectedRevision: conversation.revision, clientActionId: crypto.randomUUID(), title: 'Updated' }, false);
        queueAppSnapshot(store, binding, self, transport, app);
        return { accepted, sends: gateway.requests.filter(r => r.method === 'chat.send').length, page: app.events(binding, query, 0, 100), snapshot: opened().filter(p => p.operation === 'conversations_result').at(-1)!.body };
      },
      /** Phone send, then Stop before OpenClaw's first token. */
      async stopBeforeToken(action: any) {
        await app.submit(binding, query, action);
        await until(() => core.number(binding, 'feed') === 1);
        const stopped = await app.submit(binding, query, { type: 'stop_run', channelId: action.channelId, conversationId: action.conversationId, clientActionId: crypto.randomUUID() });
        // Stop's rows, if any, are journaled before its acceptance returns.
        return { stopped, page: app.events(binding, query, 0, 100) };
      },
      /** A user row typed in OpenClaw's own UI, then a short one, imported from history. */
      async userRow(length: number) {
        const session = gateway.sessions[0].key;
        gateway.history.set(session, [{ id: 'long-user', role: 'user', content: 'u'.repeat(length) }, { id: 'after-long', role: 'user', content: 'after the long row' }]);
        gateway.event('sessions.changed', {});
        await until(() => (app.events(binding, query, 0, 100) as any).events.some((e: any) => e.content === 'after the long row'));
        return { page: app.events(binding, query, 0, 100) };
      },
      /** An unanswered exec approval card, then OpenClaw's approval-request-failed
       * tool result, imported from history. Pages are E2E-projected (prompt versions). */
      async approvalDenied() {
        const session = gateway.sessions[0].key, command = 'echo private-denied-command';
        const reason = `Exec denied (gateway id=denied-card, approval-request-failed): ${command}`;
        const page = (after: number) => transport.projectPage(app.events(binding, query, after, 100)) as any;
        const card = () => (page(0).events as any[]).filter(e => e.metadata.contentKind === 'prompt');
        gateway.event('exec.approval.requested', { id: 'denied-card', request: { sessionKey: session, command, toolCallId: 'call-denied' }, expiresAtMs: Date.now() + 600000 });
        await until(() => card().length === 1);
        const shown = page(0), after = core.number(binding, 'feed');
        gateway.history.set(session, [{ role: 'toolResult', toolName: 'exec', toolCallId: 'call-denied', isError: true, content: [{ type: 'text', text: reason }] }]);
        gateway.event('sessions.changed', {});
        // The adapter emits the edit and its row in one synchronous step, so
        // both are imported by the time the edit is seen.
        await until(() => card().length === 2);
        return { command, reason, shown, after, page: page(after) };
      },
      async close() { await engines.close(); await transport.close(); await gateway.close(); store.destroy(); core.close(); },
    };
  } catch (error) { await engines.close(); await transport.close(); await gateway.close(); store.destroy(); core.close(); throw error; }
}

if (import.meta.main) {
  let fixture: Awaited<ReturnType<typeof openclawSnapshot>> | undefined;
  try {
    for await (const line of createInterface({ input: process.stdin })) {
      const input = JSON.parse(line);
      if (!fixture) {
        fixture = await openclawSnapshot(input.directory, input.binding);
        process.stdout.write(JSON.stringify({ snapshot: fixture.snapshot, scope: fixture.scope }) + '\n');
      } else process.stdout.write(JSON.stringify(input.approvalDenied ? await fixture.approvalDenied() : input.userRow ? await fixture.userRow(input.userRow) : input.stopBeforeToken ? await fixture.stopBeforeToken(input.action) : await fixture.send(input.action)) + '\n');
    }
  } finally { await fixture?.close(); }
}
