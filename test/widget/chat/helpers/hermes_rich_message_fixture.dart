// SPDX-License-Identifier: MIT
import 'package:unboundchat/shared/providers/connectivity_provider.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/chat/data/providers/chat_service_providers.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/domain/repositories/message_repository.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';
import 'package:unboundchat/features/hermes/hermes_transient_status.dart';
import 'package:unboundchat/features/hermes/hermes_transient_status_provider.dart';
import 'package:unboundchat/shared/widgets/app_canvas.dart';
import '../../../helpers/hermes_send_fixture.dart';
import '../../../helpers/real_icon_model.dart';
import '../../../helpers/test_app.dart';

final class HermesRichTestLifecycle extends Mock
    implements AppLifecycleService {
  int? openConversationId;

  @override
  void setCurrentConversation(int? conversationId) {
    openConversationId = conversationId;
  }

  @override
  bool isConversationOpen(int conversationId) =>
      openConversationId == conversationId;

  @override
  int? get currentOpenConversationId => openConversationId;
}

final class HermesRichTestFixture {
  HermesRichTestFixture._({
    required this.db,
    required this.repository,
    required this.conversation,
    required this.lifecycle,
    required this.transientStore,
    required this.overrides,
    required this.review,
    required this.localIdsByRelayId,
    required this.richMessages,
    required this.queuedMessageId,
    required this.failedMessageId,
  });

  final AppDatabase db;
  final DriftHermesMessengerRepository repository;
  final Conversation conversation;
  final HermesRichTestLifecycle lifecycle;
  final HermesTransientStatusStore transientStore;
  final List<Override> overrides;
  final HermesSendFixture? review;
  List<Override> get reviewOverrides => review == null
      ? const []
      : [
          ...review!.overrides,
          hermesRecoveryRepositoryProvider.overrideWithValue(repository),
        ];
  final Map<String, int> localIdsByRelayId;
  final List<HermesConversationMessage> richMessages;
  final int queuedMessageId;
  final int failedMessageId;

  int get firstMessageId => localIdsByRelayId['rich-message-0']!;
  int get complexMessageId => localIdsByRelayId['rich-message-1']!;
  int get newestMessageId => localIdsByRelayId['rich-message-24']!;

