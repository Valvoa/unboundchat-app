// SPDX-License-Identifier: MIT
import 'package:unboundchat/shared/providers/connectivity_provider.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart' show AsyncData;
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/chat/data/providers/chat_service_providers.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/presentation/controllers/hermes_chat_scope.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_input.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/features/hermes/hermes_media_android_export_provider.dart';
import 'package:unboundchat/features/hermes/hermes_interactive_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_interactive_messenger_provider.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';
import 'package:unboundchat/features/hermes/hermes_transient_status.dart';
import 'package:unboundchat/features/hermes/hermes_transient_status_provider.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/shared/widgets/app_canvas.dart';

import '../../../helpers/test_app.dart';
import 'hermes_rich_message_fixture.dart';

HermesTranscriptWindow testHermesTranscriptWindow(
  Stream<List<HermesConversationMessage>> messages, {
  void Function()? onRefresh,
}) => (
  messages: messages,
  hasMoreOlder: () => false,
  loadingOlder: () => false,
  olderReadFailed: () => false,
  grow: () async {},
  refresh: () => onRefresh?.call(),
);

final class HeldHermesSend {
  HeldHermesSend({required this.text, required this.targetLocalMessageId});

  final String text;
  final int? targetLocalMessageId;
  final Completer<void> release = Completer<void>();
  Object? failure;

  void fail(Object error) {
    failure = error;
    release.complete();
  }
}

final class HeldHermesSendRepository extends Mock
    implements HermesMessengerRepository, HermesRichMessengerRepository {
  HeldHermesSendRepository(this.delegate);

  final DriftHermesMessengerRepository delegate;
  final List<HeldHermesSend> sends = <HeldHermesSend>[];
  Completer<void>? retryHold;
  Completer<HermesQueuedText>? againHold;

  /// Every transcript window the screen subscribed with, in order.
  final List<int?> richWindowLimits = <int?>[];

  @override
  HermesTranscriptWindow openTranscriptWindow(
    int conversationId,
    int pageSize,
  ) {
    richWindowLimits.add(pageSize);
    return delegate.openTranscriptWindow(conversationId, pageSize);
  }

  @override
  Stream<List<HermesConversationMessage>> watchRichConversationMessages(
    int conversationId, {
    int? limit,
  }) {
    richWindowLimits.add(limit);
    return delegate.watchRichConversationMessages(conversationId, limit: limit);
  }

  @override
  Stream<HermesConversationDelivery> watchConversationDelivery(
    int conversationId,
  ) => delegate.watchConversationDelivery(conversationId);

  @override
  Future<HermesConversationBinding> loadConversationBinding(
    int conversationId,
  ) => delegate.loadConversationBinding(conversationId);

  @override
  Future<void> markConversationRead(
    int conversationId, {
    required DateTime readThrough,
  }) => delegate.markConversationRead(conversationId, readThrough: readThrough);

  @override
  Future<HermesQueuedText> queueReply({
    required int conversationId,
    required int targetLocalMessageId,
    required String text,
  }) async {
    final send = HeldHermesSend(
      text: text,
      targetLocalMessageId: targetLocalMessageId,
    );
    sends.add(send);
    await send.release.future;
    if (send.failure case final failure?) throw failure;
    return delegate.queueReply(
      conversationId: conversationId,
      targetLocalMessageId: targetLocalMessageId,
      text: text,
    );
  }

  @override
  Future<HermesQueuedText> queueText({
    required int conversationId,
    required String text,
  }) async {
    final send = HeldHermesSend(text: text, targetLocalMessageId: null);
    sends.add(send);
    await send.release.future;
    if (send.failure case final failure?) throw failure;
    return delegate.queueText(conversationId: conversationId, text: text);
  }

  @override
  Future<void> retryMessage(int localMessageId) =>
      retryHold?.future ?? delegate.retryMessage(localMessageId);

  @override
  Future<void> cancelMessage(int localMessageId) =>
      delegate.cancelMessage(localMessageId);

  @override
  Future<HermesQueuedText> sendMessageAgainAsNew(int localMessageId) =>
      againHold?.future ?? delegate.sendMessageAgainAsNew(localMessageId);
}

