// SPDX-License-Identifier: MIT
import { dirname } from 'node:path';
import type { ConversationDescriptor } from '../../../relay/src/conversation-protocol';
import type { DeliveryStore, QueueRow, ReceiptView } from './store';
import type { AppTransport, OutboundDelivery } from './app-transport';
import type { HermesActions } from './hermes-actions';
import { stockApprovalOptions } from './hermes-actions';
import type { Application } from './application';
import { hermesStatePath, type HermesStateConfig } from './hermes-title-sync';
import { connectNative, type NativeConnection, type NativeEvent } from './hermes-native-client';
import { HermesApprovalCards, nativeReviewHash, type ApprovalTarget, type NativePrompt, type ApprovalCard } from './hermes-approval-cards';
import { ApprovalMappingUnavailable, readApprovalSession } from './hermes-approval-mapping';
import { hash } from '../shared/security';
import { stableJson } from '../shared/wire';
import { CoreError, record, requireValue } from '../shared/errors';
import { engineLedger } from './secure-engine-dispatch';
import { HermesCrashRecovery } from './hermes-crash-recovery';

interface Attachment { route: ConversationDescriptor; session: string; generation: number; instance: string; profile: string; reviewable: boolean; }
interface Bridge { retired?: boolean; connection?: NativeConnection; routes: Map<string, Attachment>; busy?: Promise<void>; retryAt: number; mappingRetryAt?: number; attempt?: symbol; resuming?: boolean; buffered: NativeEvent[]; }
interface ProjectionEntry { id: string; projection: StockProjection; }
interface ProjectionIndex {
  view: ReceiptView<StockProjection>; revision: number;
  cards: ReceiptView<ApprovalCard>; cardRevision: number;
  turns: Map<string, ProjectionEntry[]>; polling: ProjectionEntry[]; unknown: ProjectionEntry[]; unknownCounts?: Map<string, number>;
}
const nativeTurn = (instance: string | null, profile: string | null, session: string | null, generation: number | null) => stableJson([instance, profile, session, generation]);
interface StockProjection { action: Record<string, unknown>; conversationId?: string; session: string | null; generation: number | null; instance: string | null; profile: string | null; waiting: boolean; suppressed?: boolean; priorCards?: string[]; coverage?: string[]; snapshots: number; }

