// SPDX-License-Identifier: MIT
import type { ConversationDescriptor, DurableEvent, PromptMetadata } from '../../../relay/src/conversation-protocol';
import { isV3Contract } from '../../../relay/src/conversation-protocol';
import type { DeliveryStore, ReceiptView } from './store';
import type { AppTransport, OutboundDelivery } from './app-transport';
import { processContent } from './content';
import { hash } from '../shared/security';
import { stableJson } from '../shared/wire';
import { requireValue } from '../shared/errors';
import type { NativeIdentity } from './hermes-native-client';
import { stockApprovalDefaults, stockApprovalOptions } from './hermes-actions';

export interface ApprovalTarget extends NativeIdentity {
  session_id: string;
  execution_generation: number;
  prompt_id: string;
}
export interface NativeApproval {
  kind: string; prompt_id: string; execution_generation: number;
  command: string; description: string; choices: string[];
}
export interface NativeClarify {
  kind: 'clarify'; prompt_id: string; execution_generation: number;
  question: string; choices: string[]; multi_select: boolean;
}
export type NativePrompt = NativeApproval | NativeClarify;
export interface ApprovalCard {
  target: ApprovalTarget; messageId: string; promptId: string; conversationId: string;
  version: string; displayHash: string; state: PromptMetadata['prompt']['state'];
  choices: string[];
  answers?: Record<string, string>;
  dispatched?: boolean;
}

