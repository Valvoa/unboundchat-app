// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/database/tables.dart' show ConversationKind;
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/presentation/controllers/chat_scroll_controller.dart';
import 'package:unboundchat/features/chat/presentation/controllers/chat_sender.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/models/data/providers/recent_agents_provider.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/app_lifecycle_service.dart';
import 'package:unboundchat/services/file/file_picker_service.dart';

import '../../../helpers/hermes_send_fixture.dart';
import '../../../helpers/test_app.dart';
import '../../../helpers/test_database.dart';

final class _MockChatScrollController extends Mock
    implements ChatScrollController {}

final class _MockAppLifecycleService extends Mock
    implements AppLifecycleService {}

final class _MockFilePickerService extends Mock implements FilePickerService {}

final class _FakeHermesRepository implements HermesMessengerRepository {
  final queued = <({int conversationId, String text})>[];
  bool reject = false;
  late DriftHermesMessengerRepository bindingRepository;

  @override
  Stream<List<Message>> watchConversationMessages(int conversationId) =>
      const Stream.empty();

  @override
  Future<void> deleteConversationLocally(int conversationId) async {}

  @override
  Future<void> setBookmarkedLocally(
    int conversationId, {
    required bool bookmarked,
  }) async {}

  @override
  Future<void> setFolderLocally(
    int conversationId, {
    required int? folderId,
  }) async {}

  @override
  Future<HermesQueuedText> queueText({
    required int conversationId,
    required String text,
  }) async {
    if (reject) {
      throw const HermesMessengerException(HermesMessengerFailure.invalidText);
    }
    queued.add((conversationId: conversationId, text: text));
    return HermesQueuedText(
      localMessageId: queued.length,
      clientMessageId: 'client-${queued.length}',
    );
  }

  @override
  Future<void> advanceAcknowledgedCursor({
    required String gatewayId,
    required int cursor,
  }) async {}

  @override
  Future<void> applyRemoteEventBatch({
    required String gatewayId,
    required int nextCursor,
    required List<HermesRemoteEvent> events,
  }) async {}

  @override
  Future<HermesConversationBinding> bindChannel({
    required String gatewayId,
    required String localDeviceId,
    required String channelId,
    required String displayName,
  }) => throw UnimplementedError();

  @override
  Future<HermesGatewayDeliverySnapshot?> loadGatewayDeliverySnapshot(
    String gatewayId,
  ) async => null;

  @override
  Future<void> markConversationRead(
    int conversationId, {
    required DateTime readThrough,
  }) async {}

  @override
  Future<void> markOutboxItemAccepted({
    required String gatewayId,
    required String channelId,
    required String clientMessageId,
    required String relayMessageId,
    required String eventId,
    required int sequence,
  }) async {}

  @override
  Future<void> renameConversationLocally(
    int conversationId,
    String title,
  ) async {}

  @override
  Future<HermesConversationBinding> loadConversationBinding(
    int conversationId,
  ) => bindingRepository.loadConversationBinding(conversationId);

  @override
  Future<void> applyConfirmedChannelRename({
    required int conversationId,
    required String gatewayId,
    required String channelId,
    required String displayName,
  }) => throw UnimplementedError();

  @override
  Stream<Set<String>> watchPendingGatewayIds() => const Stream.empty();

  @override
  Stream<HermesConversationDelivery> watchConversationDelivery(
    int conversationId,
  ) => const Stream.empty();

  @override
  Stream<Set<String>> watchAutomaticOutboxGatewayIds() => const Stream.empty();

  @override
  Future<void> applyTopologySnapshot(HermesTopologySnapshot snapshot) async {}

  @override
  Future<HermesOutboxClaimBatch> claimEligibleOutboxAttempts(
    String gatewayId, {
    int maxAttempts = 4,
    Set<String> excludedChannelIds = const {},
  }) async => const HermesOutboxClaimBatch(attempts: []);