final class ControlledHermesRepository extends Mock
    implements HermesMessengerRepository, HermesRichMessengerRepository {
  ControlledHermesRepository(this.delegate, {this.holdBindings = false});

  final DriftHermesMessengerRepository delegate;
  final bool holdBindings;
  final StreamController<List<HermesConversationMessage>> _rich =
      StreamController<List<HermesConversationMessage>>.broadcast(sync: true);
  final StreamController<HermesConversationDelivery> _delivery =
      StreamController<HermesConversationDelivery>.broadcast(sync: true);
  final List<Completer<void>> bindingReleases = <Completer<void>>[];

  /// Every transcript window the screen subscribed with, in order.
  final List<int?> richWindowLimits = <int?>[];
  int retryCalls = 0;

  @override
  HermesTranscriptWindow openTranscriptWindow(
    int conversationId,
    int pageSize,
  ) => testHermesTranscriptWindow(
    watchRichConversationMessages(conversationId, limit: pageSize),
    onRefresh: () => richWindowLimits.add(pageSize),
  );

  @override
  Stream<List<HermesConversationMessage>> watchRichConversationMessages(
    int conversationId, {
    int? limit,
  }) {
    richWindowLimits.add(limit);
    return _rich.stream;
  }

  @override
  Stream<HermesConversationDelivery> watchConversationDelivery(
    int conversationId,
  ) => _delivery.stream;

  @override
  Future<HermesConversationBinding> loadConversationBinding(
    int conversationId,
  ) async {
    if (holdBindings) {
      final release = Completer<void>();
      bindingReleases.add(release);
      await release.future;
    }
    return delegate.loadConversationBinding(conversationId);
  }

  @override
  Future<void> markConversationRead(
    int conversationId, {
    required DateTime readThrough,
  }) => delegate.markConversationRead(conversationId, readThrough: readThrough);

  @override
  Future<HermesQueuedText> queueReply({
    required int conversationId,
    required int targetLocalMessageId,
    required String text,
  }) => delegate.queueReply(
    conversationId: conversationId,
    targetLocalMessageId: targetLocalMessageId,
    text: text,
  );

  @override
  Future<HermesQueuedText> queueText({
    required int conversationId,
    required String text,
  }) => delegate.queueText(conversationId: conversationId, text: text);

  @override
  Future<void> retryMessage(int localMessageId) {
    retryCalls++;
    return delegate.retryMessage(localMessageId);
  }

  @override
  Future<void> cancelMessage(int localMessageId) =>
      delegate.cancelMessage(localMessageId);

  @override
  Future<HermesQueuedText> sendMessageAgainAsNew(int localMessageId) =>
      delegate.sendMessageAgainAsNew(localMessageId);

  void emitRich(List<HermesConversationMessage> messages) =>
      _rich.add(messages);

  void emitRichError(Object error) => _rich.addError(error);

  void emitDelivery(HermesConversationDelivery delivery) =>
      _delivery.add(delivery);

  void emitDeliveryError(Object error) => _delivery.addError(error);

  Future<void> closeRich() => _rich.close();

  Future<void> closeDelivery() => _delivery.close();

  Future<void> dispose() async {
    if (!_rich.isClosed) await _rich.close();
    if (!_delivery.isClosed) await _delivery.close();
  }
}

final class TestLocalDataIdentityNotifier extends LocalDataIdentityNotifier {
  TestLocalDataIdentityNotifier(this.initialIdentity);

  final LocalDataIdentity initialIdentity;

  @override
  LocalDataIdentity build() => initialIdentity;
}

final class TestLocalDataPartitionController
    extends LocalDataPartitionController {
  @override
  LocalDataPartitionState build() =>
      LocalDataPartitionState.ready(ref.watch(localDataIdentityProvider));
}

List<Override> hermesRichOverrides(
  HermesRichTestFixture fixture,
  HermesMessengerRepository messenger,
  HermesRichMessengerRepository rich, {
  HermesTransientStatusStore? statusStore,
  HermesChatScope? chatScope,
}) => <Override>[
  networkStatusProvider.overrideWithValue(NetworkStatus.online),
  ...fixture.reviewOverrides,
  databaseProvider.overrideWithValue(fixture.db),
  conversationRepositoryProvider.overrideWithValue(
    ConversationRepositoryImpl(fixture.db),
  ),
  hermesMessengerRepositoryProvider.overrideWithValue(messenger),
  hermesRichMessengerRepositoryProvider.overrideWithValue(rich),
  hermesTransientStatusStoreProvider.overrideWithValue(
    statusStore ?? fixture.transientStore,
  ),
  if (chatScope != null) hermesChatScopeProvider.overrideWithValue(chatScope),
  appLifecycleServiceProvider.overrideWithValue(fixture.lifecycle),
];

HermesChatScope hermesChatScope(
  HermesMessengerRepository messenger,
  HermesRichMessengerRepository rich,
  HermesTransientStatusStore statusStore, {
  LocalDataIdentity identity = const LocalDataIdentity.guest(),
  HermesTransientStatusLeaseCoordinator? statusLeaseCoordinator,
  HermesInteractiveMessengerActions? interactiveMessengerActions,
}) => HermesChatScope(
  identity: identity,
  messengerRepository: messenger,
  richRepository: rich,
  transientStatusStore: statusStore,
  statusLeaseCoordinator:
      statusLeaseCoordinator ?? HermesTransientStatusLeaseCoordinator(),
  interactiveMessengerActions:
      interactiveMessengerActions ??
      HermesInteractiveMessengerActions(
        identity: identity,
        repository: messenger,
        partition: LocalDataPartitionState.ready(identity),
        partitionAccess: LocalDataPartitionAccess.ready,
        messenger: null,
        ownsAuthority: () => false,
      ),
);

