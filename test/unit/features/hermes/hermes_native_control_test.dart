// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart';
import 'package:unboundchat/features/chat/domain/engine_ref.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_address.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_repository.dart';
import 'package:unboundchat/features/hermes/hermes_native_control.dart';

void main() {
  test('builds exact stock commands and reuses catalog help', () {
    expect(HermesNativeCommandBuilder.rename('My chat'), '/title My chat');
    expect(
      HermesNativeCommandBuilder.rename("Marko's plan - v2 / draft"),
      "/title Marko's plan - v2 / draft",
    );
    expect(
      HermesNativeCommandBuilder.branchHere('My branch'),
      '/branch --here My branch',
    );
    expect(HermesNativeCommandBuilder.rollbackList(), '/rollback');
    expect(HermesNativeCommandBuilder.rollbackTo('12'), '/rollback 12');
    expect(HermesNativeCommandBuilder.rollbackTo('abcd'), '/rollback abcd');
    expect(
      HermesNativeCommandBuilder.rollbackTo('abcdef1'),
      '/rollback abcdef1',
    );
    expect(
      HermesNativeCommandBuilder.modelOverride('org/model'),
      '/model org/model --session',
    );
    expect(
      HermesNativeCommandBuilder.modelOverride('model', provider: 'provider'),
      '/model model --provider provider --session',
    );
    expect(
      HermesNativeCommandBuilder.commandSpec(HermesNativeControl.rename).name,
      'title',
    );
    expect(
      () => HermesNativeCommandBuilder.commandSpec(
        HermesNativeControl.newConversation,
      ),
      throwsArgumentError,
    );
  });
  test('rejects command and flag injection', () {
    for (final value in [
      '',
      ' title',
      'title ',
      '-flag',
      'name --flag',
      'name /stop',
      'a\nb',
      'a\rb',
      'a\tb',
      'a\u2028b',
      'a\u2029b',
      'a\u0085b',
      'a\x00b',
      'a; /stop',
      'a | b',
      'a & b',
      r'$(stop)',
      '`stop`',
      'a"b',
      "a'b",
      r'a\b',
      'x' * 121,
      '\ud800',
    ]) {
      expect(
        () => HermesNativeCommandBuilder.branchHere(value),
        throwsArgumentError,
      );
    }
    // Stock /title takes the whole line, so only line-breaking or control
    // text, padding and over-long titles are refused there.
    for (final value in [
      '',
      ' title',
      'title ',
      'a\nb',
      'a\rb',
      'a\tb',
      'a\u2028b',
      'a\u2029b',
      'a\u0085b',
      'a\x00b',
      'x' * 121,
      '\ud800',
    ]) {
      expect(
        () => HermesNativeCommandBuilder.rename(value),
        throwsArgumentError,
      );
    }
    for (final value in [
      '-model',
      'model --global',
      'a\nb',
      'model name',
      '/stop',
      'a;stop',
    ]) {
      expect(
        () => HermesNativeCommandBuilder.modelOverride(value),
        throwsArgumentError,
      );
      expect(
        () =>
            HermesNativeCommandBuilder.modelOverride('model', provider: value),
        throwsArgumentError,
      );
    }
    for (final value in [
      '',
      '0',
      '-1',
      '1 --force',
      '1\n/stop',
      '1\n',
      'abcd\n',
      '1.5',
      'not-a-hash',
      'abc',
      'a' * 65,
    ]) {
      expect(
        () => HermesNativeCommandBuilder.rollbackTo(value),
        throwsArgumentError,
      );
    }
    expect(
      HermesNativeCommandBuilder.rename('🧵' * 120),
      '/title ${'🧵' * 120}',
    );
  });
  test('address, draft and mutation equality', () {
    const a = HermesConversationAddress(
      gatewayId: 'gw-one',
      rootChannelId: 'root',
      remoteConversationId: 'thread',
    );
    const same = HermesConversationAddress(
      gatewayId: 'gw-one',
      rootChannelId: 'root',
      remoteConversationId: 'thread',
    );
    expect(a, same);
    expect(a.hashCode, same.hashCode);
    for (final other in [
      const HermesConversationAddress(
        gatewayId: 'gw-two',
        rootChannelId: 'root',
        remoteConversationId: 'thread',
      ),
      const HermesConversationAddress(
        gatewayId: 'gw-one',
        rootChannelId: 'other',
        remoteConversationId: 'thread',
      ),
      const HermesConversationAddress(
        gatewayId: 'gw-one',
        rootChannelId: 'root',
        remoteConversationId: 'other',
      ),
    ]) {
      expect(a, isNot(other));
    }
    const draft = HermesConversationDraft(localConversationId: 1, address: a);
    expect(
      draft,
      const HermesConversationDraft(localConversationId: 1, address: same),
    );
    expect(
      draft.hashCode,
      const HermesConversationDraft(
        localConversationId: 1,
        address: same,
      ).hashCode,
    );
    const mutation = HermesConversationMutation(
      localConversationId: 1,
      clientActionId: 'action',
      expectedRevision: 1,
    );
    expect(
      mutation,
      const HermesConversationMutation(
        localConversationId: 1,
        clientActionId: 'action',
        expectedRevision: 1,
      ),
    );
    expect(
      mutation,
      isNot(
        const HermesConversationMutation(
          localConversationId: 1,
          clientActionId: 'action',
          expectedRevision: 2,
        ),
      ),
    );
  });
  test('engine equality keeps gateway, provider and model identity', () {
    const agent = HermesEngine(gatewayId: 'gw-one');
    expect(agent, const HermesEngine(gatewayId: 'gw-one'));
    expect(agent.hashCode, const HermesEngine(gatewayId: 'gw-one').hashCode);
    expect(agent, isNot(const HermesEngine(gatewayId: 'gw-two')));
    const model = ByokEngine(providerId: 'provider', modelId: 'model');
    expect(model, const ByokEngine(providerId: 'provider', modelId: 'model'));
    expect(
      model.hashCode,
      const ByokEngine(providerId: 'provider', modelId: 'model').hashCode,
    );
    expect(
      model,
      isNot(const ByokEngine(providerId: 'other', modelId: 'model')),
    );
    expect(
      model,
      isNot(const ByokEngine(providerId: 'provider', modelId: 'other')),
    );
    expect(agent, isNot(model));
  });
  test('list equality includes every projected field', () {
    ConversationListItem row({
      int id = 1,
      ConversationKind kind = ConversationKind.hermesRelay,
      String title = 'Title',
      String label = 'Server',
      DateTime? at,
      String? preview = 'Preview',
      bool unread = true,
      bool archived = false,
      ConversationListAvailability availability =
          ConversationListAvailability.available,
      ConversationListOrigin? origin = ConversationListOrigin.user,
      ConversationListPendingMutation? pending,
    }) => ConversationListItem(
      localConversationId: id,
      kind: kind,
      title: title,
      engineLabel: label,
      activityAt: at ?? DateTime.utc(2026),
      createdAt: at ?? DateTime.utc(2026),
      preview: preview,
      unread: unread,
      archived: archived,
      availability: availability,
      origin: origin,
      pendingMutation: pending,
    );
    final a = row();
    expect(a, row());
    expect(a.hashCode, row().hashCode);
    for (final b in [
      row(id: 2),
      row(kind: ConversationKind.local),
      row(title: 'Other'),
      row(label: 'Other'),
      row(at: DateTime.utc(2025)),
      row(preview: null),
      row(unread: false),
      row(archived: true),
      row(availability: ConversationListAvailability.unavailable),
      row(origin: null),
      row(pending: ConversationListPendingMutation.delete),
    ]) {
      expect(a, isNot(b));
    }
  });
  test('snapshot and result equality preserve revision and generation', () {
    const address = HermesConversationAddress(
      gatewayId: 'gw-one',
      rootChannelId: 'root',
      remoteConversationId: 'thread',
    );
    HermesConversationSnapshotEntry entry({
      int revision = 1,
      String? title = 'Title',
    }) => HermesConversationSnapshotEntry(
      address: address,
      threadId: 'thread',
      legacyChannelId: null,
      parentConversationId: null,
      title: title,
      origin: HermesConversationOrigin.user,
      jobId: null,
      deleted: false,
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
      revision: revision,
    );
    expect(entry(), entry());
    expect(entry().hashCode, entry().hashCode);
    expect(entry(), isNot(entry(revision: 2)));
    expect(entry(), isNot(entry(title: null)));
    HermesConversationSnapshot snapshot({
      String generation = 'generation',
      int revision = 1,
    }) => HermesConversationSnapshot(
      gatewayId: 'gw-one',
      deviceGeneration: generation,
      capabilityRevision: 1,
      topologyRevision: revision,
      conversations: [entry()],
    );
    expect(snapshot(), snapshot());
    expect(snapshot().hashCode, snapshot().hashCode);
    expect(snapshot(), isNot(snapshot(generation: 'other')));
    expect(snapshot(), isNot(snapshot(revision: 2)));
    const result = HermesConversationResult<int>.accepted(1);
    expect(result, const HermesConversationResult<int>.accepted(1));
    expect(
      result.hashCode,
      const HermesConversationResult<int>.accepted(1).hashCode,
    );
    expect(result, isNot(const HermesConversationResult<int>.pending(1)));
    expect(result, isNot(const HermesConversationResult<int>.accepted(2)));
    expect(
      const HermesConversationResult<int>.rejected('a'),
      isNot(const HermesConversationResult<int>.rejected('b')),
    );
  });
  test('pending and unknown do not claim success or rejection', () {
    const accepted = HermesConversationResult<int>.accepted(1);
    const pending = HermesConversationResult<int>.pending(1);
    const unknown = HermesConversationResult<int>.unknown();
    const rejected = HermesConversationResult<int>.rejected(
      'conversation_deleted',
    );
    expect(accepted.outcome, HermesConversationOutcome.accepted);
    expect(pending.outcome, HermesConversationOutcome.pending);
    expect(unknown.outcome, HermesConversationOutcome.unknown);
    expect(unknown.code, isNull);
    expect(unknown.value, isNull);
    expect(rejected.outcome, HermesConversationOutcome.rejected);
    expect(rejected.code, 'conversation_deleted');
    final input = <HermesConversationSnapshotEntry>[];
    final snapshot = HermesConversationSnapshot(
      gatewayId: 'gw-one',
      deviceGeneration: 'gen',
      capabilityRevision: 1,
      topologyRevision: 1,
      conversations: input,
    );
    expect(identical(snapshot.conversations, input), isFalse);
    expect(() => snapshot.conversations.clear(), throwsUnsupportedError);
  });
}
