// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart'
    show AsyncData, AsyncValueExtensions;
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:mocktail/mocktail.dart';
import 'package:record/record.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/cost/cost_reservation_journal.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart'
    show ConversationKind, SyncOperation;
import 'package:unboundchat/features/agent/data/providers/agent_run_state_provider.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/data/conversation_list_preview_cache.dart';
import 'package:unboundchat/features/chat/data/conversation_list_projection.dart';
import 'package:unboundchat/features/chat/data/providers/conversation_list_provider.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_list_ports.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_activity_providers.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_unread_providers.dart';
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart';
import 'package:unboundchat/features/chat/domain/conversation_activity.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_previews.dart';
import 'package:unboundchat/features/chat/presentation/widgets/message_bubble.dart'
    show messageAttachmentsProvider;
import 'package:unboundchat/features/folders/presentation/providers/folder_provider.dart';
import 'package:unboundchat/features/projects/presentation/providers/project_providers.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/onboarding/presentation/screens/onboarding_screen.dart';
import 'package:unboundchat/features/settings/presentation/providers/system_prompt_provider.dart';
import 'package:unboundchat/features/settings/presentation/providers/backup_provider.dart'
    show localBackupsProvider;
import 'package:unboundchat/services/chat/chat_streaming_service.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart'
    show ChatMessage;
import 'package:unboundchat/services/export/export_service.dart';
import 'package:unboundchat/services/free_tier/free_tier_providers.dart';
import 'package:unboundchat/services/free_tier/free_tier_service.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/voice/audio_recorder_providers.dart';
import 'package:unboundchat/services/voice/audio_recorder_service.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/sync/sync_service.dart'
    show SyncState, SyncStatus;
import 'package:unboundchat/shared/providers/connectivity_provider.dart';

import 'mock_services.dart';
import 'test_models.dart';

bool _fallbacksRegistered = false;

/// Registers mocktail fallback values for all non-primitive types
/// used with `any()`. Safe to call multiple times (idempotent).
void registerTestFallbackValues() {
  if (_fallbacksRegistered) return;
  _fallbacksRegistered = true;
  registerFallbackValue(ApiProvider.openRouter);
  registerFallbackValue(SyncOperation.create);
  registerFallbackValue(testModelGpt4o);
  registerFallbackValue(<ChatMessage>[]);
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
}