/// Chat-screen behaviour tests run without motion, exactly as
/// [HermesRichTestFixture.app] already does by default (`reducedMotion: true`).
///
/// The live "Hermes is typing…" notice runs an ambient loop for as long as it
/// is on screen, and an ambient loop never lets `pumpAndSettle` return: it
/// would spin the fake clock until the status' own expiry timer fired and
/// removed the notice, silently changing what the test was looking at.
Widget withoutMotion(Widget child) => Builder(
  builder: (context) => MediaQuery(
    data: MediaQuery.of(context).copyWith(disableAnimations: true),
    child: child,
  ),
);

Widget hermesRichApp(
  HermesRichTestFixture fixture,
  HermesMessengerRepository messenger,
  HermesRichMessengerRepository rich, {
  HermesTransientStatusStore? statusStore,
  HermesChatScope? chatScope,
  ThemeData? theme,
}) => createTestApp(
  overrides: hermesRichOverrides(
    fixture,
    messenger,
    rich,
    statusStore: statusStore,
    chatScope: chatScope,
  ),
  theme: theme,
  child: withoutMotion(
    AppCanvas(child: ChatScreen(conversationId: fixture.conversation.id)),
  ),
);

Widget hermesIdentityDrivenRichApp({
  required HermesRichTestFixture first,
  required HermesRichTestFixture second,
  required HermesMessengerRepository repositoryA,
  required HermesMessengerRepository repositoryB,
  required LocalDataIdentity identityA,
  required LocalDataIdentity identityB,
  HermesInteractiveMessenger? interactiveA,
  HermesInteractiveMessenger? interactiveB,
}) => createTestApp(
  overrides: <Override>[
    networkStatusProvider.overrideWithValue(NetworkStatus.online),
    // Transcript/account tests use the media port without a native exporter.
    hermesAndroidMediaExportProvider.overrideWithValue(const AsyncData(null)),
    localDataIdentityProvider.overrideWith(
      () => TestLocalDataIdentityNotifier(identityA),
    ),
    localDataPartitionControllerProvider.overrideWith(
      TestLocalDataPartitionController.new,
    ),
    databaseProvider.overrideWith(
      (ref) => ref.watch(localDataIdentityProvider) == identityA
          ? first.db
          : second.db,
    ),
    conversationRepositoryProvider.overrideWith(
      (ref) => ConversationRepositoryImpl(ref.watch(databaseProvider)),
    ),
    hermesMessengerRepositoryProvider.overrideWith(
      (ref) => ref.watch(localDataIdentityProvider) == identityA
          ? repositoryA
          : repositoryB,
    ),
    hermesRichMessengerRepositoryProvider.overrideWith(
      (ref) => ref.watch(localDataIdentityProvider) == identityA
          ? repositoryA as HermesRichMessengerRepository
          : repositoryB as HermesRichMessengerRepository,
    ),
    hermesTransientStatusStoreProvider.overrideWith(
      (ref) => ref.watch(localDataIdentityProvider) == identityA
          ? first.transientStore
          : second.transientStore,
    ),
    if (first.review != null && second.review != null) ...[
      localDataWorkAdmissionBarrierProvider.overrideWith((ref) {
        final barrier = LocalDataWorkAdmissionBarrier(
          ref.watch(localDataIdentityProvider),
        );
        ref.onDispose(barrier.closeAndWait);
        return barrier;
      }),
      hermesRelayClientProvider.overrideWith(
        (ref) => ref.watch(localDataIdentityProvider) == identityA
            ? first.review!.client
            : second.review!.client,
      ),
      hermesRecoveryRepositoryProvider.overrideWith(
        (ref) => ref.watch(localDataIdentityProvider) == identityA
            ? first.repository
            : second.repository,
      ),
    ],
    if (interactiveA != null || interactiveB != null)
      hermesReadyInteractiveMessengerProvider.overrideWith(
        (ref) => ref.watch(localDataIdentityProvider) == identityA
            ? interactiveA
            : interactiveB,
      ),
    appLifecycleServiceProvider.overrideWithValue(first.lifecycle),
  ],
  child: withoutMotion(
    AppCanvas(child: ChatScreen(conversationId: first.conversation.id)),
  ),
);

HermesConversationDelivery availableDelivery({
  Map<int, HermesMessageDelivery> messages = const {},
}) => HermesConversationDelivery(
  availability: HermesConversationAvailability.available,
  messages: messages,
);

HermesConversationMessage richMessageWithContent(
  HermesConversationMessage source,
  String content,
) => HermesConversationMessage(
  message: source.message.copyWith(content: content),
  textFormat: HermesTextFormat.markdown,
  reply: source.reply,
  reactions: source.reactions,
  relayBinding: source.relayBinding,
  prompt: source.prompt,
);

Future<void> pumpHermesFrames(WidgetTester tester, [int count = 4]) async {
  for (var index = 0; index < count; index++) {
    await tester.pump(const Duration(milliseconds: 16));
  }
}

Future<void> showNewestHermesMessage(WidgetTester tester) async {
  tester
      .widget<HermesMessageHistory>(find.byType(HermesMessageHistory))
      .controller
      .scrollToBottom();
  await tester.pumpAndSettle();
}

Future<void> disposeHermesScreen(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(milliseconds: 1));
}