/** Local-file integration with stock Hermes; all uncertainty fails closed. */
export class HermesApprovals {
  readonly cards: HermesApprovalCards;
  readonly recovery?: HermesCrashRecovery;
  private bridges = new Map<string, Bridge>();
  private projectionIndexes = new Map<string, ProjectionIndex>();
  private retirements = new Set<Promise<void>>();
  private mappingCodes = new Map<string, string>();
  private closed = false;
  private timer: ReturnType<typeof setInterval>;
  constructor(readonly store: DeliveryStore, readonly transport: AppTransport, readonly hermes: HermesActions,
    readonly offer: (delivery: OutboundDelivery) => void, readonly config: HermesStateConfig = {},
    readonly dial = connectNative, readonly kind: 'approval' | 'clarify' = 'approval',
    private readonly now: () => number = () => performance.now()) {
    this.cards = new HermesApprovalCards(store, transport, offer, kind);
    // Both kinds poll the same session on separate sockets. Recovery and its
    // output fence belong to the approval lane, which also serializes Discard.
    if (kind === 'approval') {
      const recovery = this.recovery = new HermesCrashRecovery(store, offer, id => hermes.flushRecovery(id, offer));
      hermes.recoveryBlocks = (id, conversation) => recovery.blocks(id, conversation);
    }
    this.log('hermes_approval_native_enabled');
    this.timer = setInterval(() => this.sync(), 1000); this.timer.unref();
  }
  private get stockScope() { return this.kind === 'approval' ? 'hermes_native_stock' : 'hermes_native_clarify_stock'; }
  private log(code: string) { this.store.log(code.replace('hermes_approval_', `hermes_${this.kind}_`)); }
  private home(id: string): string | null {
    const path = hermesStatePath(this.store.binding(id).profile, this.config);
    return path ? dirname(path) : null;
  }
  private bridge(id: string): Bridge {
    let bridge = this.bridges.get(id);
    if (!bridge) { bridge = { routes: new Map(), retryAt: 0, buffered: [] }; this.bridges.set(id, bridge); }
    return bridge;
  }
  private serial<T>(bridge: Bridge, run: () => Promise<T>): Promise<T> {
    const task = (bridge.busy ?? Promise.resolve()).then(() => { requireValue(!this.closed && !bridge.retired, 'native_stopped'); return run(); });
    const held = task.then(() => {}, error => { this.log('hermes_approval_bridge_operation_failed'); });
    bridge.busy = held;
    void held.then(() => { if (bridge.busy === held) delete bridge.busy; });
    return task;
  }
  private logUnavailable(reason: 'profile' | 'attach' | 'mapping' | 'review' | 'request'): void {
    this.log('hermes_approval_native_unavailable');
    const codes = { profile: 'hermes_approval_unavailable_profile', attach: 'hermes_approval_unavailable_attach', mapping: 'hermes_approval_unavailable_mapping', review: 'hermes_approval_unavailable_review', request: 'hermes_approval_unavailable_request' };
    this.log(codes[reason]);
  }
  private async connection(id: string, bridge: Bridge): Promise<NativeConnection> {
    requireValue(!this.closed && !bridge.retired, 'native_stopped');
    if (bridge.connection) return bridge.connection;
    requireValue(this.now() >= bridge.retryAt, 'native_backoff');
    const home = this.home(id);
    requireValue(home, 'native_profile_missing');
    try {
      const attempt = Symbol(); bridge.attempt = attempt;
      const connection = await this.dial(home, event => {
        if (!this.closed && !bridge.retired && bridge.attempt === attempt) this.event(id, event);
      }, () => {
        if (bridge.attempt !== attempt) return;
        delete bridge.connection; delete bridge.attempt; bridge.routes.clear(); bridge.buffered = [];
        if (!this.closed) this.log('hermes_approval_bridge_detached');
      });
      if (this.closed || bridge.retired || bridge.attempt !== attempt) { connection.close(); throw Error('native_stopped'); }
      bridge.connection = connection;
      this.log('hermes_approval_bridge_attach_ok');
      return connection;
    } catch (error) {
      bridge.retryAt = this.now() + 5000;
      this.log('hermes_approval_bridge_attach_failed');
      const reasons: Record<string, string> = {
        native_control_platform_unavailable: 'hermes_approval_control_platform_unavailable',
        native_control_permissions: 'hermes_approval_control_permissions',
        native_control_home_invalid: 'hermes_approval_control_home_invalid',
        native_control_pointer_invalid: 'hermes_approval_control_pointer_invalid',
        native_control_not_ready: 'hermes_approval_control_not_ready',
        native_control_origin_invalid: 'hermes_approval_control_origin_invalid',
        native_control_ticket_invalid: 'hermes_approval_control_ticket_invalid',
        native_profile_not_served: 'hermes_approval_control_profile_not_served',
        native_runtime_mismatch: 'hermes_approval_control_runtime_mismatch',
        native_control_timeout: 'hermes_approval_control_timed_out',
        native_connect_timeout: 'hermes_approval_control_timed_out',
        ENOENT: 'hermes_approval_control_missing',
      };
      const reason = error instanceof CoreError ? error.code : error instanceof Error ? error.message : '';
      const filesystemCode = (error as NodeJS.ErrnoException | null)?.code ?? '';
      this.log(reasons[reason] ?? reasons[filesystemCode] ?? 'hermes_approval_control_unavailable');
      throw error;
    }
  }
  private mapping(id: string, route: ConversationDescriptor): string | null {
    const home = this.home(id);
    if (!home) { this.logUnavailable('profile'); return null; }
    try {
      const session = readApprovalSession(home, { channelId: route.channelId, threadId: route.threadId,
        ownerId: this.store.binding(id).owner_id, rootMode: this.store.rootMode(id) }, code => {
          const key = id + ':' + route.conversationId;
          if (this.mappingCodes.get(key) !== code) { this.mappingCodes.set(key, code); this.log(code); }
        });
      delete this.bridge(id).mappingRetryAt;
      return session;
    } catch (error) {
      if (error instanceof ApprovalMappingUnavailable) this.bridge(id).mappingRetryAt = this.now() + 5000;
      throw error;
    }
  }
  private projectionIndex(id: string): ProjectionIndex {
    const view = this.store.receiptView<StockProjection>(id, this.stockScope + '_pending'), cards = this.cards.history(id);
    let index = this.projectionIndexes.get(id);
    if (index && index.view === view && index.revision === view.revision && index.cards === cards && index.cardRevision === cards.revision) return index;
    index = { view, revision: view.revision, cards, cardRevision: cards.revision, turns: new Map(), polling: [], unknown: [] };
    for (const [requestId, projection] of view.values) {
      const entry = { id: requestId, projection }, key = nativeTurn(projection.instance, projection.profile, projection.session, projection.generation);
      const turn = index.turns.get(key) ?? [];
      turn.push(entry); index.turns.set(key, turn);
      if (projection.session === null) index.unknown.push(entry);
      // Closed coverage cannot reopen. Its receipt still counts within its
      // original turn, but is absent from subsequent polling work.
      if (projection.waiting || projection.suppressed !== false && (!projection.coverage || projection.coverage.some(prompt => {
        const card = cards.values.get(prompt);
        return card && !['acknowledged', 'response_window_closed'].includes(card.state);
      }))) index.polling.push(entry);
    }
    this.projectionIndexes.set(id, index);
    return index;
  }
  private labels(id: string, identity: { instance: string; profile: string }, session: string, generation: number): Map<string, string> {
    const labels = new Map<string, string>();
    if (this.kind === 'clarify') return labels;
    for (const { projection: p } of this.projectionIndex(id).turns.get(nativeTurn(identity.instance, identity.profile, session, generation)) ?? []) {
      if (p.action.options === undefined) continue;
      // Translated labels remain a display catalog, never consent identity.
      for (const option of stockApprovalOptions(p.action.options)) {
        requireValue(!labels.has(option.id) || labels.get(option.id) === option.label, 'native_approval_labels_ambiguous');
        labels.set(option.id, option.label);
      }
    }
    return labels;
  }
  private async resume(id: string, route: ConversationDescriptor, bridge: Bridge): Promise<Attachment | null> {
    const session = this.mapping(id, route);
    if (!session) {
      bridge.routes.delete(route.conversationId);
      for (const card of this.cards.forConversation(id, route.conversationId))
        this.cards.settle(id, card, 'outdated');
      return null;
    }
    const connection = await this.connection(id, bridge);
    bridge.resuming = true;
    try {
      const snapshot = await connection.rpc('session.resume', { session_id: session });
      requireValue(snapshot.session_id === session && Number.isSafeInteger(snapshot.execution_generation) && Array.isArray(snapshot.prompts), 'native_snapshot_invalid');
      requireValue(bridge.connection === connection, 'native_connection_changed');
      await this.recovery?.reconcile(id, route, connection, snapshot,
        () => !this.closed && bridge.connection === connection && this.mapping(id, route) === session);
      requireValue(!this.closed && !bridge.retired && bridge.connection === connection, 'native_connection_changed');
      const attached = { route, session, generation: snapshot.execution_generation, instance: connection.instance, profile: connection.profile, reviewable: true };
      bridge.routes.set(route.conversationId, attached);
      // A valid subscription remains useful even if one prompt cannot be
      // reviewed. Publication failures must not tear down other subscriptions.
      try {
        attached.reviewable = this.cards.reconcile(id, route, connection, session, snapshot.execution_generation, snapshot.prompts,
          this.labels(id, connection, session, snapshot.execution_generation));
      } catch (error) { attached.reviewable = false; }
      if (!attached.reviewable) this.log('hermes_approval_snapshot_failed');
      return attached;
    } finally {
      bridge.resuming = false;
      const buffered = bridge.buffered.splice(0);
      for (const event of buffered) this.event(id, event);
    }
  }

