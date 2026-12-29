// SPDX-License-Identifier: MIT
import type { ConversationDescriptor, DurableEvent } from '../../../relay/src/conversation-protocol';
import type { DeliveryStore } from './store';
import type { NativeConnection } from './hermes-native-client';
import type { OutboundDelivery } from './app-transport';
import { processContent } from './content';
import { hash } from '../shared/security';
import { ownsAdmission } from './hermes-admission-owner';
import { record, requireValue } from '../shared/errors';

interface Recovery {
  profile: string; session: string; admission: string; input: string;
  generation: number; conversation: string; done: boolean; decided: boolean; outcome?: string;
}
const scope = 'hermes_crash_recovery';

/** Stock operator decision, limited to this connector's proven admissions.
 * Never retry a prompt: its tools may have executed before the owner died.
 */
export class HermesCrashRecovery {
  private unsupported = false;
  constructor(readonly store: DeliveryStore, readonly offer: (delivery: OutboundDelivery) => void,
    readonly settled?: (id: string) => void) {
    store.log('hermes_crash_recovery_enabled');
  }
  async reconcile(id: string, route: ConversationDescriptor, connection: NativeConnection,
    snapshot: any, current: () => boolean): Promise<void> {
    // v0.22.2 has no native control interface. Older/partial native surfaces
    // without pending receipts retain their existing behavior, without guessing.
    if (!Array.isArray(snapshot.pending)) {
      if (!this.unsupported) { this.unsupported = true; this.store.log('hermes_crash_recovery_unsupported'); }
      return;
    }
    const session = snapshot.session_id;
    try {
      for (const row of snapshot.pending) {
        if (row.status !== 'unknown') continue;
        requireValue(typeof row.admission_id === 'string' && typeof row.input_id === 'string' &&
          Number.isSafeInteger(row.execution_generation) && row.execution_generation >= 0, 'native_recovery_snapshot_invalid');
        // Only a previous owner's lost execution is a crash. Same-owner
        // settlement uncertainty remains with stock's execution machinery.
        if (!Number.isSafeInteger(row.authority_epoch) || !Number.isSafeInteger(snapshot.authority_epoch) ||
          row.authority_epoch >= snapshot.authority_epoch) continue;
        const message = this.message(id, route, row.input_id);
        if (!message || !ownsAdmission(this.store, id, route, connection.profile, session, row.admission_id, row.input_id, row.execution_generation)) { this.store.log('hermes_crash_recovery_unowned'); continue; }
        requireValue(current(), 'native_connection_changed');
        const key = hash(JSON.stringify([connection.profile, session, row.admission_id]));
        const old = this.store.receipt<Recovery>(id, scope, key, key)?.value;
        requireValue(!old || old.generation === row.execution_generation && old.input === row.input_id,
          'native_recovery_request_changed');
        if (!old || !old.done && !old.decided && (message.metadata as { unfinished?: string }).unfinished !== key) {
          const delivery = this.store.transaction(() => {
            if (!old) this.store.saveReceipt(id, scope, key, key, { profile: connection.profile, session, admission: row.admission_id,
              input: row.input_id, generation: row.execution_generation, conversation: route.conversationId, done: false, decided: false } satisfies Recovery, 200);
            this.store.log('hermes_crash_recovery_started');
            return this.edit(id, route, row.input_id, { unfinished: key });
          });
          this.offer(delivery);
        }
      }
      const rows = this.store.db.query<{ id: string; json: string }, [string]>("SELECT id,json FROM receipts WHERE binding_id=? AND scope='hermes_crash_recovery'").all(id);
      for (const row of rows) {
        const saved = this.store.receiptValue<Recovery>(id, scope, row.id, row.json);
        if (saved.done || saved.profile !== connection.profile || saved.session !== session || saved.conversation !== route.conversationId) continue;
        requireValue(current(), 'native_connection_changed');
        if (!this.message(id, route, saved.input) || !ownsAdmission(this.store, id, route, connection.profile,
          session, saved.admission, saved.input, saved.generation)) { this.store.log('hermes_crash_recovery_unowned'); continue; }
        // Read first: an earlier RPC may have committed before its reply was
        // lost, or another stock client may have acknowledged the same turn.
        const receipt = await connection.rpc('prompt.receipt', { session_id: session, admission_id: saved.admission });
        requireValue(receipt.admission_id === saved.admission, 'native_recovery_receipt_invalid');
        if (receipt.status !== 'terminal' && !saved.decided) continue;
        // Reconciliation observes only. A lost mutation reply never grants
        // permission for another RPC, even for the same admission.
        requireValue(current(), 'native_connection_changed');
        requireValue(receipt.admission_id === saved.admission && receipt.execution_generation === saved.generation &&
          receipt.status === 'terminal', 'native_recovery_outcome_unknown');
        const delivery = this.store.transaction(() => {
          let delivery: OutboundDelivery | undefined;
          if (receipt.outcome === 'interrupted') {
            delivery = this.edit(id, route, saved.input, { interrupted: true });
            this.store.log('hermes_crash_recovery_interrupted');
          }
          if (receipt.outcome !== 'interrupted') delivery = this.edit(id, route, saved.input, {});
          this.store.writeReceiptValue(id, scope, row.id, { ...saved, done: true, outcome: receipt.outcome });
          this.store.log('hermes_crash_recovery_resolved');
          return delivery;
        });
        if (delivery) this.offer(delivery);
      }
      this.settled?.(id);
    } catch (error) {
      // The durable intent survives uncertain RPC/commit outcomes. The next
      // fresh snapshot reconciles the exact receipt; it never resends the input.
      this.store.log('hermes_crash_recovery_degraded');
    }
  }
  async discard(id: string, route: ConversationDescriptor, connection: NativeConnection,
    key: string, current: () => boolean, authorize: () => void, session?: string): Promise<void> {
    const saved = this.store.receipt<Recovery>(id, scope, key, key)?.value;
    requireValue(saved && saved.profile === connection.profile && saved.conversation === route.conversationId && (!session || saved.session === session),
      'native_recovery_request_changed');
    if (saved.done || saved.decided) return;
    requireValue(this.message(id, route, saved.input) && ownsAdmission(this.store, id, route,
      connection.profile, saved.session, saved.admission, saved.input, saved.generation), 'native_recovery_unowned');
    const receipt = await connection.rpc('prompt.receipt', { session_id: saved.session, admission_id: saved.admission });
    requireValue(receipt.admission_id === saved.admission && receipt.execution_generation === saved.generation &&
      receipt.status === 'unknown', 'native_recovery_request_changed');
    requireValue(current(), 'native_connection_changed');
    // No async boundary between the fresh phone membership/route fence and
    // saving consent + the exact mutation. Consent is never inferred on resume.
    authorize();
    this.store.writeReceiptValue(id, scope, key, { ...saved, decided: true });
    this.store.log('hermes_crash_recovery_discard_started');
    try {
      await connection.rpc('prompt.resolve_unknown', { session_id: saved.session,
        admission_id: saved.admission, execution_generation: saved.generation });
    } catch (error) { this.store.log('hermes_crash_recovery_degraded'); }
    await this.reconcile(id, route, connection, { session_id: saved.session, pending: [] }, current);
  }
  state(id: string, key: string): 'interrupted' | 'settled' | 'unknown' {
    const saved = this.store.receipt<Recovery>(id, scope, key, key)?.value;
    return saved?.done ? saved.outcome === 'interrupted' ? 'interrupted' : 'settled' : 'unknown';
  }
  blocks(id: string, conversation: string): boolean {
    return this.store.db.query<{ id: string; json: string }, [string]>(
      "SELECT id,json FROM receipts WHERE binding_id=? AND scope='hermes_crash_recovery'").all(id)
      .some(row => { const saved = this.store.receiptValue<Recovery>(id, scope, row.id, row.json);
        return saved.conversation === conversation && saved.decided && !saved.done; });
  }
  private edit(id: string, route: ConversationDescriptor, input: string,
    change: { unfinished?: string; interrupted?: true }): OutboundDelivery {
    const message = this.message(id, route, input)!;
    const { unfinished, ...base } = message.metadata as DurableEvent['metadata'] & { unfinished?: string };
    const event: DurableEvent = { ...message, eventId: crypto.randomUUID(), sequence: this.store.next(id, 'feed'),
      // An edit keeps the original turn's feed position on every phone.
      createdAt: message.createdAt, type: 'message_edited', metadata: { ...base, ...change } };
    this.store.admission(id, Buffer.byteLength(JSON.stringify(event)) * 2 + 8192);
    const delivery = processContent({ op: 'edit', content: event.content }, event);
    this.store.addEvent(event, delivery); return delivery;
  }
  private message(id: string, route: ConversationDescriptor, input: string): DurableEvent | null {
    const row = this.store.db.query<{ json: string; conversation_id: string }, [string, string]>(
      'SELECT json,conversation_id FROM messages WHERE binding_id=? AND id=?').get(id, input);
    if (!row || row.conversation_id !== route.conversationId) return null;
    const message: DurableEvent = JSON.parse(row.json);
    return message.direction === 'app_to_hermes' && message.channelId === route.channelId &&
      record(message.metadata) ? message : null;
  }
}