  @override
  Future<bool> finishOutboxAttempt(
    HermesOutboxAttemptFence fence,
    HermesOutboxOutcome outcome,
  ) async => false;

  @override
  Future<void> recoverInterruptedOutbox() async {}

  @override
  Future<void> retryMessage(int localMessageId) async {}

  @override
  Future<void> cancelMessage(int localMessageId) async {}

  @override
  Future<HermesQueuedText> sendMessageAgainAsNew(int localMessageId) =>
      throw UnimplementedError();
}

void main() {
  test('messenger fake has no durable conversation capability', () {
    final scope = ProviderContainer(
      overrides: [
        hermesMessengerRepositoryProvider.overrideWithValue(
          _FakeHermesRepository(),
        ),
      ],
    );
    addTearDown(scope.dispose);
    expect(scope.read(hermesMessengerConversationsProvider), isNull);
  });

  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;

  setUp(() async {
    await initTestPreferences();
    db = createTestDatabase();
  });

  tearDown(() => db.close());

  testWidgets('Hermes text routes before every model read', (tester) async {
    final conversationId = await _insertConversation(
      tester,
      db,
      ConversationKind.hermesRelay,
    );
    final hermes = _FakeHermesRepository();
    final harness = await _pumpSender(
      tester,
      db: db,
      conversationId: conversationId,
      hermes: hermes,
      modelOverride: selectedModelProvider.overrideWith(
        (ref) => throw StateError('selected model must not be read'),
      ),
    );
    final l10n = lookupAppLocalizations(const Locale('en'));

    expect(await harness.sender.sendText(l10n, 'plain send', const []), isTrue);
    final agentResult = await harness.sender.sendText(
      l10n,
      'stale Agent mode send',
      const [],
    );

    expect(agentResult, isTrue);
    expect(hermes.queued, [
      (conversationId: conversationId, text: 'plain send'),
      (conversationId: conversationId, text: 'stale Agent mode send'),
    ]);
    expect(harness.snackBars, isEmpty);
  });

  testWidgets('Hermes text works with no selected model', (tester) async {
    final conversationId = await _insertConversation(
      tester,
      db,
      ConversationKind.hermesRelay,
    );
    final hermes = _FakeHermesRepository();
    final harness = await _pumpSender(
      tester,
      db: db,
      conversationId: conversationId,
      hermes: hermes,
      modelOverride: selectedModelProvider.overrideWithValue(null),
    );

    await harness.sender.sendText(
      lookupAppLocalizations(const Locale('en')),
      'offline relay text',
      const [],
    );

    expect(hermes.queued.single.text, 'offline relay text');
  });

  testWidgets('Hermes resets stale web state before send', (tester) async {
    final conversationId = await _insertConversation(
      tester,
      db,
      ConversationKind.hermesRelay,
    );
    final hermes = _FakeHermesRepository();
    final harness = await _pumpSender(
      tester,
      db: db,
      conversationId: conversationId,
      hermes: hermes,
      modelOverride: selectedModelProvider.overrideWith(
        (ref) => throw StateError('selected model must not be read'),
      ),
    );
    harness.container.read(webSearchEnabledProvider.notifier).state = true;

    await harness.sender.sendText(
      lookupAppLocalizations(const Locale('en')),
      'relay text',
      const [],
    );

    expect(harness.container.read(webSearchEnabledProvider), isFalse);
    expect(hermes.queued.single.text, 'relay text');
  });

  testWidgets('Hermes attachments audio and AI retry stop before model paths', (
    tester,
  ) async {
    final conversationId = await _insertConversation(
      tester,
      db,
      ConversationKind.hermesRelay,
    );
    final hermes = _FakeHermesRepository();
    final harness = await _pumpSender(
      tester,
      db: db,
      conversationId: conversationId,
      hermes: hermes,
      modelOverride: selectedModelProvider.overrideWith(
        (ref) => throw StateError('selected model must not be read'),
      ),
    );
    final l10n = lookupAppLocalizations(const Locale('en'));
    final attachment = PickedAttachment(
      path: '/does/not/matter.txt',
      name: 'kept.txt',
      size: 4,
      mimeType: 'text/plain',
      type: AttachmentType.document,
    );
    final attachments = [attachment];

    expect(
      await harness.sender.sendText(l10n, 'with file', attachments),
      isFalse,
    );
    await harness.sender.sendAudio(l10n, '/does/not/matter.wav', const []);
    await harness.sender.retryLast(l10n);

    expect(attachments, hasLength(1));
    expect(attachments.single, same(attachment));
    expect(hermes.queued, isEmpty);
    expect(harness.snackBars, [
      (message: l10n.failedToSend, kind: SnackBarKind.warning),
      (message: l10n.audioTranscriptionNotAvailable, kind: SnackBarKind.error),
    ]);
  });

  testWidgets('Hermes rejected queue is not accepted by either text send', (
    tester,
  ) async {
    final conversationId = await _insertConversation(
      tester,
      db,
      ConversationKind.hermesRelay,
    );
    final hermes = _FakeHermesRepository()..reject = true;
    final harness = await _pumpSender(
      tester,
      db: db,
      conversationId: conversationId,
      hermes: hermes,
      modelOverride: selectedModelProvider.overrideWithValue(null),
    );
    final l10n = await AppLocalizations.delegate.load(const Locale('en'));
    expect(await harness.sender.sendText(l10n, 'declined', const []), isFalse);
    expect(await harness.sender.sendText(l10n, 'declined', const []), isFalse);
    expect(hermes.queued, isEmpty);
    expect(harness.snackBars, hasLength(2));
  });

  testWidgets('local chat still follows normal missing-model behavior', (
    tester,
  ) async {
    final conversationId = await _insertConversation(
      tester,
      db,
      ConversationKind.local,
    );
    final hermes = _FakeHermesRepository();
    final harness = await _pumpSender(
      tester,
      db: db,
      conversationId: conversationId,
      hermes: hermes,
      modelOverride: selectedModelProvider.overrideWithValue(null),
    );
    final l10n = lookupAppLocalizations(const Locale('en'));

    await harness.sender.sendText(l10n, 'normal local text', const []);

    expect(hermes.queued, isEmpty);
    expect(harness.snackBars, [
      (message: l10n.pleaseSelectModelFirst, kind: SnackBarKind.neutral),
    ]);
  });

  testWidgets('missing existing chat fails closed before model reads', (
    tester,
  ) async {
    final hermes = _FakeHermesRepository();
    final harness = await _pumpSender(
      tester,
      db: db,
      conversationId: 404,
      hermes: hermes,
      modelOverride: selectedModelProvider.overrideWith(
        (ref) => throw StateError('selected model must not be read'),
      ),
    );
    final l10n = lookupAppLocalizations(const Locale('en'));

    expect(
      await harness.sender.sendText(l10n, 'unknown chat', const []),
      isFalse,
    );

    expect(hermes.queued, isEmpty);
    expect(harness.snackBars, [
      (message: l10n.failedToSend, kind: SnackBarKind.error),
    ]);
  });
  testWidgets(
    'identity replacement during send preparation never queues old text',
    (tester) async {
      final conversationId = await _insertConversation(
        tester,
        db,
        ConversationKind.hermesRelay,
      );
      final hermes = _FakeHermesRepository();
      final harness = await _pumpSender(
        tester,
        db: db,
        conversationId: conversationId,
        hermes: hermes,
        changeIdentityDuringReview: true,
        modelOverride: selectedModelProvider.overrideWith(
          (_) => throw StateError('Review must not read selected model'),
        ),
      );
      await expectLater(
        harness.sender.sendText(
          lookupAppLocalizations(const Locale('en')),
          'original account draft',
          const [],
        ),
        completion(isFalse),
      );
      expect(hermes.queued, isEmpty);
      expect(harness.snackBars, isEmpty);
    },
  );
}