  private event(id: string, event: NativeEvent): void {
    try {
      const bridge = this.bridges.get(id), connection = bridge?.connection;
      if (!connection || ![`${this.kind}.request`, `${this.kind}.settled`, 'session.replay_gap'].includes(event.type)) return;
      if (bridge.resuming) {
        if (bridge.buffered.length >= 256) {
          this.log('hermes_approval_snapshot_required'); connection.close();
        } else bridge.buffered.push(event);
        return;
      }
      const attached = [...bridge.routes.values()].filter(a => a.session === event.session_id);
      if (attached.length !== 1) return;
      const attachment = attached[0]!;
      // Recheck the persisted route before projecting an event from a retired
      // session subscription. Reset/compaction never retargets an old card.
      if (this.mapping(id, attachment.route) !== attachment.session) return;
      if (event.type === `${this.kind}.request`) {
        const prompt = event.payload as NativePrompt;
        this.cards.publish(id, attachment.route, connection, event.session_id, prompt,
          this.labels(id, connection, event.session_id, prompt.execution_generation));
      } else if (event.type === `${this.kind}.settled`) {
        for (const card of this.cards.forConversation(id, attachment.route.conversationId)) if (card.target.instance === connection.instance && card.target.profile === connection.profile && card.target.session_id === event.session_id && card.target.prompt_id === event.payload.prompt_id && card.target.execution_generation === event.payload.execution_generation)
          this.cards.settle(id, card, 'response_window_closed');
      } else if (event.type === 'session.replay_gap') {
        // The periodic resume is authoritative and repairs dropped subscriptions.
        this.log('hermes_approval_snapshot_required');
      }
    } catch (error) {
      // A routing read failure says nothing about prompt publication. Keep
      // stock text quarantined; the logged read failure schedules a snapshot.
      if (error instanceof ApprovalMappingUnavailable) return;
      this.log('hermes_approval_event_failed');
      const routes = [...this.bridges.get(id)!.routes.values()].filter(a => a.session === event.session_id);
      try { this.projections(id, true, new Map(routes.map(a => [a.route.conversationId, a]))); }
      catch (fallbackError) { this.log('hermes_approval_sync_failed'); }
    }
  }
  /** ACK first: stock registers the native request only after this call returns. */
  async stock(id: string, requestId: string, action: Record<string, unknown>): Promise<Record<string, unknown>> {
    const fingerprint = hash(stableJson(action));
    const old = this.store.receipt<Record<string, unknown>>(id, this.stockScope + '_ack', requestId, fingerprint);
    if (old) return old.value;
    const metadata = record(action.metadata) ? action.metadata : {};
    const binding = this.store.binding(id);
    requireValue(metadata.profile === undefined || metadata.profile === binding.profile, 'profile_mismatch', 403);
    requireValue(metadata.user_id === undefined || metadata.user_id === binding.owner_id, 'owner_mismatch', 403);
    requireValue(typeof action.chat_id === 'string' && typeof action.content === 'string', 'invalid_action');
    const route = this.store.route(id, action.chat_id, metadata.thread_id);
    const bridge = this.bridge(id);
    let attached: Attachment | null = null;
    try {
      attached = await this.serial(bridge, () => this.resume(id, route, bridge));
    } catch (error) { this.logUnavailable('attach'); }
    const fallback = !attached || !attached.reviewable || !this.transport.reviewPrompt;
    if (fallback) this.logUnavailable(!attached ? 'mapping' : 'review');
    const handled = fallback ? this.hermes.handle(id, requestId, action) : undefined;
    const result = handled?.result ?? { success: true, message_id: requestId };
    this.store.transaction(() => {
      this.store.admission(id, Buffer.byteLength(stableJson(action)) * 4 + 8192);
      this.store.saveReceipt(id, this.stockScope + '_ack', requestId, fingerprint, result, 200);
      // Early fallback is still a stock projection. Forgetting it lets its
      // eventual native card falsely cover a later post-ACK request.
      this.store.saveReceipt(id, this.stockScope + '_pending', requestId, 'state', { action, conversationId: route.conversationId,
        session: attached?.session ?? null, generation: attached?.generation ?? null, instance: attached?.instance ?? null,
        profile: attached?.profile ?? null, waiting: !fallback, suppressed: false,
        priorCards: this.cards.forConversation(id, route.conversationId, true).filter(c => c.target.instance === attached?.instance && c.target.profile === attached?.profile
          && c.target.session_id === attached?.session && c.target.execution_generation === attached?.generation).map(c => c.promptId), snapshots: 0 } satisfies StockProjection, 200);
    });
    if (handled?.delivery) this.offer(handled.delivery);
    return result;
  }
  private projections(id: string, nativeAvailable: boolean, unavailable = new Map<string, Attachment>()): void {
    const index = this.projectionIndex(id);
    if (!index.polling.length) return;
    // History contributes only to turns that still have unresolved presentation.
    const needed = new Set(index.polling.map(p => nativeTurn(p.projection.instance, p.projection.profile, p.projection.session, p.projection.generation)));
    const projections = [...needed].flatMap(key => index.turns.get(key) ?? []);
    const conversation = (p: StockProjection) => p.conversationId ?? this.store.route(id, p.action.chat_id as string, record(p.action.metadata) ? p.action.metadata.thread_id : undefined).conversationId;
    const turn = (conversationId: string, instance: string | null, profile: string | null, session: string | null, generation: number | null) => stableJson([conversationId, instance, profile, session, generation]);
    const stockCounts = new Map<string, number>(), nativeCounts = new Map<string, number>(), waitingCounts = new Map<string, number>();
    if (!index.unknownCounts) {
      index.unknownCounts = new Map();
      for (const { projection } of index.unknown) {
        const route = conversation(projection);
        index.unknownCounts.set(route, (index.unknownCounts.get(route) ?? 0) + 1);
      }
    }
    const unknownCounts = index.unknownCounts;
    for (const { projection: p } of projections) {
      const route = conversation(p), key = turn(route, p.instance, p.profile, p.session, p.generation);
      if (p.session === null) continue;
      stockCounts.set(key, (stockCounts.get(key) ?? 0) + 1);
      if (p.waiting) waitingCounts.set(key, (waitingCounts.get(key) ?? 0) + 1);
    }
    const routes = new Set(index.polling.map(p => conversation(p.projection)));
    const cards = [...routes].flatMap(route => [...this.cards.forConversation(id, route, true)]).filter(c => c.state !== 'outdated');
    for (const card of cards) {
      const t = card.target, key = turn(card.conversationId, t.instance, t.profile, t.session_id, t.execution_generation);
      nativeCounts.set(key, (nativeCounts.get(key) ?? 0) + 1);
    }
    for (const { id: requestId, projection } of index.polling) {
      const route = conversation(projection), failure = unavailable.get(route);
      const affected = failure && failure.instance === projection.instance && failure.profile === projection.profile
        && failure.session === projection.session && failure.generation === projection.generation;
      const available = nativeAvailable && !affected;
      // Recovery belongs to the failed turn's unresolved coverage. A later
      // publication failure must not revive historical settled confirmations.
      const restore = affected && projection.suppressed !== false && (!projection.coverage || projection.coverage.some(promptId => {
        const card = this.cards.get(id, promptId);
        return card && !['acknowledged', 'response_window_closed'].includes(card.state);
      }));
      if (!projection.waiting && !restore) continue;
      const key = turn(route, projection.instance, projection.profile, projection.session, projection.generation);
      // Cardinality only controls duplicate presentation, never request identity
      // or consent. A missing/unreviewable request must retain its stock text,
      // even when another request in this same turn has a valid native card.
      // Stock registers this request after ACK. Cards already present at ACK
      // cannot cover it. A new card may already be settled by the time we poll;
      // it still proves that its confirmation was delivered after ACK.
      const fresh = projection.priorCards && cards.filter(c => c.conversationId === route
        && !projection.priorCards!.includes(c.promptId) && turn(route, c.target.instance, c.target.profile, c.target.session_id, c.target.execution_generation) === key);
      const native = available && fresh && fresh.length >= (waitingCounts.get(key) ?? 0)
        && (nativeCounts.get(key) ?? 0) >= (stockCounts.get(key) ?? 0) + (unknownCounts.get(route) ?? 0);
      if (native) {
        this.store.writeReceiptValue(id, this.stockScope + '_pending', requestId, { ...projection, waiting: false, suppressed: true, coverage: fresh.map(c => c.promptId) });
        waitingCounts.set(key, (waitingCounts.get(key) ?? 0) - 1);
        this.log('hermes_approval_stock_suppressed');
      } else {
        // ACK and native registration cross event loops. A bounded number of
        // post-ACK snapshots allows that handoff, and survives restart without
        // restarting any native approval deadline.
        if (available && projection.snapshots < 2) {
          this.store.writeReceiptValue(id, this.stockScope + '_pending', requestId, { ...projection, snapshots: projection.snapshots + 1 });
          continue;
        }
        this.logUnavailable('request');
        const result = this.hermes.handle(id, requestId, projection.action);
        this.store.writeReceiptValue(id, this.stockScope + '_pending', requestId, { ...projection, waiting: false, suppressed: false });
        if (result.delivery) this.offer(result.delivery);
      }
    }
  }
  private retire(id: string, bridge: Bridge): void {
    bridge.retired = true;
    delete bridge.attempt;
    const connection = bridge.connection;
    delete bridge.connection;
    bridge.routes.clear(); bridge.buffered = [];
    connection?.close();
    this.bridges.delete(id);
    this.projectionIndexes.delete(id); this.cards.forget(id); this.store.forgetReceiptViews(id);
    for (const key of this.mappingCodes.keys()) if (key.startsWith(id + ':')) this.mappingCodes.delete(key);
    const joined = bridge.busy ?? Promise.resolve();
    this.retirements.add(joined);
    void joined.then(() => this.retirements.delete(joined));
    this.log('hermes_approval_bridge_retired');
  }
  sync(): void {
    if (this.closed) return;
    const bindings = this.store.bindings().filter(b => b.kind !== 'openclaw');
    const live = new Set(bindings.map(b => b.id));
    for (const [id, bridge] of this.bridges) if (!live.has(id)) this.retire(id, bridge);
    for (const binding of bindings) {
      const bridge = this.bridge(binding.id);
      if (bridge.busy || this.now() < (bridge.mappingRetryAt ?? 0)) continue;
      void this.serial(bridge, async () => {
        let available = true;
        const unavailable = new Map<string, Attachment>();
        try {
          // Bootstrap before the first turn: Hermes can be busy initializing
          // that turn before its route exists, while tickets expire quickly.
          // Plaintext development transports have no executable review lane.
          if (this.transport.reviewPrompt) await this.connection(binding.id, bridge);
          const routes = this.store.db.query<{ json: string }, [string]>('SELECT json FROM conversations WHERE binding_id=?').all(binding.id);
          for (const row of routes) {
            const route: ConversationDescriptor = JSON.parse(row.json);
            if (route.lifecycle === 'active') {
              const attached = await this.resume(binding.id, route, bridge);
              if (attached && !attached.reviewable) unavailable.set(route.conversationId, attached);
            }
          }
        } catch (error) {
          // Retain cards and subscriptions until a readable snapshot can prove
          // a route changed. The existing bridge backoff bounds polling.
          if (error instanceof ApprovalMappingUnavailable) return;
          available = false;
          this.log('hermes_approval_snapshot_failed');
          bridge.connection?.close();
        }
        if (!this.closed && !bridge.retired) this.projections(binding.id, available, unavailable);
      }).catch(error => this.log('hermes_approval_sync_failed'));
    }
  }
  async dispatch(app: Application, id: string, row: QueueRow): Promise<void> {
    const frame = JSON.parse(row.frame);
    requireValue(frame.type === `hermes_native_${this.kind}`, 'invalid_action');
    const card = this.cards.get(id, frame.action.promptId);
    const valid = card && frame.action.promptMessageId === card.messageId && frame.action.conversationId === card.conversationId &&
      frame.promptVersion === card.version && card.choices?.includes(frame.action.optionId) && stableJson(frame.target) === stableJson(card.target);
    if (!valid) this.log('hermes_approval_answer_blocked');
    requireValue(valid, 'prompt_outdated', 409);
    const ledger = engineLedger(this.transport, id, this.store);
    const identity = ledger.store.get<import('../e2e/ledger').ActionIdentity>(id, 'dispatch', row.buffer_id);
    requireValue(identity, 'witness_required');
    if (ledger.state(identity) === 'accepted') {
      // A failed read before dispatch is retryable and must not consume the
      // witnessed answer. Reads after the tombstone retain unknown semantics.
      requireValue(this.now() >= (this.bridge(id).mappingRetryAt ?? 0), 'native_backoff');
      this.mapping(id, this.store.conversation(id, card.conversationId));
    }
    try {
      if (!await ledger.beginDispatch(identity)) {
        const current = this.cards.get(id, card.promptId)!;
        if (['open', 'submitted'].includes(current.state)) this.cards.settle(id, current, 'outcome_unknown');
        this.store.acknowledgeInbound(id, row.buffer_id);
        this.log(ledger.state(identity) === 'acknowledged' ? 'hermes_approval_answer_replayed' : 'hermes_approval_answer_unknown');
        return;
      }
      // Persist a dispatch tombstone before the socket write. A restart or lost
      // response reconciles snapshots and never sends this decision twice.
      this.cards.save(id, { ...this.cards.get(id, card.promptId)!, dispatched: true });
      const bridge = this.bridge(id);
      await this.serial(bridge, async () => {
        app.authorize(id, frame.scope);
        const current = this.cards.get(id, card.promptId)!;
        if (!['open', 'submitted'].includes(current.state)) {
          this.log(current.state === 'outdated' ? 'hermes_approval_answer_stale' :
            current.state === 'response_window_closed' ? 'hermes_approval_answer_already_resolved' : 'hermes_approval_answer_replayed');
          return;
        }
        const route = this.store.conversation(id, card.conversationId);
        if (route.lifecycle !== 'active' || this.mapping(id, route) !== card.target.session_id) {
          this.cards.settle(id, card, 'outdated'); this.log('hermes_approval_answer_stale'); return;
        }
        const connection = await this.connection(id, bridge);
        const target: ApprovalTarget = frame.target;
        if (connection.instance !== target.instance || connection.profile !== target.profile) {
          this.cards.settle(id, card, 'outdated'); this.log('hermes_approval_answer_stale'); return;
        }
        // Subscribe on this same socket; do not replace target IDs with values
        // returned by resume, even when the session has rotated.
        const snapshot = await connection.rpc('session.resume', { session_id: target.session_id });
        requireValue(snapshot.session_id === target.session_id, 'native_session_changed');
        const pending = snapshot.prompts?.find((p: NativePrompt) => p.prompt_id === target.prompt_id && p.execution_generation === target.execution_generation);
        requireValue(!pending || nativeReviewHash(pending) === card.displayHash, 'native_request_changed');
        // Resume and witness verification cross async boundaries. Their result
        // cannot revive settlement or a routing reset that arrived meanwhile.
        const latest = this.cards.get(id, card.promptId)!;
        if (!['open', 'submitted'].includes(latest.state)) {
          this.log(latest.state === 'outdated' ? 'hermes_approval_answer_stale' : 'hermes_approval_answer_already_resolved');
          return;
        }
        const liveRoute = this.store.conversation(id, card.conversationId);
        if (liveRoute.lifecycle !== 'active' || this.mapping(id, liveRoute) !== target.session_id) {
          this.cards.settle(id, card, 'outdated'); this.log('hermes_approval_answer_stale'); return;
        }
        requireValue(bridge.connection === connection, 'native_connection_changed');
        app.authorize(id, frame.scope);
        this.log('hermes_approval_answer_dispatched');
        const result = await connection.rpc(`${this.kind}.respond`, { session_id: target.session_id,
          execution_generation: target.execution_generation, prompt_id: target.prompt_id,
          ...(this.kind === 'clarify' ? { answer: frame.action.answerText ?? card.answers?.[frame.action.optionId] } : { choice: frame.action.optionId }) });
        requireValue(result.prompt_id === target.prompt_id && ['resolved', 'already_resolved'].includes(result.status), 'native_reply_invalid');
        this.cards.settle(id, card, result.status === 'resolved' ? 'acknowledged' : 'response_window_closed',
          result.status === 'resolved' ? frame.action.optionId : undefined);
        this.log(result.status === 'resolved' ? 'hermes_approval_answer_resolved' : 'hermes_approval_answer_already_resolved');
      });
      ledger.transition(identity, 'acknowledged');
      await ledger.mirror();
      this.store.acknowledgeInbound(id, row.buffer_id);
    } catch (error) {
      const stale = error instanceof Error && ['stale_generation', 'native_session_changed', 'native_request_changed'].includes(error.message);
      this.cards.settle(id, card, stale ? 'outdated' : 'outcome_unknown');
      this.log(stale ? 'hermes_approval_answer_stale' : 'hermes_approval_answer_unknown');
      if (ledger.state(identity) === 'dispatching') ledger.transition(identity, 'outcome_unknown');
      await ledger.mirror();
      this.store.acknowledgeInbound(id, row.buffer_id);
    }
  }
  async discard(id: string, conversation: string, key: string, authorize: () => void): Promise<string> {
    const recovery = this.recovery;
    if (!recovery) this.store.log('hermes_crash_recovery_unavailable');
    requireValue(recovery, 'native_recovery_unavailable');
    const bridge = this.bridge(id);
    return this.serial(bridge, async () => {
      const route = this.store.conversation(id, conversation);
      const session = this.mapping(id, route);
      requireValue(session && route.lifecycle === 'active', 'native_recovery_request_changed');
      const connection = await this.connection(id, bridge);
      const current = () => !this.closed && bridge.connection === connection && this.mapping(id, route) === session;
      await recovery.discard(id, route, connection, key, current, () => {
        requireValue(current() && this.store.conversation(id, conversation).lifecycle === 'active', 'native_connection_changed');
        authorize();
      }, session);
      return recovery.state(id, key);
    });
  }
  async close(): Promise<void> {
    this.closed = true; clearInterval(this.timer);
    for (const [id, bridge] of this.bridges) this.retire(id, bridge);
    await Promise.all(this.retirements);
  }
}