/// Creates a standard set of provider overrides for widget tests.
///
/// All platform-dependent providers are replaced with mocks or
/// in-memory implementations so tests can run without a device.
///
/// The returned [AppDatabase] is an in-memory Drift database that
/// the test can use to pre-populate data.
///
/// Usage:
/// ```dart
/// final (overrides, db) = createTestOverrides();
/// // ... pre-populate db ...
/// await tester.pumpWidget(
///   ProviderScope(overrides: overrides, child: ...),
/// );
/// ```
({List<Override> overrides, AppDatabase db}) createTestOverrides({
  List<AgentRun> activeAgentRuns = const <AgentRun>[],
  bool onboardingCompleted = true,
  bool hasApiKey = true,
  bool isFreeTierMode = false,
  FreeTierStatus? freeTierStatus,
  SubscriptionStatus? subscriptionStatus,
  bool effectivePro = true,
  List<UnifiedModel>? models,
  MockChatStreamingService? chatStreamingService,
  AudioRecorderService? audioRecorderService,
  MockSecureStorageService? secureStorage,
  MockExportService? exportService,
}) {
  registerTestFallbackValues();

  final db = AppDatabase.forTesting(NativeDatabase.memory());
  final mockSecureStorage = secureStorage ?? MockSecureStorageService();
  final mockChatStreaming = chatStreamingService ?? MockChatStreamingService();
  final mockExport = exportService ?? MockExportService();
  final mockSyncAuth = MockSyncAuthService();
  final mockSyncService = MockSyncService();
  final mockSyncQueueManager = MockSyncQueueManager();

  // Default stubs for secure storage
  when(
    () => mockSecureStorage.getApiKey(any()),
  ).thenAnswer((_) async => hasApiKey ? 'test-key' : null);
  when(
    () => mockSecureStorage.hasApiKey(any()),
  ).thenAnswer((_) async => hasApiKey);
  when(() => mockSecureStorage.getConfiguredProviders()).thenAnswer(
    (_) async => hasApiKey ? [ApiProvider.openRouter] : <ApiProvider>[],
  );

  // The guest store has a stable identity even before the first sign-in.
  // Keep this map local to this fixture and only handle journal keys.
  final costJournal = <String, String>{};
  when(
    () => mockSecureStorage.localDataIdentity,
  ).thenReturn(const LocalDataIdentity.guest());
  for (final key in [
    CostReservationJournal.storageName,
    '${CostReservationJournal.storageName}.0',
    '${CostReservationJournal.storageName}.1',
    '${CostReservationJournal.storageName}.unknown',
  ]) {
    when(
      () => mockSecureStorage.read(key),
    ).thenAnswer((_) async => costJournal[key]);
    when(() => mockSecureStorage.write(key, any())).thenAnswer((call) async {
      costJournal[key] = call.positionalArguments[1] as String;
    });
  }

  // Default stubs for chat streaming
  when(() => mockChatStreaming.hasActiveSession(any())).thenReturn(false);
  when(() => mockChatStreaming.getSession(any())).thenReturn(null);
  when(() => mockChatStreaming.dispose()).thenReturn(null);

  // Default stubs for sync auth
  when(() => mockSyncAuth.dispose()).thenAnswer((_) async {});
  when(
    () => mockSyncAuth.authStateStream,
  ).thenAnswer((_) => Stream.value(SyncAuthState.unauthenticated));
  when(() => mockSyncAuth.isAuthenticated).thenReturn(false);
  when(() => mockSyncAuth.isAnonymousAccount).thenReturn(false);
  when(() => mockSyncAuth.userEmail).thenReturn(null);
  when(
    () => mockSyncAuth.getAttachmentSyncEnabled(),
  ).thenAnswer((_) async => false);
  when(() => mockSyncQueueManager.getPendingCount()).thenAnswer((_) async => 0);
  when(
    () => mockSyncQueueManager.enqueue(
      entityType: any(named: 'entityType'),
      entityId: any(named: 'entityId'),
      syncId: any(named: 'syncId'),
      operation: any(named: 'operation'),
      skipIfExists: any(named: 'skipIfExists'),
    ),
  ).thenAnswer((_) async => 1);
  when(
    () => mockSyncQueueManager.enqueueAgentMemory(
      agentMemoryId: any(named: 'agentMemoryId'),
      syncId: any(named: 'syncId'),
      operation: any(named: 'operation'),
    ),
  ).thenAnswer((_) async => 1);
  when(
    () => mockSyncQueueManager.enqueueMessage(
      messageId: any(named: 'messageId'),
      syncId: any(named: 'syncId'),
      operation: any(named: 'operation'),
    ),
  ).thenAnswer((_) async => 1);
  when(
    () => mockSyncQueueManager.removeForEntity(
      entityType: any(named: 'entityType'),
      entityId: any(named: 'entityId'),
    ),
  ).thenAnswer((_) async {});
  when(
    () => mockSyncQueueManager.prepareDeleteForEntity(
      entityType: any(named: 'entityType'),
      entityId: any(named: 'entityId'),
      localSyncId: any(named: 'localSyncId'),
      holdUnidentifiedDelete: any(named: 'holdUnidentifiedDelete'),
    ),
  ).thenAnswer((_) async => (hardDelete: true, syncId: null));

  // Default stubs for sync service (prevents MissingStubError when
  // ConversationRepositoryImpl calls syncLastReadAt, etc.)
  when(
    () => mockSyncService.syncLastReadAt(any(), readAt: any(named: 'readAt')),
  ).thenAnswer((_) async {});
  when(() => mockSyncService.dispose()).thenReturn(null);
  when(() => mockSyncService.setAttachmentSyncEnabled(any())).thenReturn(null);
  when(() => mockSyncService.setWiping(any())).thenReturn(null);

  final effectiveModels = models ?? testModels;
  final effectiveFreeTierStatus = freeTierStatus ?? FreeTierStatus.unknown();

  final overrides = <Override>[
    // Database — in-memory for isolation
    databaseProvider.overrideWithValue(db),
    // Widget pumps advance fake time without servicing worker-isolate I/O.
    // Keep the real projection/parser; isolate scheduling has its own test.
    conversationListProjectionProvider.overrideWith(
      (ref) => ConversationListProjection(
        ref.watch(databaseProvider),
        runPreviews: (inputs) async => renderConversationListPreviews(inputs),
      ),
    ),

    // Secure storage — mock
    secureStorageProvider.overrideWithValue(mockSecureStorage),
    hasAnyApiKeyProvider.overrideWith((_) => Future.value(hasApiKey)),
    configuredProvidersProvider.overrideWith(
      (_) =>
          Future.value(hasApiKey ? [ApiProvider.openRouter] : <ApiProvider>[]),
    ),

    // Onboarding
    onboardingCompletedProvider.overrideWith(
      (_) => Future.value(onboardingCompleted),
    ),

    // Models — pre-populated with test fixtures
    modelsNotifierProvider.overrideWith(
      () => _TestModelsNotifier(
        ModelsState(models: effectiveModels, lastFetched: DateTime.now()),
      ),
    ),
    allModelsProvider.overrideWithValue(effectiveModels),
    modelsProvider.overrideWithValue(effectiveModels),

    // Connectivity — always online
    connectivityStreamProvider.overrideWith(
      (_) => Stream.value(NetworkStatus.online),
    ),
    isOnlineProvider.overrideWithValue(true),

    // Chat streaming — mock
    chatStreamingServiceProvider.overrideWithValue(mockChatStreaming),
    // Voice recorder — platform-free no-op. ChatInput subscribes to native
    // recorder state during init even when the microphone is never used.
    if (audioRecorderService != null)
      audioRecorderServiceProvider.overrideWithValue(audioRecorderService)
    else
      audioRecorderServiceProvider.overrideWith((ref) {
        final service = AudioRecorderService(recorder: _NoopAudioRecorder());
        ref.onDispose(service.dispose);
        return service;
      }),

    // Free tier
    freeTierStatusProvider.overrideWith(
      (_) => Future.value(effectiveFreeTierStatus),
    ),
    isFreeTierModeProvider.overrideWith((_) => Future.value(isFreeTierMode)),
    canSendMessagesProvider.overrideWith(
      (_) => Future.value(
        hasApiKey ||
            (isFreeTierMode &&
                effectiveFreeTierStatus.availability ==
                    FreeTierAvailability.available &&
                effectiveFreeTierStatus.hasMessagesRemaining),
      ),
    ),

    // Sync — no-op mocks
    syncAuthProvider.overrideWithValue(mockSyncAuth),
    syncServiceProvider.overrideWithValue(mockSyncService),
    syncQueueManagerProvider.overrideWithValue(mockSyncQueueManager),
    syncAuthStateProvider.overrideWith(
      (_) => Stream.value(SyncAuthState.unauthenticated),
    ),
    isSyncReadyProvider.overrideWithValue(false),
    syncStatusProvider.overrideWithValue(
      AsyncData(SyncStatus(state: SyncState.disabled)),
    ),
    pendingSyncCountProvider.overrideWithValue(const AsyncData(0)),

    // Subscription — Pro enabled (unlocks folders etc.)
    subscriptionStatus == null
        ? subscriptionStatusProvider.overrideWith(
            (_) => Stream.value(SubscriptionStatus.free()),
          )
        : subscriptionStatusProvider.overrideWithValue(
            AsyncData(subscriptionStatus),
          ),
    isProProvider.overrideWithValue(false),
    debugProActiveProvider.overrideWith((_) => Future.value(false)),
    effectiveProProvider.overrideWithValue(effectivePro),
    // subscriptionLinkedProvider hits `Supabase.instance.client` directly,
    // which is uninitialized in tests. Force it to a stable value.
    subscriptionLinkedProvider.overrideWithValue(false),

    // The storage identity now lets BackupService reach the local filesystem.
    // Screen fixtures have no disk backups; tests can override this with rows.
    localBackupsProvider.overrideWith((_) async => const []),

    // Export
    exportServiceProvider.overrideWithValue(mockExport),

    // Agent run inbox badge (ChatAppBar) — without this, widgets that mount
    // the app bar reach the real repository provider chain and leak a
    // pending timer through test teardown.
    agentActiveRunsProvider.overrideWith((_) => Stream.value(activeAgentRuns)),
  ];

  return (overrides: overrides, db: db);
}