Future<int> _insertConversation(
  WidgetTester tester,
  AppDatabase db,
  ConversationKind kind,
) async {
  if (kind == ConversationKind.hermesRelay) {
    // Asset decoding uses a real isolate; finish fixture work outside the
    // widget's fake clock so its watchdog cannot outlive the test.
    return _joinActualReview(tester, () async {
      final repository = DriftHermesMessengerRepository(db);
      final binding = await repository.bindChannel(
        gatewayId: 'gateway-1',
        localDeviceId: hermesSendDeviceId,
        channelId: 'channel-1',
        displayName: 'Chat',
      );
      await adoptHermesRecipient(repository, 'gateway-1');
      await repository.settleIconAssignments();
      return binding.conversationId;
    });
  }
  return db
      .into(db.conversations)
      .insert(ConversationsCompanion.insert(title: 'Chat', kind: Value(kind)));
}

Future<
  ({
    ChatSender sender,
    ProviderContainer container,
    List<({String message, SnackBarKind kind})> snackBars,
  })
>
_pumpSender(
  WidgetTester tester, {
  required AppDatabase db,
  required int conversationId,
  required _FakeHermesRepository hermes,
  required Override modelOverride,
  bool changeIdentityDuringReview = false,
}) async {
  final review = await HermesSendFixture.create(tester);
  addTearDown(review.dispose);
  hermes.bindingRepository = DriftHermesMessengerRepository(db);
  late ProviderContainer container;
  late ChatSender sender;
  if (changeIdentityDuringReview) {
    review.beforePrepare = () async {
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(
            LocalDataIdentity.authenticated('replacement-account'),
          );
    };
  }
  final snackBars = <({String message, SnackBarKind kind})>[];
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        ...review.overrides,
        databaseProvider.overrideWithValue(db),
        hermesRecoveryRepositoryProvider.overrideWithValue(
          hermes.bindingRepository,
        ),
        modelOverride,
        conversationRepositoryProvider.overrideWithValue(
          ConversationRepositoryImpl(db),
        ),
        hermesMessengerRepositoryProvider.overrideWithValue(hermes),
      ],
      child: Consumer(
        builder: (context, ref, _) {
          container = ProviderScope.containerOf(context, listen: false);
          sender = ChatSender(
            ref: ref,
            container: container,
            prepareHermesSends: (conversationId, current) => _joinActualReview(
              tester,
              () => review.prepare(container, conversationId, current),
            ),
            scroll: _MockChatScrollController(),
            lifecycle: _MockAppLifecycleService(),
            filePicker: _MockFilePickerService(),
            getConversationId: () => conversationId,
            setConversationId: (_) {},
            notifyConversationCreated: (_) {},
            attachStreamingObservers: () {},
            isMounted: () => true,
            showSnackBar:
                ({
                  required String message,
                  SnackBarKind kind = SnackBarKind.neutral,
                  String? actionLabel,
                  VoidCallback? onAction,
                }) {
                  snackBars.add((message: message, kind: kind));
                },
          );
          return const SizedBox.shrink();
        },
      ),
    ),
  );
  // Resolve agent recents here, in fake time. First read inside the review's
  // real-async join, the cached preferences future would resume a queued
  // send's recents write outside fake time, and the send would never settle.
  container.read(recentAgentsProvider.notifier);
  await tester.pump();
  return (sender: sender, container: container, snackBars: snackBars);
}

// Dio schedules real event-queue work; direct controller tests must join that
// work outside Widget FakeAsync. Preserve the original exception for expectLater
// rather than letting runAsync consume it as a framework-level test failure.
Future<T> _joinActualReview<T>(
  WidgetTester tester,
  Future<T> Function() work,
) async {
  Object? failure;
  StackTrace? failureTrace;
  late T result;
  await tester.runAsync(() async {
    try {
      result = await work();
    } catch (error, stackTrace) {
      failure = error;
      failureTrace = stackTrace;
    }
  });
  if (failure != null) Error.throwWithStackTrace(failure!, failureTrace!);
  return result;
}