export const nativeReviewHash = (prompt: NativePrompt): string => hash(stableJson('question' in prompt ? { question: prompt.question, choices: prompt.choices, multi_select: prompt.multi_select } : { command: prompt.command, description: prompt.description, choices: prompt.choices }));
export class HermesApprovalCards {
  constructor(readonly store: DeliveryStore, readonly transport: AppTransport, readonly offer: (delivery: OutboundDelivery) => void, readonly kind: 'approval' | 'clarify' = 'approval') {}
  private indexes = new Map<string, { view: ReceiptView<ApprovalCard>; revision: number; all: Map<string, ApprovalCard[]>; current: Map<string, ApprovalCard[]> }>();
  private get scope() { return this.kind === 'approval' ? 'hermes_native_card' : 'hermes_native_clarify_card'; }
  private log(code: string) { this.store.log(code.replace('hermes_approval_', `hermes_${this.kind}_`)); }
  history(id: string): ReceiptView<ApprovalCard> { return this.store.receiptView<ApprovalCard>(id, this.scope); }
  cards(id: string): ApprovalCard[] { return [...this.history(id).values.values()]; }
  forConversation(id: string, conversation: string, history = false): readonly ApprovalCard[] {
    const view = this.history(id);
    let index = this.indexes.get(id);
    if (!index || index.view !== view || index.revision !== view.revision) {
      index = { view, revision: view.revision, all: new Map(), current: new Map() };
      for (const card of view.values.values()) {
        for (const target of [index.all, ...(['open', 'submitted', 'outcome_unknown'].includes(card.state) ? [index.current] : [])]) {
          const cards = target.get(card.conversationId) ?? [];
          cards.push(card); target.set(card.conversationId, cards);
        }
      }
      this.indexes.set(id, index);
    }
    return (history ? index.all : index.current).get(conversation) ?? [];
  }
  forget(id: string): void { this.indexes.delete(id); }
  get(id: string, promptId: string): ApprovalCard | null {
    return this.store.receipt<ApprovalCard>(id, this.scope, promptId, 'state')?.value ?? null;
  }
  save(id: string, card: ApprovalCard): void { this.store.writeReceiptValue(id, this.scope, card.promptId, card); }
  publish(id: string, route: ConversationDescriptor, identity: NativeIdentity, session_id: string, prompt: NativePrompt,
    labels?: ReadonlyMap<string, string>): ApprovalCard {
    let options: PromptMetadata['prompt']['options'];
    const clarify = 'question' in prompt;
    if (clarify) {
      requireValue(this.kind === 'clarify' && prompt.kind === 'clarify' && typeof prompt.prompt_id === 'string' && prompt.prompt_id.length > 0 && prompt.prompt_id.length <= 200 &&
        Number.isSafeInteger(prompt.execution_generation) && prompt.execution_generation >= 0 && typeof prompt.question === 'string' &&
        typeof prompt.multi_select === 'boolean' && Array.isArray(prompt.choices) && prompt.choices.length <= 4 &&
        prompt.choices.every(c => typeof c === 'string' && [...c].length > 0 && [...c].length <= 75), 'native_clarify_invalid');
      options = [...prompt.choices.map((label, i) => ({ id: `c${i}`, label })), { id: 'other', label: '✏️ Other (type your answer)' }];
    } else {
      requireValue(this.kind === 'approval' && prompt.kind === 'approval' && typeof prompt.prompt_id === 'string' && prompt.prompt_id.length > 0 && prompt.prompt_id.length <= 200 && Number.isSafeInteger(prompt.execution_generation) && prompt.execution_generation >= 0 &&
      typeof prompt.command === 'string' && typeof prompt.description === 'string' && Array.isArray(prompt.choices) &&
      prompt.choices.length >= 2 && prompt.choices.length <= 4 && new Set(prompt.choices).size === prompt.choices.length &&
      prompt.choices.every(choice => stockApprovalDefaults.some(o => o.id === choice)) &&
      ['once', 'deny'].every(choice => prompt.choices.includes(choice)) && !('edit' in prompt), 'native_approval_invalid');
    options = stockApprovalOptions(stockApprovalDefaults.filter(o => prompt.choices.includes(o.id))
      .map(o => ({ ...o, label: labels?.get(o.id) ?? o.label })));
    }
    const target: ApprovalTarget = { instance: identity.instance, profile: identity.profile, session_id, execution_generation: prompt.execution_generation, prompt_id: prompt.prompt_id };
    const digest = hash(stableJson(target));
    // App v3 freezes prompt IDs to 6hex.8hex. Consent still covers the full
    // tuple; a display-ID collision fails closed instead of reusing a review.
    const promptId = digest.slice(0, 6) + '.' + digest.slice(6, 14);
    const existing = this.get(id, promptId);
    if (existing) {
      requireValue(stableJson(existing.target) === stableJson(target), 'native_card_identity_conflict');
      if (existing.displayHash !== nativeReviewHash(prompt)) {
        this.settle(id, existing, 'outdated');
        this.log('hermes_approval_request_changed');
        requireValue(false, 'native_request_changed');
      }
      return existing;
    }
    requireValue(this.transport.reviewPrompt, 'native_review_unavailable');
    // Literal text preserves the native redacted display verbatim, without a
    // command preview budget or invented working directory/deadline.
    const body = 'question' in prompt ? prompt.question : prompt.command + (prompt.description ? '\n\n' + prompt.description : '');
    let delivery!: OutboundDelivery, card!: ApprovalCard;
    this.store.transaction(() => {
      this.store.admission(id, Buffer.byteLength(body) * 4 + 8192);
      const messageId = crypto.randomUUID();
      const snapshot: PromptMetadata['prompt'] = { version: 1, body, promptId, kind: this.kind, ...(clarify ? { multiSelect: (prompt as NativeClarify).multi_select } : {}), options, state: 'open', ownerEvidence: 'matching', selectedOptionId: null };
      requireValue(isV3Contract('PromptSnapshot', snapshot), 'native_approval_invalid');
      const version = this.transport.reviewPrompt!({ binding: id, channelId: route.channelId, conversationId: route.conversationId,
        promptMessageId: messageId, promptId, owner: this.store.binding(id).owner_id, body, options: [...snapshot.options], action: 'question' in prompt ? { method: 'clarify.respond', ...target, question: prompt.question, choices: [...prompt.choices], multi_select: prompt.multi_select } : { method: 'approval.respond', ...target, command: prompt.command, description: prompt.description, choices: [...prompt.choices] } });
      const event: DurableEvent = { gatewayId: id, channelId: route.channelId, conversationId: route.conversationId, conversation: route,
        eventId: crypto.randomUUID(), messageId, sequence: this.store.next(id, 'feed'), createdAt: Date.now(), type: 'message_created', direction: 'hermes_to_app', content: body,
        metadata: { version: 2, contentKind: 'prompt', textFormat: 'plain', prompt: { ...snapshot, promptVersion: version } } as PromptMetadata };
      delivery = processContent({ op: 'prompt', content: body }, event);
      this.store.addEvent(event, delivery);
      card = { target, messageId, promptId, conversationId: route.conversationId, version, displayHash: nativeReviewHash(prompt), choices: options.map(o => o.id), ...('question' in prompt ? { answers: Object.fromEntries(prompt.choices.map((c, i) => [`c${i}`, prompt.multi_select ? JSON.stringify([c.replace(/\s*\(recommended\)\s*$/i, '').trim()]) : c.replace(/\s*\(recommended\)\s*$/i, '').trim()])) } : {}), state: 'open' };
      this.store.saveReceipt(id, this.scope, promptId, 'state', card, 200);
      this.log('hermes_approval_card_published');
    });
    this.offer(delivery);
    return card;
  }
  settle(id: string, card: ApprovalCard, state: ApprovalCard['state'], confirmedChoice?: string): void {
    const current = this.get(id, card.promptId)!;
    // Only an exact RPC result can say our decision was acknowledged. A
    // disappearance/settled event never establishes which responder won.
    if (current.state === 'acknowledged' || current.state === state) return;
    if (['outdated', 'response_window_closed'].includes(current.state) && state !== 'acknowledged' && state !== 'outcome_unknown') return;
    let delivery!: OutboundDelivery;
    this.store.transaction(() => {
      const previous = this.store.message(id, current.messageId, current.conversationId);
      requireValue(previous.metadata.contentKind === 'prompt', 'native_card_missing');
      const selected = this.kind === 'clarify' || state === 'acknowledged' ? confirmedChoice ?? previous.metadata.prompt.selectedOptionId : null;
      const event: DurableEvent = { ...previous, eventId: crypto.randomUUID(), sequence: this.store.next(id, 'feed'), createdAt: Date.now(), type: 'message_edited',
        metadata: { ...previous.metadata, prompt: { ...previous.metadata.prompt, state, selectedOptionId: selected } } };
      delivery = { ...processContent({ op: 'edit', content: event.content }, event), notify_class: 'silent', preview: null };
      this.store.addEvent(event, delivery);
      this.save(id, { ...current, state });
      this.log('hermes_approval_settled');
    });
    this.offer(delivery);
  }
  reconcile(id: string, route: ConversationDescriptor, identity: NativeIdentity, session: string, generation: number, prompts: NativePrompt[], labels?: ReadonlyMap<string, string>): boolean {
    const live = new Set(prompts.filter(p => p.kind === this.kind).map(p => `${p.execution_generation}:${p.prompt_id}`));
    for (const card of this.forConversation(id, route.conversationId)) {
      const same = card.target.instance === identity.instance && card.target.profile === identity.profile && card.target.session_id === session;
      if (!same || card.target.execution_generation !== generation) this.settle(id, card, 'outdated');
      else if (!live.has(`${card.target.execution_generation}:${card.target.prompt_id}`)) this.settle(id, card, 'response_window_closed');
    }
    let reviewable = true;
    for (const prompt of prompts) if (prompt.kind === this.kind) {
      try { this.publish(id, route, identity, session, prompt, labels); }
      catch (error) { reviewable = false; this.log('hermes_approval_publication_failed'); }
    }
    return reviewable;
  }
}