class _TestModelsNotifier extends ModelsNotifier {
  _TestModelsNotifier(this._initialState);

  final ModelsState _initialState;

  @override
  ModelsState build() {
    super.build();
    return _initialState;
  }
}

class _NoopAudioRecorder implements AudioRecorderClient {
  @override
  Future<void> cancel() async {}

  @override
  Future<void> dispose() async {}

  @override
  Future<bool> hasPermission() async => false;

  @override
  Future<bool> isRecording() async => false;

  @override
  Stream<Amplitude> onAmplitudeChanged(Duration interval) =>
      const Stream.empty();

  @override
  Stream<RecordState> onStateChanged() => const Stream.empty();

  @override
  Future<void> start(RecordConfig config, {required String path}) async {}

  @override
  Future<String?> stop() async => null;
}

/// Overrides for DB-backed stream providers that would otherwise
/// create Drift StreamQueryStore timers, causing pumpAndSettle() to
/// hang or fail with "A Timer is still pending".
///
/// Call this in [buildSubject] with optional custom data:
/// ```dart
/// overrides: [
///   ...overrides,
///   ...streamOverrides(conversations: [conv1, conv2]),
/// ]
/// ```
List<Override> streamOverrides({
  List<Conversation> conversations = const [],
  List<Conversation> conversationsWithoutFolder = const [],
  List<Conversation> bookmarkedConversations = const [],
  List<Folder> folders = const [],
  List<Project> projects = const [],
  List<SystemPrompt> systemPrompts = const [],
  SystemPrompt? defaultSystemPrompt,
  Map<int, List<Attachment>> messageAttachments = const {},
  Map<int, List<Citation>> messageCitations = const {},
  Map<int, List<SearchImage>> messageSearchImages = const {},
  bool settled = false,
  List<ConversationListItem> Function()? visibleItems,
}) {
  return [
    // These are presentation snapshots, including under disabled TickerMode.
    // Keep their supplied row order and metadata together; real-port tests do
    // not use this helper and exercise the database projection separately.
    visibleConversationListViewProvider.overrideWith(
      (ref) => visibleItems == null
          ? ref.watch(conversationListViewProvider)
          : AsyncData(visibleItems()),
    ),
    conversationListViewProvider.overrideWith((ref) {
      return ref
          .watch(conversationsProvider)
          .whenData(
            (rows) => [
              for (final row in rows)
                ConversationListItem(
                  localConversationId: row.id,
                  kind: row.kind,
                  title: row.title,
                  engineLabel: row.modelId ?? '',
                  createdAt: row.createdAt,
                  activityAt: ConversationActivity.of(
                    row,
                    localActivity: row.kind == ConversationKind.local
                        ? (ref
                              .watch(localConversationActivityProvider)
                              .value?[row.id])
                        : null,
                  ),
                  preview: row.kind == ConversationKind.hermesRelay
                      ? (ref
                            .watch(hermesConversationPreviewsProvider)
                            .value?[row.id])
                      : ref.watch(lastMessagePreviewProvider(row.id)).value,
                  unread:
                      ref
                          .watch(
                            row.kind == ConversationKind.local
                                ? unseenLocalConversationIdsProvider
                                : unseenHermesConversationIdsProvider,
                          )
                          .value
                          ?.contains(row.id) ??
                      false,
                  archived: false,
                  availability: row.kind == ConversationKind.local
                      ? ConversationListAvailability.available
                      : ConversationListAvailability.unknown,
                  origin: null,
                  pendingMutation: null,
                ),
            ],
          );
    }),
    settled
        ? conversationsProvider.overrideWithValue(AsyncData(conversations))
        : conversationsProvider.overrideWith(
            (_) => Stream.value(conversations),
          ),
    settled
        ? conversationsWithoutFolderProvider.overrideWithValue(
            AsyncData(conversationsWithoutFolder),
          )
        : conversationsWithoutFolderProvider.overrideWith(
            (_) => Stream.value(conversationsWithoutFolder),
          ),
    settled
        ? bookmarkedConversationsProvider.overrideWithValue(
            AsyncData(bookmarkedConversations),
          )
        : bookmarkedConversationsProvider.overrideWith(
            (_) => Stream.value(bookmarkedConversations),
          ),
    settled
        ? foldersProvider.overrideWithValue(AsyncData(folders))
        : foldersProvider.overrideWith((_) => Stream.value(folders)),
    settled
        ? projectsProvider.overrideWithValue(AsyncData(projects))
        : projectsProvider.overrideWith((_) => Stream.value(projects)),
    settled
        ? systemPromptsProvider.overrideWithValue(AsyncData(systemPrompts))
        : systemPromptsProvider.overrideWith(
            (_) => Stream.value(systemPrompts),
          ),
    settled
        ? defaultSystemPromptProvider.overrideWithValue(
            AsyncData(defaultSystemPrompt),
          )
        : defaultSystemPromptProvider.overrideWith(
            (_) => Future.value(defaultSystemPrompt),
          ),
    // Family provider: prevents Drift stream queries when
    // folder cards render conversation counts.
    folderConversationCountProvider.overrideWith((_, _) => Stream.value(0)),
    projectConversationCountProvider.overrideWith((_, _) => Stream.value(0)),
    projectFileCountProvider.overrideWith((_, _) => Stream.value(0)),
    // Family provider: prevents Drift stream queries when
    // message bubbles render attachment indicators.
    messageAttachmentsProvider.overrideWith(
      (_, messageId) => Stream.value(messageAttachments[messageId] ?? const []),
    ),
    messageCitationsProvider.overrideWith(
      (_, messageId) => Stream.value(messageCitations[messageId] ?? const []),
    ),
    messageSearchImagesProvider.overrideWith(
      (_, messageId) =>
          Stream.value(messageSearchImages[messageId] ?? const []),
    ),
    // Family provider: prevents Drift stream queries when conversation rows
    // render the last-message preview line.
    lastMessagePreviewProvider.overrideWith((_, _) => Stream.value(null)),
  ];
}

/// Observes timers owned by a callback while Flutter supplies the fake clock.
/// The timers are real zone delegates, so cancellation is production behavior.
final class SettlementTimerProbe {
  SettlementTimerProbe(this._pump);

  final Future<void> Function(Duration) _pump;
  final List<({Timer timer, Duration duration})> _timers = [];

  Iterable<({Timer timer, Duration duration})> get pendingTimers =>
      _timers.where((entry) => entry.timer.isActive);

  Future<void> flushMicrotasks() => _pump(Duration.zero);
  Future<void> elapse(Duration duration) => _pump(duration);

  Future<void> run(Future<void> Function(SettlementTimerProbe) action) =>
      runZoned(
        () => action(this),
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            final timer = parent.createTimer(zone, duration, callback);
            _timers.add((timer: timer, duration: duration));
            return timer;
          },
          createPeriodicTimer: (self, parent, zone, duration, callback) {
            final timer = parent.createPeriodicTimer(zone, duration, callback);
            _timers.add((timer: timer, duration: duration));
            return timer;
          },
        ),
      );
}