  static Future<HermesRichTestFixture> create({
    WidgetTester? tester,
    bool transferReview = false,
    LocalDataIdentity identity = const LocalDataIdentity.guest(),
  }) async {
    await warmRealIconModel();
    if (transferReview && tester == null) {
      throw ArgumentError('Explicit transfer review requires a WidgetTester.');
    }
    final db = AppDatabase.forTesting(
      NativeDatabase.memory(),
      localDataIdentity: identity,
    );
    var clientId = 0;
    final repository = DriftHermesMessengerRepository(
      db,
      now: () => DateTime.utc(2026, 1, 2, 0, 10),
      clientMessageIdGenerator: () =>
          '10000000-0000-4000-8000-${(++clientId).toString().padLeft(12, '0')}',
    );
    final binding = await repository.bindChannel(
      gatewayId: 'rich-gateway',
      localDeviceId: '11111111-1111-4111-8111-111111111111',
      channelId: 'rich-channel',
      displayName: 'Hermes research room with a deliberately long title',
    );
    if (transferReview) {
      await adoptHermesRecipient(repository, 'rich-gateway');
    }
    final review = tester == null
        ? null
        : await HermesSendFixture.create(tester);
    if (review != null) addTearDown(review.dispose);
    await repository.applyTopologySnapshot(
      const HermesTopologySnapshot(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
        gateways: [
          HermesTopologyGateway(
            gatewayId: 'rich-gateway',
            channels: [
              HermesTopologyChannel(
                channelId: 'rich-channel',
                displayName:
                    'Hermes research room with a deliberately long title',
                archived: false,
              ),
            ],
          ),
        ],
      ),
    );

    final createdAt = DateTime.utc(2026, 1, 2);
    final events = <HermesRemoteEvent>[];
    for (var index = 0; index < 25; index++) {
      final relayId = 'rich-message-$index';
      final content = switch (index) {
        0 =>
          '{"format":"markdown"} **This stays literal** and is the first '
              'stable reply target.',
        1 =>
          '''
## Authenticated Markdown

| Item | State |
| --- | --- |
| Privacy | Local |
| Rendering | Text only |

```dart
final result = await verifyRichMessageWithAStableLongIdentifierAndNoRemoteRenderer();
```

```mermaid
graph TD; Private-->Local
```

![blocked](https://private.example/should-not-load.png)
''',
        2 => 'Long unbroken content ${'hermes' * 150}',
        24 =>
          '**Reply with authoritative metadata** and a searchable needle '
              'that remains useful after a streamed full edit.',
        _ =>
          'Representative Hermes transcript message $index with enough '
              'content to exercise realistic scrolling and stable indices.',
      };
      final metadata = switch (index) {
        1 => const HermesRichEventMetadata(
          version: 2,
          textFormat: HermesTextFormat.markdown,
        ),
        24 => const HermesRichEventMetadata(
          version: 2,
          textFormat: HermesTextFormat.markdown,
          replyToRelayMessageId: HermesMetadataField.present('rich-message-0'),
          reactions: HermesMetadataField.present([
            HermesReaction(actor: HermesReactionActor.hermes, emoji: '♥'),
            HermesReaction(actor: HermesReactionActor.hermes, emoji: '✓'),
          ]),
        ),
        _ => null,
      };
      events.add(
        HermesRemoteEvent(
          kind: HermesRemoteEventKind.message,
          channelId: 'rich-channel',
          eventId: 'rich-event-$index',
          relayMessageId: relayId,
          sequence: index + 1,
          direction: index.isEven
              ? HermesMessageDirection.inbound
              : HermesMessageDirection.outbound,
          text: content,
          createdAt: createdAt.add(Duration(minutes: index)),
          metadata: metadata,
        ),
      );
    }
    await repository.applyRemoteEventBatch(
      gatewayId: 'rich-gateway',
      nextCursor: events.length,
      events: events,
    );

    final queued = await repository.queueText(
      conversationId: binding.conversationId,
      text: 'Queued delivery remains visible in the real projection.',
    );
    final failed = await repository.queueText(
      conversationId: binding.conversationId,
      text: 'Failed delivery keeps its real Retry and Send again actions.',
    );
    final failedBinding =
        await (db.select(
              db.hermesMessageBindings,
            )..where((row) => row.localMessageId.equals(failed.localMessageId)))
            .getSingle();
    await (db.update(
      db.hermesOutboxItems,
    )..where((row) => row.messageBindingId.equals(failedBinding.id))).write(
      const HermesOutboxItemsCompanion(
        state: Value(HermesOutboxState.failed),
        reasonCode: Value(HermesOutboxReasonCode.remoteRejected),
      ),
    );

    final richMessages = await repository
        .watchRichConversationMessages(binding.conversationId)
        .first;
    final localIdsByRelayId = <String, int>{
      for (final entry in richMessages)
        if (entry.relayBinding case final relayBinding?)
          relayBinding.relayMessageId: entry.message.id,
    };
    final conversation = await (db.select(
      db.conversations,
    )..where((row) => row.id.equals(binding.conversationId))).getSingle();
    final lifecycle = HermesRichTestLifecycle();
    final transientStore = HermesTransientStatusStore();
    final overrides = <Override>[
      networkStatusProvider.overrideWithValue(NetworkStatus.online),
      if (review != null) ...review.overrides,
      if (review != null)
        hermesRecoveryRepositoryProvider.overrideWithValue(repository),
      databaseProvider.overrideWithValue(db),
      conversationRepositoryProvider.overrideWithValue(
        ConversationRepositoryImpl(db),
      ),
      hermesMessengerRepositoryProvider.overrideWithValue(repository),
      hermesRichMessengerRepositoryProvider.overrideWithValue(repository),
      hermesTransientStatusStoreProvider.overrideWithValue(transientStore),
      appLifecycleServiceProvider.overrideWithValue(lifecycle),
    ];
    return HermesRichTestFixture._(
      db: db,
      repository: repository,
      conversation: conversation,
      lifecycle: lifecycle,
      transientStore: transientStore,
      overrides: overrides,
      review: review,
      localIdsByRelayId: localIdsByRelayId,
      richMessages: richMessages,
      queuedMessageId: queued.localMessageId,
      failedMessageId: failed.localMessageId,
    );
  }

  Widget app({
    ThemeData? theme,
    Locale locale = const Locale('en'),
    double textScale = 1,
    double keyboardInset = 0,
    bool reducedMotion = true,
    bool desktopEmbedded = false,
    SearchNavigationTarget? searchTarget,
    Key? captureKey,
  }) {
    final screen = AppCanvas(
      child: ChatScreen(
        conversationId: conversation.id,
        desktopEmbedded: desktopEmbedded,
        searchNavigationTarget: searchTarget,
      ),
    );
    final content = Builder(
      builder: (context) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          textScaler: TextScaler.linear(textScale),
          disableAnimations: reducedMotion,
          accessibleNavigation: reducedMotion,
          viewInsets: EdgeInsets.only(bottom: keyboardInset),
        ),
        child: desktopEmbedded ? Scaffold(body: screen) : screen,
      ),
    );
    return createTestApp(
      child: captureKey == null
          ? content
          : RepaintBoundary(key: captureKey, child: content),
      overrides: overrides,
      locale: locale,
      theme: theme,
    );
  }

  Future<void> dispose() async {
    await transientStore.dispose();
    await db.close();
  }
}
