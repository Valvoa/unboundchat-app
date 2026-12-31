// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui';

import 'package:dio/dio.dart'
    show
        CancelToken,
        Dio,
        DioException,
        DioExceptionType,
        HttpClientAdapter,
        RequestOptions,
        Response,
        ResponseBody,
        ResponseType;
import 'package:drift/drift.dart' as drift;
import 'package:drift/isolate.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/foundation.dart' show debugPrintSynchronously;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:unboundchat/core/config/locale_provider.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart' as tables;
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/utils/hash_utils.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/data/repositories/attachment_repository.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/features/chat/domain/repositories/message_repository.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart'
    show conversationRepositoryProvider, messageRepositoryProvider;
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/settings/data/models/budget_settings.dart';
import 'package:unboundchat/features/settings/data/providers/budget_provider.dart';
import 'package:unboundchat/features/settings/data/providers/budget_warning_localizer.dart';
import 'package:unboundchat/features/settings/data/repositories/cost_event_repository.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/shared/providers/app_localizations_provider.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_errors.dart'
    show handleOpenRouterDioErrorAsync;
import 'package:unboundchat/services/api/openrouter/openrouter_response_decoder.dart';
import 'package:unboundchat/services/api/gemini_service.dart';
import 'package:unboundchat/services/api/openai_service.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/background/background_streaming_service.dart';
import 'package:unboundchat/services/chat/chat_streaming_service.dart';
import 'package:unboundchat/services/chat/generated_image_attachment_service.dart';
import 'package:unboundchat/services/chat/chat_message_history_builder.dart';
import 'package:unboundchat/services/cost/cost_reservation_journal.dart';
import 'package:unboundchat/services/cost/cost_reservation_ledger.dart';
import 'package:unboundchat/services/cost/generation_cost_lookup.dart';
import 'package:unboundchat/services/chat/title_generation_service.dart';
import 'package:unboundchat/services/free_tier/free_tier_providers.dart';
import 'package:unboundchat/services/free_tier/free_tier_service.dart';
import 'package:unboundchat/services/privacy/ai_transfer_client_admission.dart';
import 'package:unboundchat/services/privacy/privacy_settings_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/tools/tool_models.dart';

import '../../../helpers/memory_identity_persistence.dart';
import '../../../helpers/mock_services.dart';
import '../../../helpers/recording_partition_hooks.dart';
import '../../../helpers/test_data_builders.dart';
import '../../../helpers/test_models.dart';
import '../../../helpers/test_provider_overrides.dart';

class _MockGeneratedImages extends Mock
    implements GeneratedImageAttachmentService {}

class _MockBackgroundStreamingLease extends Mock
    implements BackgroundStreamingLease {}

class _MockBackgroundStreamingService extends Mock
    implements BackgroundStreamingService {}

class _GeminiRefusalAdapter implements HttpClientAdapter {
  final listening = Completer<void>();
  final reject = Completer<void>();

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (!listening.isCompleted) listening.complete();
    await reject.future;
    return ResponseBody.fromString(
      '{"error":{"code":503,"status":"UNAVAILABLE","message":"busy"}}',
      503,
    );
  }

  @override
  void close({bool force = false}) {}
}

Future<OpenRouterException> parseOpenRouterRefusal(
  ResponseBody body, {
  bool freeTier = false,
}) {
  final request = RequestOptions(
    path: '/chat/completions',
    responseType: ResponseType.stream,
  );
  return handleOpenRouterDioErrorAsync(
    DioException(
      requestOptions: request,
      type: DioExceptionType.badResponse,
      response: Response<ResponseBody>(
        requestOptions: request,
        statusCode: body.statusCode,
        data: body,
      ),
    ),
    freeTier: freeTier,
  );
}

class _RecordingBudgetNotifier extends BudgetNotifier {
  _RecordingBudgetNotifier(this.recordedCosts);

  static final warning = BudgetLimitsWarning(
    periods: [
      const BudgetPeriodWarning(
        period: BudgetPeriod.daily,
        spent: 2,
        limit: 1,
        percent: 200,
        level: BudgetWarningLevel.exceeded,
      ),
    ],
    source: BudgetSource.openRouter,
  );

  final List<double> recordedCosts;
  bool blockPaidTurns = false;
  bool blockOnReservations = false;
  final Map<String, double?> reservations = {};
  final List<String> dispatchedAdmissions = [];
  final List<String> releasedAdmissions = [];
  final List<String> promotedAdmissions = [];
  int admissionSequence = 0;
  int generationHoldWrites = 0;
  Completer<void>? reconciliationObserved;

  @override
  BudgetSettings build() => BudgetSettings.defaults;

  @override
  Future<void> recordCost(double cost) async {
    recordedCosts.add(cost);
  }

  @override
  void reserveGenerationCost({
    required LocalDataIdentity identity,
    required String generationId,
    required double? amount,
    required ApiProviderType provider,
    required String modelId,
  }) {
    generationHoldWrites++;
    reservations[generationId] = amount;
  }

  @override
  Future<GenerationAdmissionReservation?> reserveGenerationAdmission({
    required LocalDataIdentity identity,
    required ApiProviderType provider,
    required String modelId,
  }) async {
    if (await shouldBlockSending()) return null;
    final id = 'test-admission:${admissionSequence++}';
    reservations[id] = null;
    return GenerationAdmissionReservation(
      identity: identity,
      reservationId: id,
      release: () {
        releasedAdmissions.add(id);
        reservations.remove(id);
      },
      dispatch: () async => dispatchedAdmissions.add(id),
    );
  }

  @override
  void promoteGenerationAdmission({
    required GenerationAdmissionReservation admission,
    required String generationId,
    required double? amount,
    required ApiProviderType provider,
    required String modelId,
  }) {
    if (!admission.transfer()) return;
    generationHoldWrites++;
    promotedAdmissions.add(admission.reservationId);
    reservations.remove(admission.reservationId);
    reservations[generationId] = amount;
  }

  @override
  void reconcileGenerationCost({
    required LocalDataIdentity identity,
    required String generationId,
    required double exactCost,
    required bool isNewCostEvent,
    required ApiProviderType provider,
  }) {
    reservations.remove(generationId);
    if (isNewCostEvent && exactCost > 0) recordedCosts.add(exactCost);
    final observed = reconciliationObserved;
    if (observed != null && !observed.isCompleted) observed.complete();
  }

  @override
  int activeReservationCount({LocalDataIdentity? identity}) =>
      reservations.length;

  @override
  Future<bool> shouldBlockSending() async =>
      blockPaidTurns || (blockOnReservations && reservations.isNotEmpty);

  @override
  BudgetWarning? getBudgetWarning() => blockPaidTurns ? warning : null;
}

class _InterceptingCostEventRepository extends CostEventRepository {
  _InterceptingCostEventRepository(
    super.db,
    super.syncQueueManager, {
    required this.beforeRecord,
    this.committedChanges,
  });

  final Future<void> Function() beforeRecord;
  final Stream<void>? committedChanges;

  @override
  Stream<void> watchCommittedChanges({bool emitInitial = true}) =>
      committedChanges ?? super.watchCommittedChanges(emitInitial: emitInitial);

  @override
  Future<int> recordCostEvent({
    required String apiKeyHash,
    required String modelId,
    required double cost,
    double? searchCost,
    String? conversationSyncId,
    int? conversationLocalId,
    String? messageSyncId,
    int? promptTokens,
    int? completionTokens,
    String? generationId,
    String? syncId,
    DateTime? createdAt,
  }) async {
    await beforeRecord();
    return super.recordCostEvent(
      apiKeyHash: apiKeyHash,
      modelId: modelId,
      cost: cost,
      searchCost: searchCost,
      conversationSyncId: conversationSyncId,
      conversationLocalId: conversationLocalId,
      messageSyncId: messageSyncId,
      promptTokens: promptTokens,
      completionTokens: completionTokens,
      generationId: generationId,
      syncId: syncId,
      createdAt: createdAt,
    );
  }
}

class _InterceptingMessageRepository extends MessageRepositoryImpl {
  _InterceptingMessageRepository(
    super.db,
    super.syncQueueManager, {
    required this.beforeGetMessages,
    required this.beforeUpdateContent,
    required this.beforeCompleteStreamingMessage,
    required this.onDeleteMessage,
  });

  final Future<void> Function() beforeGetMessages;
  final Future<void> Function() beforeUpdateContent;
  final Future<void> Function(int id) beforeCompleteStreamingMessage;
  final void Function() onDeleteMessage;

  /// Write counters so cancellation tests can assert the terminal flush
  /// happens exactly once rather than once per competing path.
  int updateContentCallCount = 0;
  int completeStreamingMessageCallCount = 0;
  int updateStreamingContentCallCount = 0;
  int updateThinkingContentCallCount = 0;
  Future<void> Function()? beforeThinkingWrite;
  Future<void> Function(tables.MessageStatus)? beforeStatusWrite;
  int appendStreamingContentCallCount = 0;
  int appendedBytes = 0;
  int fullContentBytes = 0;

  @override
  Future<bool> completeStreamingMessage(int id, String content) async {
    completeStreamingMessageCallCount++;
    await beforeCompleteStreamingMessage(id);
    return super.completeStreamingMessage(id, content);
  }

  @override
  Future<bool> updateStreamingContent(int id, String content) async {
    updateStreamingContentCallCount++;
    fullContentBytes += utf8.encode(content).length;
    await beforeUpdateContent();
    return super.updateStreamingContent(id, content);
  }

  @override
  Future<StreamingContentAppendResult> appendStreamingContent(
    int id,
    String suffix,
    int expectedBytes,
  ) async {
    appendStreamingContentCallCount++;
    appendedBytes += utf8.encode(suffix).length;
    await beforeUpdateContent();
    return super.appendStreamingContent(id, suffix, expectedBytes);
  }

  @override
  Future<bool> updateThinkingContent(int id, String thinkingContent) async {
    updateThinkingContentCallCount++;
    await beforeThinkingWrite?.call();
    return super.updateThinkingContent(id, thinkingContent);
  }

  @override
  Future<bool> updateStatus(int id, tables.MessageStatus status) async {
    await beforeStatusWrite?.call(status);
    return super.updateStatus(id, status);
  }

  @override
  Future<List<Message>> getMessages(int conversationId) async {
    await beforeGetMessages();
    return super.getMessages(conversationId);
  }

  @override
  Future<bool> updateContent(int id, String content) async {
    updateContentCallCount++;
    fullContentBytes += utf8.encode(content).length;
    await beforeUpdateContent();
    return super.updateContent(id, content);
  }

  @override
  Future<void> deleteMessage(int id) async {
    onDeleteMessage();
    await super.deleteMessage(id);
  }
}

class _InterceptingConversationRepository extends ConversationRepositoryImpl {
  _InterceptingConversationRepository(
    super.db,
    super.syncQueueManager,
    super.syncService, {
    required this.reader,
  });

  final Future<Conversation?> Function(int)? Function() reader;

  @override
  Future<Conversation?> getConversation(int id) {
    final override = reader();
    return override == null ? super.getConversation(id) : override(id);
  }
}

class _MockTitleGenerationService extends Mock
    implements TitleGenerationService {}

/// Tests for the agentic-tool-call orchestration loop in
/// [ChatStreamingService]. Uses the REAL service driven by a
/// [ProviderContainer], with [OpenRouterService] and
/// Provider services stubbed via mocktail and a real in-memory
/// Drift DB so that `Messages.toolCalls` persistence is exercised
/// end-to-end.
///
/// Companion to `streaming_session_test.dart` which exercises the
/// stateless [StreamingSession] data class.
Future<void> _awaitContent(
  StreamingSession session,
  bool Function(String) match,
) async {
  if (match(session.content)) return;
  await session.contentRevisions.firstWhere((_) => match(session.content));
}

void main() {
  const webSearchPricedModel = UnifiedModel(
    id: 'openai/gpt-4o',
    name: 'GPT-4o',
    provider: ApiProviderType.openRouter,
    webSearchPricing: 0.005,
  );
  const catalogFreeModel = UnifiedModel(
    id: 'meta-llama/llama-4-scout',
    name: 'Catalog free',
    provider: ApiProviderType.openRouter,
    promptPricing: 0,
    completionPricing: 0,
  );
  const catalogPricedModel = UnifiedModel(
    id: 'openai/gpt-4.1-mini',
    name: 'GPT-4.1 mini catalog price',
    provider: ApiProviderType.openRouter,
    promptPricing: 0.0000004,
    completionPricing: 0.0000016,
  );
  const catalogModels = [
    webSearchPricedModel,
    catalogFreeModel,
    catalogPricedModel,
    UnifiedModel(
      id: 'google/gemini-2.0-flash',
      name: 'Gemini catalog price',
      provider: ApiProviderType.openRouter,
      promptPricing: 0.001,
      completionPricing: 0.002,
    ),
  ];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    registerTestFallbackValues();
    registerFallbackValue(const ChatMessage(role: 'user', content: ''));
    registerFallbackValue(<ChatMessage>[]);
    registerFallbackValue(const OpenAIChatMessage(role: 'user', content: ''));
    registerFallbackValue(<OpenAIChatMessage>[]);
    registerFallbackValue(const ToolCall(id: '', name: '', arguments: {}));
  });

  late AppDatabase db;
  AppDatabase? incomingDb;
  late Future<void> Function(Duration) costPollDelay;
  late MockOpenRouterService mockOpenRouter;
  late MockOpenAIService mockOpenAI;
  late MockGeminiService mockGemini;
  late MockSecureStorageService mockSecureStorage;
  late MockSyncQueueManager mockSyncQueueManager;
  late _MockTitleGenerationService mockTitleGeneration;
  late ProviderContainer container;
  late ProviderContainer Function(List<String>? partitionHookEvents)
  createContainer;
  late List<double> recordedBudgetCosts;
  late Future<void> Function()? beforeCostEventRecord;
  late Future<void> Function() beforeMessageContentUpdate;
  late Future<void> Function(int id) beforeMessageTerminalCommit;
  late Future<void> Function() beforeMessageRead;
  Future<Conversation?> Function(int)? conversationReader;
  late int deleteMessageCallCount;
  late bool testZdrEnabled;
  late bool testIsFreeTier;
  late bool testRealBudget;
  late bool disableBudgetRecovery;
  Stream<void>? budgetCommitChanges;
  late ChatStreamingService service;
  late _MockGeneratedImages generatedImages;

  setUp(() {
    // Build a minimal override list: the helper createTestOverrides()
    // installs MockChatStreamingService, which clashes with the REAL
    // service we want to exercise. Riverpod rejects duplicate
    // overrides on a single container, so we build our own.
    db = AppDatabase.forTesting(NativeDatabase.memory());
    incomingDb = null;
    costPollDelay = (_) async {};
    beforeCostEventRecord = null;
    beforeMessageContentUpdate = () async {};
    beforeMessageTerminalCommit = (_) async {};
    beforeMessageRead = () async {};
    conversationReader = null;
    deleteMessageCallCount = 0;
    recordedBudgetCosts = [];
    testZdrEnabled = false;
    testIsFreeTier = false;
    testRealBudget = false;
    disableBudgetRecovery = false;
    budgetCommitChanges = null;

    generatedImages = _MockGeneratedImages();
    mockOpenRouter = MockOpenRouterService();
    when(() => mockOpenRouter.isFreeTier).thenAnswer((_) => testIsFreeTier);
    mockOpenAI = MockOpenAIService();
    mockGemini = MockGeminiService();
    mockTitleGeneration = _MockTitleGenerationService();
    when(() => mockOpenRouter.getBalance()).thenAnswer(
      (_) async => const OpenRouterBalance(
        usage: 0,
        usageDaily: 0,
        usageWeekly: 0,
        usageMonthly: 0,
        isFreeTier: false,
      ),
    );

    mockSecureStorage = MockSecureStorageService();
    when(
      () => mockSecureStorage.getApiKey(ApiProvider.openRouter),
    ).thenAnswer((_) async => 'test-key');
    when(
      () => mockSecureStorage.getApiKey(any()),
    ).thenAnswer((_) async => 'test-key');
    when(
      () => mockSecureStorage.hasApiKey(any()),
    ).thenAnswer((_) async => true);

    final mockSyncAuth = MockSyncAuthService();
    final mockSyncService = MockSyncService();
    mockSyncQueueManager = MockSyncQueueManager();
    when(() => mockSyncAuth.dispose()).thenAnswer((_) async {});
    when(
      () => mockSyncAuth.authStateStream,
    ).thenAnswer((_) => Stream.value(SyncAuthState.unauthenticated));
    when(() => mockSyncAuth.isAuthenticated).thenReturn(false);
    when(
      () => mockSyncService.syncLastReadAt(any(), readAt: any(named: 'readAt')),
    ).thenAnswer((_) async {});
    when(() => mockSyncService.dispose()).thenReturn(null);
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
      () => mockSyncQueueManager.enqueueMessage(
        messageId: any(named: 'messageId'),
        syncId: any(named: 'syncId'),
        operation: any(named: 'operation'),
      ),
    ).thenAnswer((_) async => 1);
    when(
      () => mockSyncQueueManager.enqueueCostEvent(
        costEventId: any(named: 'costEventId'),
        syncId: any(named: 'syncId'),
      ),
    ).thenAnswer((_) async => 1);
    when(
      () => mockSyncQueueManager.prepareDeleteForEntity(
        entityType: any(named: 'entityType'),
        entityId: any(named: 'entityId'),
        localSyncId: any(named: 'localSyncId'),
        holdUnidentifiedDelete: any(named: 'holdUnidentifiedDelete'),
      ),
    ).thenAnswer((_) async => (hardDelete: true, syncId: null));

    AppDatabase activeDatabase(Ref ref) {
      final identity = ref.watch(localDataIdentityProvider);
      return identity.isGuest ? db : (incomingDb ?? db);
    }

    createContainer = (partitionHookEvents) => ProviderContainer(
      overrides: [
        if (partitionHookEvents != null) ...[
          localDataIdentityPersistenceProvider.overrideWithValue(
            MemoryIdentityPersistence(),
          ),
          localDataPartitionHooksProvider.overrideWith(
            (ref) =>
                RecordingPartitionHooks(ref, observe: partitionHookEvents.add),
          ),
          agentBrowserIdentityDepartureErasureProvider.overrideWithValue(
            (_, _, _) async {},
          ),
        ],
        databaseProvider.overrideWith(activeDatabase),
        secureStorageProvider.overrideWithValue(mockSecureStorage),
        // Sync — no-op mocks so the conversation repository (used by
        // retryMessage) never touches Supabase in tests.
        syncAuthProvider.overrideWithValue(mockSyncAuth),
        syncServiceProvider.overrideWithValue(mockSyncService),
        syncQueueManagerProvider.overrideWithValue(mockSyncQueueManager),
        conversationRepositoryProvider.overrideWith(
          (ref) => _InterceptingConversationRepository(
            ref.watch(databaseProvider),
            mockSyncQueueManager,
            mockSyncService,
            reader: () => conversationReader,
          ),
        ),
        messageRepositoryProvider.overrideWith(
          (ref) => _InterceptingMessageRepository(
            ref.watch(databaseProvider),
            mockSyncQueueManager,
            beforeGetMessages: () => beforeMessageRead(),
            beforeUpdateContent: () => beforeMessageContentUpdate(),
            beforeCompleteStreamingMessage: (id) =>
                beforeMessageTerminalCommit(id),
            onDeleteMessage: () => deleteMessageCallCount++,
          ),
        ),
        // Mocked OpenRouter service supplies canned StreamingChunk
        // sequences for each test case.
        asyncOpenRouterServiceProvider.overrideWith(
          (_) async => mockOpenRouter,
        ),
        asyncOpenAIServiceProvider.overrideWith((_) async => mockOpenAI),
        asyncGeminiServiceProvider.overrideWith((_) async => mockGemini),
        chatStreamingServiceProvider.overrideWith((ref) {
          final streamingService = ChatStreamingService(
            ref,
            costPollDelay: (delay) => costPollDelay(delay),
          );
          ref.onDispose(streamingService.dispose);
          return streamingService;
        }),
        generatedImageAttachmentServiceProvider.overrideWithValue(
          generatedImages,
        ),
        titleGenerationServiceProvider.overrideWithValue(mockTitleGeneration),
        costEventRepositoryProvider.overrideWith(
          (ref) => _InterceptingCostEventRepository(
            ref.watch(databaseProvider),
            mockSyncQueueManager,
            beforeRecord: () async {
              final hook = beforeCostEventRecord;
              if (hook != null) await hook();
            },
            committedChanges: budgetCommitChanges,
          ),
        ),
        modelsProvider.overrideWithValue(catalogModels),
        allModelsProvider.overrideWithValue(catalogModels),
        if (disableBudgetRecovery)
          networkStatusProvider.overrideWithValue(NetworkStatus.offline),
        budgetProvider.overrideWith(
          () => testRealBudget
              ? BudgetNotifier()
              : _RecordingBudgetNotifier(recordedBudgetCosts),
        ),
        isFreeTierModeProvider.overrideWith((_) async => testIsFreeTier),
        freeTierStatusProvider.overrideWith((_) async => FreeTierStatus.zero()),
        // Privacy: ZDR off so we don't trigger ZDR model fetch.
        zdrEnabledProvider.overrideWith((_) => testZdrEnabled),
      ],
    );
    container = createContainer(null);
    service = container.read(chatStreamingServiceProvider);
  });

  tearDown(() async {
    // Drain any pending listener work (the post-completion DB writes
    // in chat_streaming_service.dart run async-after-status-completed,
    // so the test's `firstWhere` can return while writes are still
    // pending). Without this delay, the tearDown would close the DB
    // beneath in-flight writes and the NEXT test would see the
    // resulting "Can't re-open a database after closing it" error
    // bubble up through Drift's connection lock.
    await Future<void>.delayed(const Duration(milliseconds: 50));
    container.dispose();
    await db.close();
    await incomingDb?.close();
  });

  test('refuses a request made too large by prompt and tool schemas', () async {
    const smallModel = UnifiedModel(
      id: 'small',
      name: 'Small',
      provider: ApiProviderType.openRouter,
      contextLength: 8000,
    );
    await expectLater(
      service.startStreaming(
        conversationId: 1,
        assistantMessageId: 1,
        model: smallModel,
        messages: [
          ChatMessage(role: 'system', content: 's' * 12000),
          const ChatMessage(role: 'user', content: 'Hello'),
        ],
        userMessage: 'Hello',
        tools: [
          {'description': 't' * 12000},
        ],
      ),
      throwsA(
        isA<ChatHistoryAttachmentException>().having(
          (error) => error.reason,
          'reason',
          ChatHistoryAttachmentFailure.contextTooLarge,
        ),
      ),
    );
    verifyNever(
      () => mockOpenRouter.streamMessage(
        requestIsCurrent: any(named: 'requestIsCurrent'),
        transferPurpose: AiTransferPurpose.chat,
        transferOperation: any(named: 'transferOperation'),
        modelId: any(named: 'modelId'),
        messages: any(named: 'messages'),
        temperature: any(named: 'temperature'),
        maxTokens: any(named: 'maxTokens'),
        reasoningEffort: any(named: 'reasoningEffort'),
        topP: any(named: 'topP'),
        topK: any(named: 'topK'),
        minP: any(named: 'minP'),
        topA: any(named: 'topA'),
        frequencyPenalty: any(named: 'frequencyPenalty'),
        presencePenalty: any(named: 'presencePenalty'),
        repetitionPenalty: any(named: 'repetitionPenalty'),
        seed: any(named: 'seed'),
        stopSequences: any(named: 'stopSequences'),
        supportsImageGeneration: any(named: 'supportsImageGeneration'),
        zdrEnabled: any(named: 'zdrEnabled'),
        webSearchEnabled: any(named: 'webSearchEnabled'),
        webSearchSettings: any(named: 'webSearchSettings'),
        tools: any(named: 'tools'),
        cancelToken: any(named: 'cancelToken'),
      ),
    );
  });

  /// Convenience: drive [ChatStreamingService.startStreaming] and
  /// wait until the underlying [StreamingSession] reports done.
  /// Returns the final session (or null if the orchestration
  /// returned null before any session was created).
  Future<StreamingSession?> runStreamAndWait({
    required int conversationId,
    required int assistantMessageId,
    required List<ChatMessage> messages,
    String userMessage = 'hello',
    UnifiedModel model = testModelGpt4o,
    List<Map<String, dynamic>>? tools,
    int maxToolIterations = 5,
  }) async {
    final session = await service.startStreaming(
      conversationId: conversationId,
      assistantMessageId: assistantMessageId,
      model: model,
      messages: messages,
      userMessage: userMessage,
      tools: tools,
      maxToolIterations: maxToolIterations,
    );
    if (session == null) return null;

    // Wait until streaming completes / fails / cancels. The status
    // stream is broadcast, so listening late is fine for the
    // happy-path case where completion is racing; we still tap the
    // current isComplete/isCancelled/error before subscribing.
    if (!session.isComplete && !session.isCancelled && session.error == null) {
      await session.statusStream.firstWhere(
        (s) =>
            s == StreamingStatus.completed ||
            s == StreamingStatus.failed ||
            s == StreamingStatus.cancelled,
      );
    }
    // Yield once more so any in-flight DB writes from onDone settle.
    await Future<void>.delayed(Duration.zero);
    return session;
  }

  void stubOpenRouterStream(Stream<StreamingChunk> stream) {
    when(
      () => mockOpenRouter.streamMessage(
        requestIsCurrent: any(named: 'requestIsCurrent'),
        transferPurpose: AiTransferPurpose.chat,
        transferOperation: any(named: 'transferOperation'),
        modelId: any(named: 'modelId'),
        messages: any(named: 'messages'),
        temperature: any(named: 'temperature'),
        maxTokens: any(named: 'maxTokens'),
        reasoningEffort: any(named: 'reasoningEffort'),
        topP: any(named: 'topP'),
        topK: any(named: 'topK'),
        minP: any(named: 'minP'),
        topA: any(named: 'topA'),
        frequencyPenalty: any(named: 'frequencyPenalty'),
        presencePenalty: any(named: 'presencePenalty'),
        repetitionPenalty: any(named: 'repetitionPenalty'),
        seed: any(named: 'seed'),
        stopSequences: any(named: 'stopSequences'),
        supportsImageGeneration: any(named: 'supportsImageGeneration'),
        zdrEnabled: any(named: 'zdrEnabled'),
        webSearchEnabled: any(named: 'webSearchEnabled'),
        webSearchSettings: any(named: 'webSearchSettings'),
        tools: any(named: 'tools'),
        cancelToken: any(named: 'cancelToken'),
      ),
    ).thenAnswer((_) => stream);
  }

  /// Every `cancelToken` the session handed to the provider, oldest first.
  /// A tool loop issues one request per iteration and mints a fresh token
  /// for each, so the last entry is the request that was in flight.
  List<CancelToken?> capturedCancelTokens() {
    return verify(
      () => mockOpenRouter.streamMessage(
        requestIsCurrent: any(named: 'requestIsCurrent'),
        transferPurpose: AiTransferPurpose.chat,
        transferOperation: any(named: 'transferOperation'),
        modelId: any(named: 'modelId'),
        messages: any(named: 'messages'),
        temperature: any(named: 'temperature'),
        maxTokens: any(named: 'maxTokens'),
        reasoningEffort: any(named: 'reasoningEffort'),
        topP: any(named: 'topP'),
        topK: any(named: 'topK'),
        minP: any(named: 'minP'),
        topA: any(named: 'topA'),
        frequencyPenalty: any(named: 'frequencyPenalty'),
        presencePenalty: any(named: 'presencePenalty'),
        repetitionPenalty: any(named: 'repetitionPenalty'),
        seed: any(named: 'seed'),
        stopSequences: any(named: 'stopSequences'),
        supportsImageGeneration: any(named: 'supportsImageGeneration'),
        zdrEnabled: any(named: 'zdrEnabled'),
        webSearchEnabled: any(named: 'webSearchEnabled'),
        webSearchSettings: any(named: 'webSearchSettings'),
        tools: any(named: 'tools'),
        cancelToken: captureAny(named: 'cancelToken'),
      ),
    ).captured.cast<CancelToken?>();
  }

  /// Reads the cost ledger until [done] holds or [attempts] run out.
  Future<List<CostEvent>> costEventsWhen(
    bool Function(List<CostEvent>) done, {
    int attempts = 50,
  }) async {
    var events = <CostEvent>[];
    for (var i = 0; i < attempts; i++) {
      events = await db.select(db.costEvents).get();
      if (done(events)) break;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    return events;
  }

  void stubSingleGenerationStream(String generationId) {
    stubOpenRouterStream(
      Stream<StreamingChunk>.value(
        StreamingChunk(
          content: 'done',
          generationId: generationId,
          finishReason: 'stop',
        ),
      ),
    );
  }

  test('free chat hold allows the next send before lookup settles', () async {
    when(
      () => mockSecureStorage.localDataIdentity,
    ).thenReturn(const LocalDataIdentity.guest());
    final journal = <String, String>{};
    when(
      () => mockSecureStorage.read(any()),
    ).thenAnswer((call) async => journal[call.positionalArguments[0]]);
    when(() => mockSecureStorage.write(any(), any())).thenAnswer((call) async {
      journal[call.positionalArguments[0] as String] =
          call.positionalArguments[1] as String;
    });
    when(() => mockOpenRouter.isFreeTier).thenReturn(false);
    testRealBudget = true;
    final budget = container.read(budgetProvider.notifier);
    await budget.updateSettings(
      const BudgetSettings(dailyLimit: 1, blockOnExceed: true),
    );
    final lookup = Completer<GenerationInfo?>();
    when(
      () => mockOpenRouter.getGenerationInfo('gen-free-next'),
    ).thenAnswer((_) => lookup.future);
    stubOpenRouterStream(
      Stream.value(
        const StreamingChunk(
          content: 'free answer',
          generationId: 'gen-free-next',
          usage: TokenUsage(
            promptTokens: 12,
            completionTokens: 3,
            totalTokens: 15,
            cost: 0,
          ),
          finishReason: 'stop',
        ),
      ),
    );
    final conv = await insertTestConversation(db);
    final asst = await insertTestMessage(
      db,
      conversationId: conv.id,
      content: '',
      role: tables.MessageRole.assistant,
      status: tables.MessageStatus.streaming,
    );
    await runStreamAndWait(
      conversationId: conv.id,
      assistantMessageId: asst.id,
      model: catalogFreeModel,
      messages: const [ChatMessage(role: 'user', content: 'hello')],
    );
    try {
      final hold = container
          .read(costReservationLedgerProvider)
          .reservation(const LocalDataIdentity.guest(), 'gen-free-next');
      expect(hold, isNotNull);
      expect(hold!.amount, 0.0);
      final next = await budget.reserveGenerationAdmission(
        identity: const LocalDataIdentity.guest(),
        provider: ApiProviderType.openRouter,
        modelId: catalogFreeModel.id,
      );
      expect(next, isNotNull);
      next!.release();
      expect(await db.select(db.costEvents).get(), isEmpty);
    } finally {
      lookup.complete(
        GenerationInfo(
          id: 'gen-free-next',
          model: catalogFreeModel.id,
          totalCost: 0,
        ),
      );
      await costEventsWhen((events) => events.isNotEmpty);
    }
    expect(await db.select(db.costEvents).get(), hasLength(1));
  });

  test('priced empty chat retry starts before cost lookup resolves', () async {
    final lookup = Completer<GenerationInfo?>();
    final retryIssued = Completer<void>();
    var requests = 0;
    // The same cold stream is subscribed once for each provider request.
    stubOpenRouterStream(
      Stream<StreamingChunk>.multi((sink) {
        requests++;
        if (requests == 1) {
          sink.add(
            const StreamingChunk(
              generationId: 'gen-priced-empty',
              usage: TokenUsage(
                promptTokens: 12,
                completionTokens: 3,
                totalTokens: 15,
                cost: 0.01,
              ),
              finishReason: 'stop',
            ),
          );
        } else {
          retryIssued.complete();
          sink.add(
            const StreamingChunk(content: 'retry answer', finishReason: 'stop'),
          );
        }
        sink.close();
      }),
    );
    when(
      () => mockOpenRouter.getGenerationInfo('gen-priced-empty'),
    ).thenAnswer((_) => lookup.future);
    when(
      () => mockSecureStorage.localDataIdentity,
    ).thenReturn(const LocalDataIdentity.guest());
    final journal = <String, String>{};
    when(
      () => mockSecureStorage.read(any()),
    ).thenAnswer((call) async => journal[call.positionalArguments[0]]);
    when(() => mockSecureStorage.write(any(), any())).thenAnswer((call) async {
      journal[call.positionalArguments[0] as String] =
          call.positionalArguments[1] as String;
    });
    when(() => mockOpenRouter.isFreeTier).thenReturn(false);
    testRealBudget = true;
    final budget = container.read(budgetProvider.notifier);
    await budget.updateSettings(
      const BudgetSettings(dailyLimit: 1, blockOnExceed: true),
    );
    final conv = await insertTestConversation(db);
    final asst = await insertTestMessage(
      db,
      conversationId: conv.id,
      content: '',
      role: tables.MessageRole.assistant,
      status: tables.MessageStatus.streaming,
    );
    final session = (await service.startStreaming(
      conversationId: conv.id,
      assistantMessageId: asst.id,
      model: testModelGpt4o,
      messages: const [ChatMessage(role: 'user', content: 'hello')],
      userMessage: 'hello',
      tools: const [],
    ))!;
    try {
      await retryIssued.future.timeout(const Duration(milliseconds: 500));
      expect(lookup.isCompleted, isFalse);
      expect(await db.select(db.costEvents).get(), isEmpty);
    } finally {
      lookup.complete(
        GenerationInfo(
          id: 'gen-priced-empty',
          model: testModelGpt4o.id,
          totalCost: 0.01,
        ),
      );
      if (!session.isComplete) {
        await session.statusStream
            .firstWhere((status) => status == StreamingStatus.completed)
            .timeout(const Duration(seconds: 3));
      }
      await costEventsWhen((events) => events.isNotEmpty);
    }
    expect(requests, 2);
    final events = await db.select(db.costEvents).get();
    expect(events, hasLength(1));
    expect(events.single.cost, 0.01);
    expect(budget.dailySpend, 0.01);
    final message = await container
        .read(messageRepositoryProvider)
        .getMessage(session.assistantMessageId);
    expect(message!.cost, 0.01);
  });

  for (final (label, priced, refusalStatus, failPlanWrite) in [
    (
      'a priced empty retry refusal still persists its earlier hold',
      true,
      402,
      false,
    ),
    (
      'Stop settles a priced empty retry refusal after its plan write fails',
      true,
      402,
      true,
    ),
    (
      'a settled empty retry refusal aggregates without another write',
      false,
      402,
      false,
    ),
    (
      'a malformed empty retry refusal retains its dispatched hold',
      false,
      503,
      false,
    ),
  ]) {
    test(label, () async {
      const identity = LocalDataIdentity.guest();
      const journalKey = CostReservationJournal.storageName;
      const generationId = 'gen-priced-empty';
      final catalogEstimate = priced && refusalStatus == 402;
      final model = catalogEstimate ? catalogPricedModel : testModelGpt4o;
      final generation = GenerationInfo(
        id: generationId,
        model: model.id,
        totalCost: 0.01,
      );
      const wait = Duration(seconds: 10);
      final lookup = Completer<GenerationInfo?>();
      final lookupRequested = Completer<void>();
      final retryIssued = Completer<void>();
      final retryReply = Completer<void>();
      final terminalDebt = Completer<void>();
      final costRecorded = Completer<void>();
      final committedChanges = StreamController<void>.broadcast();
      addTearDown(committedChanges.close);
      final lines = <String>[];
      var pointerWrites = 0;
      var watchWrites = false;
      var releaseConfirmed = false;
      late String retryAdmissionId;
      final error = switch (refusalStatus) {
        402 => await parseOpenRouterRefusal(
          ResponseBody.fromString(
            '{"error":{"code":402,"message":"Insufficient credits"}}',
            402,
          ),
        ),
        503 => await parseOpenRouterRefusal(
          ResponseBody.fromString('<html>busy</html>', 503),
        ),
        _ => null,
      };
      if (!priced) lookup.complete(generation);
      AppLogger.instance.installSessionSink((line) {
        lines.add(line);
        if (line.contains('event=chat.stream_status.failed') &&
            line.contains('name=dispatch_terminal_callback') &&
            !terminalDebt.isCompleted) {
          terminalDebt.complete();
        }
        if (line.contains('event=chat.budget_cost_record.ok') &&
            !costRecorded.isCompleted) {
          costRecorded.complete();
        }
      });
      addTearDown(AppLogger.instance.clearSessionSink);
      var requests = 0;
      // The same cold stream is subscribed once for each provider request.
      Stream<StreamingChunk> replies() async* {
        requests++;
        if (requests == 1) {
          yield StreamingChunk(
            generationId: generationId,
            usage: priced
                ? TokenUsage(
                    promptTokens: 12,
                    completionTokens: 3,
                    totalTokens: 15,
                    cost: catalogEstimate ? null : 0.01,
                  )
                : null,
            finishReason: 'stop',
          );
        } else {
          retryIssued.complete();
          await retryReply.future;
          if (error != null) throw error;
          yield const StreamingChunk(
            content: 'retry answer',
            finishReason: 'stop',
          );
        }
      }

      stubOpenRouterStream(
        Stream.multi((sink) {
          final subscription = replies().listen(
            sink.add,
            onError: sink.addError,
            onDone: sink.close,
          );
          sink.onCancel = subscription.cancel;
        }),
      );
      when(() => mockOpenRouter.getGenerationInfo(generationId)).thenAnswer((
        _,
      ) {
        if (!lookupRequested.isCompleted) lookupRequested.complete();
        return lookup.future;
      });
      when(() => mockSecureStorage.localDataIdentity).thenReturn(identity);
      final journal = <String, String>{};
      when(() => mockSecureStorage.read(any())).thenAnswer((call) async {
        final key = call.positionalArguments[0] as String;
        final value = journal[key];
        if (watchWrites &&
            key == journalKey &&
            pointerWrites == 1 &&
            refusalStatus == 402) {
          final records =
              jsonDecode(journal['$journalKey.$value']!)['records'] as List;
          releaseConfirmed = !records.any(
            (row) => row['operationId'] == retryAdmissionId,
          );
        }
        return value;
      });
      when(() => mockSecureStorage.write(any(), any())).thenAnswer((
        call,
      ) async {
        final key = call.positionalArguments[0] as String;
        if (watchWrites && key == journalKey) {
          pointerWrites++;
          if (!priced && releaseConfirmed) {
            throw StateError('extra terminal reservation write');
          }
          if (failPlanWrite && pointerWrites == 2) {
            throw StateError('priced plan pointer write failed');
          }
        }
        journal[key] = call.positionalArguments[1] as String;
      });
      when(() => mockOpenRouter.isFreeTier).thenReturn(false);
      testRealBudget = true;
      disableBudgetRecovery = true;
      budgetCommitChanges = committedChanges.stream;
      container.dispose();
      container = createContainer(null);
      service = container.read(chatStreamingServiceProvider);
      final budget = container.read(budgetProvider.notifier);
      final ledger = container.read(costReservationLedgerProvider);
      await budget.updateSettings(
        const BudgetSettings(dailyLimit: 1, blockOnExceed: true),
      );
      final conv = await insertTestConversation(db);
      final asst = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: '',
        role: tables.MessageRole.assistant,
        status: tables.MessageStatus.streaming,
      );
      final session = (await service.startStreaming(
        conversationId: conv.id,
        assistantMessageId: asst.id,
        model: model,
        messages: const [ChatMessage(role: 'user', content: 'hello')],
        userMessage: 'hello',
        tools: const [],
      ))!;
      final statuses = <StreamingStatus>[];
      final retired = session.statusStream.forEach(statuses.add);
      Future<void>? stopping;
      try {
        await retryIssued.future.timeout(wait);
        retryAdmissionId = ledger
            .entries(identity)
            .singleWhere((row) => row.generationId == row.operationId)
            .generationId;
        final earlierEvents = await db.select(db.costEvents).get();
        if (priced) {
          expect(lookupRequested.isCompleted, isFalse);
          expect(earlierEvents, isEmpty);
          expect(
            ledger.reservation(identity, generationId)?.isUnpriced,
            isFalse,
          );
        } else {
          expect(earlierEvents.single.generationId, generationId);
        }
        watchWrites = true;
        retryReply.complete();
        if (failPlanWrite) {
          await terminalDebt.future.timeout(wait);
          expect(releaseConfirmed, isTrue);
          expect(
            session.confirmedOpenRouterRefusalAdmissionId,
            retryAdmissionId,
          );
          expect(ledger.journalReady(identity), isFalse);
          expect(lookupRequested.isCompleted, isFalse);
          expect(pointerWrites, 2);

          stopping = service.cancelSession(conv.id);
          await Future.any([lookupRequested.future, stopping]).timeout(wait);
          expect(lookupRequested.isCompleted, isTrue);
          expect(pointerWrites, 3);
          final persistedPlan = await CostReservationJournal(
            mockSecureStorage,
            identity,
          ).read();
          expect(persistedPlan.single.generationId, generationId);
          expect(persistedPlan.single.amount, greaterThan(0));
        } else if (catalogEstimate) {
          await lookupRequested.future.timeout(wait);
          expect(pointerWrites, 2);
        }
      } finally {
        if (!retryReply.isCompleted) retryReply.complete();
        if (!lookup.isCompleted) lookup.complete(generation);
      }
      await stopping?.timeout(wait);
      if (failPlanWrite) expect(ledger.journalReady(identity), isTrue);
      await Future.any([terminalDebt.future, retired]).timeout(wait);
      try {
        await costRecorded.future.timeout(wait);
        expect(requests, 2);
        final events = await db.select(db.costEvents).get();
        expect(events, hasLength(1));
        expect(events.single.generationId, generationId);
        expect(events.single.cost, 0.01);
        final message = await container
            .read(messageRepositoryProvider)
            .getMessage(session.assistantMessageId);
        final held = ledger.reservation(identity, retryAdmissionId);
        final persisted = await CostReservationJournal(
          mockSecureStorage,
          identity,
        ).read();
        if (refusalStatus == 503) {
          expect(held?.dispatched, isTrue);
          expect(held?.isUnpriced, isTrue);
          expect(persisted.single.operationId, retryAdmissionId);
        } else if (refusalStatus == 402) {
          expect(releaseConfirmed, isTrue);
          expect(held, isNull);
          expect(
            persisted.where((row) => row.operationId == retryAdmissionId),
            isEmpty,
          );
          if (!priced) {
            expect(
              (
                pointerWrites,
                terminalDebt.isCompleted,
                message?.cost,
                service.getSession(conv.id) != null,
              ),
              (1, false, 0.01, false),
            );
          }
        }
        expect(lines, contains(contains('event=chat.api_request.failed')));
        expect(
          statuses,
          contains(
            failPlanWrite ? StreamingStatus.cancelled : StreamingStatus.failed,
          ),
        );
        expect(service.getSession(conv.id), isNull);
        if (failPlanWrite) {
          expect(message, isNull);
        } else {
          expect(message!.cost, 0.01);
        }
        // Reconcile the real committed ledger after the pointer-write window.
        watchWrites = false;
        final budgetObserved = Completer<void>();
        final subscription = container.listen(budgetProvider, (_, _) {
          if (budget.dailySpend == 0.01 && !budgetObserved.isCompleted) {
            budgetObserved.complete();
          }
        });
        try {
          committedChanges.add(null);
          await budgetObserved.future.timeout(wait);
          expect(budget.dailySpend, 0.01);
        } finally {
          subscription.close();
        }
      } finally {
        if (terminalDebt.isCompleted && !failPlanWrite) {
          watchWrites = false;
          await service.cancelSession(conv.id);
        }
      }
    });
  }

  group('title generation ordering', () {
    test('Hermes skips AI and fallback title generation', () async {
      final conversation = await insertTestConversation(db, title: 'New Chat');
      await (db.update(
        db.conversations,
      )..where((row) => row.id.equals(conversation.id))).write(
        const ConversationsCompanion(
          kind: drift.Value(tables.ConversationKind.hermesRelay),
        ),
      );

      await service.triggerTitleGeneration(
        conversationId: conversation.id,
        userMessage: 'must stay local',
      );
      await service.triggerFallbackTitle(
        conversationId: conversation.id,
        userMessage: 'must stay local',
      );

      verifyNever(
        () => mockTitleGeneration.generateTitleAndEmoji(
          any(),
          transferOperation: any(named: 'transferOperation'),
          parentAdmission: any(named: 'parentAdmission'),
          privacyPolicy: any(named: 'privacyPolicy'),
          requestIsCurrent: any(named: 'requestIsCurrent'),
          cancellationSignal: any(named: 'cancellationSignal'),
        ),
      );
      final unchanged = await db.managers.conversations
          .filter((row) => row.id.equals(conversation.id))
          .getSingle();
      expect(unchanged.title, 'New Chat');
    });

    test(
      'free-tier title waits for completion and runs exactly once',
      () async {
        final conversation = await insertTestConversation(
          db,
          title: 'New Chat',
        );
        when(
          () => mockTitleGeneration.generateTitleAndEmoji(
            'first message',
            transferOperation: any(named: 'transferOperation'),
            parentAdmission: any(named: 'parentAdmission'),
            privacyPolicy: any(named: 'privacyPolicy'),
            requestIsCurrent: any(named: 'requestIsCurrent'),
            cancellationSignal: any(named: 'cancellationSignal'),
          ),
        ).thenAnswer(
          (_) async => const TitleGenerationResult(
            title: 'Generated title',
            emoji: 'phosphor:chat@navy',
          ),
        );
        final session = StreamingSession(
          conversationId: conversation.id,
          assistantMessageId: 1,
          model: testModelGpt4o,
        );

        service.triggerTitleGenerationAfterStream(
          session: session,
          conversationId: conversation.id,
          userMessage: 'first message',
        );
        await Future<void>.delayed(Duration.zero);

        verifyNever(
          () => mockTitleGeneration.generateTitleAndEmoji(
            any(),
            transferOperation: any(named: 'transferOperation'),
            parentAdmission: any(named: 'parentAdmission'),
            privacyPolicy: any(named: 'privacyPolicy'),
            requestIsCurrent: any(named: 'requestIsCurrent'),
            cancellationSignal: any(named: 'cancellationSignal'),
          ),
        );

        session.isComplete = true;
        session.updateStatus(StreamingStatus.completed);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        session.updateStatus(StreamingStatus.completed);
        await Future<void>.delayed(const Duration(milliseconds: 20));

        verify(
          () => mockTitleGeneration.generateTitleAndEmoji(
            'first message',
            transferOperation: any(named: 'transferOperation'),
            parentAdmission: any(named: 'parentAdmission'),
            privacyPolicy: any(named: 'privacyPolicy'),
            requestIsCurrent: any(named: 'requestIsCurrent'),
            cancellationSignal: any(named: 'cancellationSignal'),
          ),
        ).called(1);
        final updated = await db.managers.conversations
            .filter((row) => row.id.equals(conversation.id))
            .getSingle();
        expect(updated.title, 'Generated title');
      },
    );

    test('keyed title generation remains triggered before streaming', () async {
      final conversation = await insertTestConversation(db, title: 'New Chat');
      final events = <String>[];
      when(
        () => mockTitleGeneration.generateTitleAndEmoji(
          'keyed message',
          transferOperation: any(named: 'transferOperation'),
          parentAdmission: any(named: 'parentAdmission'),
          privacyPolicy: any(named: 'privacyPolicy'),
          requestIsCurrent: any(named: 'requestIsCurrent'),
          cancellationSignal: any(named: 'cancellationSignal'),
        ),
      ).thenAnswer((invocation) async {
        final operation =
            invocation.namedArguments[#transferOperation]
                as AiTransferConsentOperation;
        final requestIsCurrent =
            invocation.namedArguments[#requestIsCurrent] as bool Function();
        expect(operation.isCurrentFor(const LocalDataIdentity.guest()), isTrue);
        expect(invocation.namedArguments[#parentAdmission], isNull);
        expect(invocation.namedArguments[#privacyPolicy], isNull);
        expect(requestIsCurrent(), isTrue);
        expect(
          invocation.namedArguments[#cancellationSignal],
          isA<Future<void>>(),
        );
        events.add('title');
        return const TitleGenerationResult(title: 'Keyed title');
      });

      await service.triggerTitleGeneration(
        conversationId: conversation.id,
        userMessage: 'keyed message',
      );
      events.add('stream');

      expect(events, ['title', 'stream']);
      verify(
        () => mockTitleGeneration.generateTitleAndEmoji(
          'keyed message',
          transferOperation: any(named: 'transferOperation'),
          parentAdmission: any(named: 'parentAdmission'),
          privacyPolicy: any(named: 'privacyPolicy'),
          requestIsCurrent: any(named: 'requestIsCurrent'),
          cancellationSignal: any(named: 'cancellationSignal'),
        ),
      ).called(1);
    });

    test(
      'direct title generation failure applies the local fallback',
      () async {
        final conversation = await insertTestConversation(
          db,
          title: 'New Chat',
        );
        when(
          () => mockTitleGeneration.generateTitleAndEmoji(
            'Fallback title',
            transferOperation: any(named: 'transferOperation'),
            parentAdmission: any(named: 'parentAdmission'),
            privacyPolicy: any(named: 'privacyPolicy'),
            requestIsCurrent: any(named: 'requestIsCurrent'),
            cancellationSignal: any(named: 'cancellationSignal'),
          ),
        ).thenAnswer((_) async => null);

        await service.triggerTitleGeneration(
          conversationId: conversation.id,
          userMessage: 'Fallback title',
        );

        final updated = await db.managers.conversations
            .filter((row) => row.id.equals(conversation.id))
            .getSingle();
        expect(updated.title, 'Fallback title');
        expect(updated.emoji, isNull);
      },
    );

    test(
      'failed free-tier stream uses fallback without title request',
      () async {
        final conversation = await insertTestConversation(
          db,
          title: 'New Chat',
        );
        final session = StreamingSession(
          conversationId: conversation.id,
          assistantMessageId: 1,
          model: testModelGpt4o,
        );

        service.triggerTitleGenerationAfterStream(
          session: session,
          conversationId: conversation.id,
          userMessage: 'Local fallback title',
        );
        session.error = 'request failed';
        session.isComplete = true;
        session.updateStatus(StreamingStatus.failed);
        await Future<void>.delayed(const Duration(milliseconds: 20));

        verifyNever(
          () => mockTitleGeneration.generateTitleAndEmoji(
            any(),
            transferOperation: any(named: 'transferOperation'),
            parentAdmission: any(named: 'parentAdmission'),
            privacyPolicy: any(named: 'privacyPolicy'),
            requestIsCurrent: any(named: 'requestIsCurrent'),
            cancellationSignal: any(named: 'cancellationSignal'),
          ),
        );
        final updated = await db.managers.conversations
            .filter((row) => row.id.equals(conversation.id))
            .getSingle();
        expect(updated.title, 'Local fallback title');
      },
    );
  });

  group('spending budget admission', () {
    test('Hermes rejects direct streaming before budget work', () async {
      final budget =
          container.read(budgetProvider.notifier) as _RecordingBudgetNotifier;
      budget.blockPaidTurns = true;
      final conversation = await insertTestConversation(db, title: 'Hermes');
      await (db.update(
        db.conversations,
      )..where((row) => row.id.equals(conversation.id))).write(
        const ConversationsCompanion(
          kind: drift.Value(tables.ConversationKind.hermesRelay),
        ),
      );

      final session = await service.startStreaming(
        conversationId: conversation.id,
        assistantMessageId: 999,
        model: testModelGpt4o,
        messages: const [ChatMessage(role: 'user', content: 'hello')],
        userMessage: 'hello',
      );

      expect(session, isNull);
      expect(budget.admissionSequence, 0);
    });

    test('conversation-kind read failure releases passed admission', () async {
      conversationReader = (_) => Future<Conversation?>.error(
        StateError('conversation kind unavailable'),
      );
      final identity = container.read(localDataIdentityProvider);
      var releaseCount = 0;
      final admission = GenerationAdmissionReservation(
        identity: identity,
        reservationId: 'kind-read-failure',
        release: () => releaseCount++,
      );

      await expectLater(
        service.startStreaming(
          conversationId: 1,
          assistantMessageId: 1,
          model: testModelGpt4o,
          messages: const [ChatMessage(role: 'user', content: 'hello')],
          userMessage: 'hello',
          capturedIdentity: identity,
          admissionReservation: admission,
        ),
        throwsA(anything),
      );

      expect(releaseCount, 1);
    });

    test('over-cap budget blocks a user-initiated paid send', () async {
      final budget =
          container.read(budgetProvider.notifier) as _RecordingBudgetNotifier;
      budget.blockPaidTurns = true;
      final conv = await insertTestConversation(db, title: 'Budget blocked');
      final assistant = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: '',
        role: tables.MessageRole.assistant,
        status: tables.MessageStatus.streaming,
      );

      await expectLater(
        service.startStreaming(
          conversationId: conv.id,
          assistantMessageId: assistant.id,
          model: testModelGpt4o,
          messages: const [ChatMessage(role: 'user', content: 'paid')],
          userMessage: 'paid',
        ),
        throwsA(
          isA<BudgetExceededException>().having(
            (error) => error.message,
            'message',
            localizeBudgetWarning(
              _RecordingBudgetNotifier.warning,
              container.read(appLocalizationsProvider),
            ),
          ),
        ),
      );
      verifyNever(
        () => mockOpenRouter.streamMessage(
          requestIsCurrent: any(named: 'requestIsCurrent'),
          transferPurpose: AiTransferPurpose.chat,
          transferOperation: any(named: 'transferOperation'),
          modelId: any(named: 'modelId'),
          messages: any(named: 'messages'),
          temperature: any(named: 'temperature'),
          maxTokens: any(named: 'maxTokens'),
          reasoningEffort: any(named: 'reasoningEffort'),
          topP: any(named: 'topP'),
          topK: any(named: 'topK'),
          minP: any(named: 'minP'),
          topA: any(named: 'topA'),
          frequencyPenalty: any(named: 'frequencyPenalty'),
          presencePenalty: any(named: 'presencePenalty'),
          repetitionPenalty: any(named: 'repetitionPenalty'),
          seed: any(named: 'seed'),
          stopSequences: any(named: 'stopSequences'),
          supportsImageGeneration: any(named: 'supportsImageGeneration'),
          zdrEnabled: any(named: 'zdrEnabled'),
          webSearchEnabled: any(named: 'webSearchEnabled'),
          webSearchSettings: any(named: 'webSearchSettings'),
          tools: any(named: 'tools'),
          cancelToken: any(named: 'cancelToken'),
        ),
      );
    });

    test('an admitted stream is not aborted when the cap changes', () async {
      final budget =
          container.read(budgetProvider.notifier) as _RecordingBudgetNotifier;
      final controller = StreamController<StreamingChunk>();
      stubOpenRouterStream(controller.stream);
      final conv = await insertTestConversation(db, title: 'Admitted');
      final assistant = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: '',
        role: tables.MessageRole.assistant,
        status: tables.MessageStatus.streaming,
      );

      final session = await service.startStreaming(
        conversationId: conv.id,
        assistantMessageId: assistant.id,
        model: testModelGpt4o,
        messages: const [ChatMessage(role: 'user', content: 'start')],
        userMessage: 'start',
      );
      budget.blockPaidTurns = true;
      controller.add(
        const StreamingChunk(content: 'completed', finishReason: 'stop'),
      );
      await controller.close();
      await session!.statusStream.firstWhere(
        (status) => status == StreamingStatus.completed,
      );

      expect(session.content, 'completed');
      expect(session.isCancelled, isFalse);
    });
  });

  group('happy path — text only', () {
    test('streams one chunk, persists content + sent status, '
        'no toolCalls written, status sequence streaming→completed', () async {
      final conv = await insertTestConversation(db, title: 'Test Conv');
      final assistantRow = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: '',
        role: tables.MessageRole.assistant,
        status: tables.MessageStatus.streaming,
      );

      when(
        () => mockOpenRouter.streamMessage(
          requestIsCurrent: any(named: 'requestIsCurrent'),
          transferPurpose: AiTransferPurpose.chat,
          transferOperation: any(named: 'transferOperation'),
          modelId: any(named: 'modelId'),
          messages: any(named: 'messages'),
          temperature: any(named: 'temperature'),
          maxTokens: any(named: 'maxTokens'),
          reasoningEffort: any(named: 'reasoningEffort'),
          topP: any(named: 'topP'),
          topK: any(named: 'topK'),
          minP: any(named: 'minP'),
          topA: any(named: 'topA'),
          frequencyPenalty: any(named: 'frequencyPenalty'),
          presencePenalty: any(named: 'presencePenalty'),
          repetitionPenalty: any(named: 'repetitionPenalty'),
          seed: any(named: 'seed'),
          stopSequences: any(named: 'stopSequences'),
          supportsImageGeneration: any(named: 'supportsImageGeneration'),
          zdrEnabled: any(named: 'zdrEnabled'),
          webSearchEnabled: any(named: 'webSearchEnabled'),
          webSearchSettings: any(named: 'webSearchSettings'),
          tools: any(named: 'tools'),
          cancelToken: any(named: 'cancelToken'),
        ),
      ).thenAnswer((invocation) {
        final operation =
            invocation.namedArguments[#transferOperation]
                as AiTransferConsentOperation;
        final requestIsCurrent =
            invocation.namedArguments[#requestIsCurrent] as bool Function();
        final cancelToken =
            invocation.namedArguments[#cancelToken] as CancelToken;
        expect(operation.isCurrentFor(const LocalDataIdentity.guest()), isTrue);
        expect(requestIsCurrent(), isTrue);
        expect(cancelToken.isCancelled, isFalse);
        return Stream<StreamingChunk>.fromIterable([
          const StreamingChunk(content: 'Hello', finishReason: 'stop'),
        ]);
      });

      final session = await runStreamAndWait(
        conversationId: conv.id,
        assistantMessageId: assistantRow.id,
        messages: const [ChatMessage(role: 'user', content: 'hi')],
      );

      expect(session, isNotNull);
      expect(session!.isComplete, isTrue);
      expect(session.isCancelled, isFalse);
      expect(session.error, isNull);
      expect(session.toolIterations, 0);
      expect(session.content, 'Hello');

      // DB row persisted with final content + sent status.
      final repo = container.read(messageRepositoryProvider);
      final msg = await repo.getMessage(assistantRow.id);
      expect(msg, isNotNull);
      expect(msg!.content, 'Hello');
      expect(msg.status, tables.MessageStatus.sent);
      // No toolCalls JSON written for a plain text response.
      expect(msg.toolCalls, anyOf(isNull, isEmpty));
    });

    test('completion status fires after final content is persisted', () async {
      final conv = await insertTestConversation(db, title: 'Test Conv');
      final assistantRow = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: '',
        role: tables.MessageRole.assistant,
        status: tables.MessageStatus.streaming,
      );

      final ctrl = StreamController<StreamingChunk>();
      when(
        () => mockOpenRouter.streamMessage(
          requestIsCurrent: any(named: 'requestIsCurrent'),
          transferPurpose: AiTransferPurpose.chat,
          transferOperation: any(named: 'transferOperation'),
          modelId: any(named: 'modelId'),
          messages: any(named: 'messages'),
          temperature: any(named: 'temperature'),
          maxTokens: any(named: 'maxTokens'),
          reasoningEffort: any(named: 'reasoningEffort'),
          topP: any(named: 'topP'),
          topK: any(named: 'topK'),
          minP: any(named: 'minP'),
          topA: any(named: 'topA'),
          frequencyPenalty: any(named: 'frequencyPenalty'),
          presencePenalty: any(named: 'presencePenalty'),
          repetitionPenalty: any(named: 'repetitionPenalty'),
          seed: any(named: 'seed'),
          stopSequences: any(named: 'stopSequences'),
          supportsImageGeneration: any(named: 'supportsImageGeneration'),
          zdrEnabled: any(named: 'zdrEnabled'),
          webSearchEnabled: any(named: 'webSearchEnabled'),
          webSearchSettings: any(named: 'webSearchSettings'),
          tools: any(named: 'tools'),
          cancelToken: any(named: 'cancelToken'),
        ),
      ).thenAnswer((_) => ctrl.stream);

      final session = await service.startStreaming(
        conversationId: conv.id,
        assistantMessageId: assistantRow.id,
        model: testModelGpt4o,
        messages: const [ChatMessage(role: 'user', content: 'hi')],
        userMessage: 'hi',
      );
      expect(session, isNotNull);

      final repo = container.read(messageRepositoryProvider);
      final persistedAtCompletion = session!.statusStream
          .firstWhere((status) => status == StreamingStatus.completed)
          .then((_) => repo.getMessage(assistantRow.id));

      ctrl.add(const StreamingChunk(content: 'Final answer.'));
      await ctrl.close();

      final completed = await persistedAtCompletion;
      expect(completed, isNotNull);
      expect(completed!.content, 'Final answer.');
      expect(completed.status, tables.MessageStatus.sent);
    });
  });

  // ── 2. Tool-call loop — single iteration ──────────────────────

  group('streaming accumulation performance', () {
    test(
      '500 KB reply sends only new bytes on batch saves and Stop is exact',
      () async {
        final conv = await insertTestConversation(db, title: 'Large append');
        final asst = await insertTestMessage(
          db,
          conversationId: conv.id,
          content: '',
          role: tables.MessageRole.assistant,
          status: tables.MessageStatus.streaming,
        );
        final ctrl = StreamController<StreamingChunk>();
        stubOpenRouterStream(ctrl.stream);
        final session = (await service.startStreaming(
          conversationId: conv.id,
          assistantMessageId: asst.id,
          model: testModelGpt4o,
          messages: const [ChatMessage(role: 'user', content: 'document')],
          userMessage: 'document',
        ))!;
        final repo =
            container.read(messageRepositoryProvider)
                as _InterceptingMessageRepository;
        final visible = StringBuffer();
        for (var batch = 0; batch < 7; batch++) {
          final chunk = List.generate(
            8192,
            (line) => '${(batch * 8192 + line).toString().padLeft(8, '0')}\n',
          ).join();
          visible.write(chunk);
          ctrl.add(StreamingChunk(content: chunk));
          final expectedLength = visible.length;
          await repo
              .watchMessages(conv.id)
              .firstWhere(
                (rows) => rows.single.content.length == expectedLength,
              )
              .timeout(const Duration(seconds: 6));
        }
        final exactText = visible.toString();
        expect(exactText.length, greaterThan(500 * 1024));
        await service.cancelSession(conv.id);
        expect((await repo.getMessage(asst.id))!.content, exactText);
        expect(session.content, exactText);
        debugPrintSynchronously(
          'APPEND: visibleBytes=${utf8.encode(exactText).length} '
          'appendedBytes=${repo.appendedBytes} '
          'fullContentBytes=${repo.fullContentBytes} '
          'fullWrites=${repo.updateContentCallCount + repo.updateStreamingContentCallCount}',
        );
        expect(repo.appendStreamingContentCallCount, greaterThan(2));
        expect(repo.appendedBytes, lessThanOrEqualTo(exactText.length));
        expect(repo.fullContentBytes, lessThanOrEqualTo(exactText.length * 2));
        expect(
          repo.updateContentCallCount + repo.updateStreamingContentCallCount,
          lessThanOrEqualTo(2),
        );
        await ctrl.close();
      },
    );

    test('stale append prefix causes one full resync', () async {
      final conv = await insertTestConversation(db, title: 'Append resync');
      final asst = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: '',
        role: tables.MessageRole.assistant,
        status: tables.MessageStatus.streaming,
      );
      final ctrl = StreamController<StreamingChunk>();
      stubOpenRouterStream(ctrl.stream);
      final session = (await service.startStreaming(
        conversationId: conv.id,
        assistantMessageId: asst.id,
        model: testModelGpt4o,
        messages: const [ChatMessage(role: 'user', content: 'document')],
        userMessage: 'document',
      ))!;
      final repo =
          container.read(messageRepositoryProvider)
              as _InterceptingMessageRepository;
      ctrl.add(const StreamingChunk(content: 'first'));
      await repo
          .watchMessages(conv.id)
          .firstWhere((rows) => rows.single.content == 'first')
          .timeout(const Duration(seconds: 3));
      await repo.updateStreamingContent(asst.id, 'changed');
      ctrl.add(const StreamingChunk(content: ' second'));
      await repo
          .watchMessages(conv.id)
          .firstWhere((rows) => rows.single.content == 'first second')
          .timeout(const Duration(seconds: 3));
      expect(session.persistenceDropped, isFalse);
      expect(repo.appendStreamingContentCallCount, 2);
      expect(repo.updateStreamingContentCallCount, 2);
      await service.cancelSession(conv.id);
      await ctrl.close();
    });

    test('append after message deletion never brings the row back', () async {
      final conv = await insertTestConversation(db, title: 'Deleted append');
      final asst = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: '',
        role: tables.MessageRole.assistant,
        status: tables.MessageStatus.streaming,
      );
      final ctrl = StreamController<StreamingChunk>();
      stubOpenRouterStream(ctrl.stream);
      final session = (await service.startStreaming(
        conversationId: conv.id,
        assistantMessageId: asst.id,
        model: testModelGpt4o,
        messages: const [ChatMessage(role: 'user', content: 'document')],
        userMessage: 'document',
      ))!;
      final repo =
          container.read(messageRepositoryProvider)
              as _InterceptingMessageRepository;
      ctrl.add(const StreamingChunk(content: 'first'));
      await repo
          .watchMessages(conv.id)
          .firstWhere((rows) => rows.single.content == 'first')
          .timeout(const Duration(seconds: 3));
      await (db.delete(db.messages)..where((t) => t.id.equals(asst.id))).go();
      final cancelled = session.statusStream.firstWhere(
        (status) => status == StreamingStatus.cancelled,
      );
      ctrl.add(const StreamingChunk(content: ' second'));
      await cancelled.timeout(const Duration(seconds: 3));
      expect(await repo.getMessage(asst.id), isNull);
      expect(session.persistenceDropped, isTrue);
      await ctrl.close();
    });

    for (final fails in [false, true]) {
      test(
        fails
            ? 'stream error saves all chunks before the next batch tick'
            : 'completion keeps the existing three terminal content writes',
        () async {
          final conv = await insertTestConversation(db, title: 'Terminal save');
          final asst = await insertTestMessage(
            db,
            conversationId: conv.id,
            content: '',
            role: tables.MessageRole.assistant,
            status: tables.MessageStatus.streaming,
          );
          final ctrl = StreamController<StreamingChunk>();
          stubOpenRouterStream(ctrl.stream);
          final session = (await service.startStreaming(
            conversationId: conv.id,
            assistantMessageId: asst.id,
            model: testModelGpt4o,
            messages: const [ChatMessage(role: 'user', content: 'document')],
            userMessage: 'document',
          ))!;
          // Hold the next scheduled save so the terminal path owns the flush.
          session.dbBatchTimer?.cancel();
          final repo =
              container.read(messageRepositoryProvider)
                  as _InterceptingMessageRepository;
          final chunks = List.generate(20, (i) => 'section $i; ');
          final terminal = session.statusStream.firstWhere(
            (status) =>
                status ==
                (fails ? StreamingStatus.failed : StreamingStatus.completed),
          );
          for (final chunk in chunks) {
            ctrl.add(StreamingChunk(content: chunk));
          }
          if (fails) {
            ctrl.addError(StateError('provider failed'));
          }
          await ctrl.close();
          await terminal.timeout(const Duration(seconds: 5));
          final row = (await repo.getMessage(asst.id))!;
          expect(utf8.encode(row.content), utf8.encode(chunks.join()));
          expect(
            row.status,
            fails ? tables.MessageStatus.failed : tables.MessageStatus.sent,
          );
          if (fails) {
            expect(repo.appendStreamingContentCallCount, 1);
            expect(repo.updateContentCallCount, 0);
          } else {
            expect(repo.updateStreamingContentCallCount, 0);
            expect(repo.updateContentCallCount, 2);
            expect(repo.completeStreamingMessageCallCount, 1);
          }
        },
      );
    }

    test('2000 chunks keep writes and materializations bounded', () async {
      final conv = await insertTestConversation(db, title: 'Chunk counters');
      final asst = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: '',
        role: tables.MessageRole.assistant,
        status: tables.MessageStatus.streaming,
      );
      final ctrl = StreamController<StreamingChunk>();
      stubOpenRouterStream(ctrl.stream);
      final session = (await service.startStreaming(
        conversationId: conv.id,
        assistantMessageId: asst.id,
        model: testModelGpt4o,
        messages: const [ChatMessage(role: 'user', content: 'document')],
        userMessage: 'document',
      ))!;
      final repo =
          container.read(messageRepositoryProvider)
              as _InterceptingMessageRepository;
      // Distinct chunks avoid the deliberate repetition truncation.
      final chunks = List.generate(
        2000,
        (i) => '${i.toString().padLeft(9, '0')} ',
      );
      final terminal = session.statusStream.firstWhere(
        (status) => status == StreamingStatus.completed,
      );
      for (final chunk in chunks) {
        ctrl.add(StreamingChunk(content: chunk));
      }
      await ctrl.close();
      await terminal.timeout(const Duration(seconds: 5));
      final writes =
          repo.updateStreamingContentCallCount + repo.updateContentCallCount;
      debugPrintSynchronously('STREAM: chunks=2000 contentWrites=$writes');
      expect(
        writes,
        lessThan(50),
        reason:
            'The old 500 ms batch path also bounded writes, but each write read back the full row.',
      );
      expect(
        writes,
        lessThan(2000 ~/ 10),
        reason: 'Writes must follow batch ticks, never chunk count.',
      );
      expect(
        utf8.encode((await repo.getMessage(asst.id))!.content),
        utf8.encode(chunks.join()),
      );
      final materializations = session.contentMaterializations;
      debugPrintSynchronously(
        'STREAM: chunks=2000 materializations=$materializations',
      );
      expect(materializations, lessThan(2000 ~/ 10));
      final fullReplacements = session.contentFullReplacements;
      debugPrintSynchronously(
        'STREAM: chunks=2000 fullReplacements=$fullReplacements '
        'wholeReplyOperations=${materializations + fullReplacements}',
      );
      expect(
        materializations + fullReplacements,
        lessThan(2000 ~/ 10),
        reason:
            'The old read-concatenate-replace path copies the whole reply '
            'once per chunk (2000 times), even when content stays cached.',
      );
    });

    test(
      'batch success cannot clear a newer append while awaiting DB',
      () async {
        final conv = await insertTestConversation(
          db,
          title: 'Append during write',
        );
        final asst = await insertTestMessage(
          db,
          conversationId: conv.id,
          content: '',
          role: tables.MessageRole.assistant,
          status: tables.MessageStatus.streaming,
        );
        final ctrl = StreamController<StreamingChunk>();
        stubOpenRouterStream(ctrl.stream);
        final session = (await service.startStreaming(
          conversationId: conv.id,
          assistantMessageId: asst.id,
          model: testModelGpt4o,
          messages: const [ChatMessage(role: 'user', content: 'document')],
          userMessage: 'document',
        ))!;
        final repo =
            container.read(messageRepositoryProvider)
                as _InterceptingMessageRepository;
        final entered = Completer<void>();
        final release = Completer<void>();
        beforeMessageContentUpdate = () async {
          if (!entered.isCompleted) {
            entered.complete();
            await release.future;
          }
        };
        ctrl.add(const StreamingChunk(content: 'first'));
        await entered.future.timeout(const Duration(seconds: 3));
        session.dbBatchTimer?.cancel();
        ctrl.add(const StreamingChunk(content: ' second'));
        await _awaitContent(
          session,
          (text) => text == 'first second',
        ).timeout(const Duration(seconds: 2));
        expect(session.contentDirty, isTrue);
        release.complete();
        await pumpEventQueue(times: 100);
        expect((await repo.getMessage(asst.id))!.content, 'first');
        expect(
          session.contentDirty,
          isTrue,
          reason:
              'A successful old snapshot must not acknowledge a new append.',
        );
        final writesBeforeStop = repo.updateContentCallCount;
        await service.cancelSession(conv.id);
        expect(repo.updateContentCallCount - writesBeforeStop, 1);
        expect((await repo.getMessage(asst.id))!.content, 'first second');
        await ctrl.close();
      },
    );

    for (final terminal in [
      'Stop',
      'Stop after failed batch',
      'completion',
      'error',
      'error with failed final save',
      'later batch',
    ]) {
      test('held old batch cannot overwrite newer $terminal content', () async {
        final conv = await insertTestConversation(db, title: 'Ordered writes');
        final asst = await insertTestMessage(
          db,
          conversationId: conv.id,
          content: '',
          role: tables.MessageRole.assistant,
          status: tables.MessageStatus.streaming,
        );
        final ctrl = StreamController<StreamingChunk>();
        stubOpenRouterStream(ctrl.stream);
        final session = (await service.startStreaming(
          conversationId: conv.id,
          assistantMessageId: asst.id,
          model: testModelGpt4o,
          messages: const [ChatMessage(role: 'user', content: 'document')],
          userMessage: 'document',
        ))!;
        final repo =
            container.read(messageRepositoryProvider)
                as _InterceptingMessageRepository;
        final entered = Completer<void>();
        final release = Completer<void>();
        beforeMessageContentUpdate = () async {
          if (!entered.isCompleted) {
            entered.complete();
            await release.future;
            if (terminal == 'Stop after failed batch') {
              throw StateError('Synthetic batch write failure');
            }
          } else if (terminal == 'error with failed final save') {
            throw StateError('Synthetic final content failure');
          }
        };
        addTearDown(() {
          if (!release.isCompleted) release.complete();
        });
        ctrl.add(const StreamingChunk(content: 'first'));
        await entered.future.timeout(const Duration(seconds: 3));
        ctrl.add(const StreamingChunk(content: ' second'));
        await _awaitContent(
          session,
          (text) => text == 'first second',
        ).timeout(const Duration(seconds: 2));
        Future<void>? terminalWork;
        if (terminal.startsWith('Stop')) {
          terminalWork = service.cancelSession(conv.id);
          expect(
            capturedCancelTokens().single!.isCancelled,
            isTrue,
            reason: 'Stop must abort paid HTTP before waiting for storage.',
          );
        } else if (terminal == 'completion') {
          terminalWork = session.statusStream
              .firstWhere((status) => status == StreamingStatus.completed)
              .then((_) {});
          await ctrl.close();
        } else if (terminal.startsWith('error')) {
          terminalWork = session.statusStream
              .firstWhere((status) => status == StreamingStatus.failed)
              .then((_) {});
          ctrl.addError(StateError('Synthetic stream failure'));
        }
        // Let the newer tick or terminal path reach persistence while the
        // old snapshot remains held immediately before its real DB write.
        await Future<void>.delayed(const Duration(milliseconds: 650));
        if (terminal == 'later batch') {
          expect(
            repo.appendStreamingContentCallCount,
            1,
            reason: 'Periodic writes must not overlap.',
          );
        }
        release.complete();
        if (terminalWork != null) {
          await terminalWork.timeout(const Duration(seconds: 3));
        }
        if (terminal == 'later batch') {
          await repo
              .watchMessages(conv.id)
              .firstWhere((rows) => rows.single.content == 'first second')
              .timeout(const Duration(seconds: 3));
        }
        await pumpEventQueue(times: 100);
        final stored = (await repo.getMessage(asst.id))!;
        if (terminal == 'error with failed final save') {
          expect(stored.content, 'first');
          expect(stored.status, tables.MessageStatus.failed);
          expect(session.isComplete, isTrue);
        } else {
          expect(stored.content, 'first second');
        }
        if (terminal != 'completion') {
          await service.cancelSession(conv.id);
          await ctrl.close();
        }
      });
    }

    test(
      'batch fallback keeps a session alive after row leaves streaming',
      () async {
        final conv = await insertTestConversation(db, title: 'Status changed');
        final asst = await insertTestMessage(
          db,
          conversationId: conv.id,
          content: '',
          role: tables.MessageRole.assistant,
          status: tables.MessageStatus.streaming,
        );
        final ctrl = StreamController<StreamingChunk>();
        stubOpenRouterStream(ctrl.stream);
        final session = (await service.startStreaming(
          conversationId: conv.id,
          assistantMessageId: asst.id,
          model: testModelGpt4o,
          messages: const [ChatMessage(role: 'user', content: 'document')],
          userMessage: 'document',
        ))!;
        final repo =
            container.read(messageRepositoryProvider)
                as _InterceptingMessageRepository;
        await repo.updateStatus(asst.id, tables.MessageStatus.sent);
        final persisted = repo
            .watchMessages(conv.id)
            .firstWhere((rows) => rows.single.content == 'late text');
        ctrl.add(const StreamingChunk(content: 'late text'));
        await persisted.timeout(const Duration(seconds: 3));
        expect(session.isCancelled, isFalse);
        expect(session.persistenceDropped, isFalse);
        expect(repo.appendStreamingContentCallCount, greaterThanOrEqualTo(1));
        expect(repo.updateContentCallCount, greaterThanOrEqualTo(1));
        await service.cancelSession(conv.id);
        await ctrl.close();
      },
    );

    test(
      'long content skips dirty ticks and Stop saves the last text',
      () async {
        final conv = await insertTestConversation(db, title: 'Long batch');
        final asst = await insertTestMessage(
          db,
          conversationId: conv.id,
          content: '',
          role: tables.MessageRole.assistant,
          status: tables.MessageStatus.streaming,
        );
        final ctrl = StreamController<StreamingChunk>();
        stubOpenRouterStream(ctrl.stream);
        final session = (await service.startStreaming(
          conversationId: conv.id,
          assistantMessageId: asst.id,
          model: testModelGpt4o,
          messages: const [ChatMessage(role: 'user', content: 'document')],
          userMessage: 'document',
        ))!;
        final repo =
            container.read(messageRepositoryProvider)
                as _InterceptingMessageRepository;
        final text = 'z' * (128 * 1024);
        final persisted = repo
            .watchMessages(conv.id)
            .firstWhere((rows) => rows.single.content == text);
        ctrl.add(StreamingChunk(content: text));
        await persisted.timeout(const Duration(seconds: 3));
        await pumpEventQueue(times: 100);
        final writes = repo.appendStreamingContentCallCount;
        ctrl.add(const StreamingChunk(content: ' last'));
        await _awaitContent(
          session,
          (value) => value.endsWith(' last'),
        ).timeout(const Duration(seconds: 2));
        await Future<void>.delayed(const Duration(milliseconds: 1100));
        expect(
          repo.appendStreamingContentCallCount - writes,
          lessThanOrEqualTo(1),
          reason:
              'Long replies write once per four dirty ticks, not each tick.',
        );
        final terminalWrites = repo.updateContentCallCount;
        await service.cancelSession(conv.id);
        expect(repo.updateContentCallCount - terminalWrites, 1);
        expect((await repo.getMessage(asst.id))!.content, '$text last');
        await ctrl.close();
      },
    );

    test('deleted conversation batch falls back and cancels session', () async {
      final conv = await insertTestConversation(db, title: 'Deleted batch');
      final asst = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: '',
        role: tables.MessageRole.assistant,
        status: tables.MessageStatus.streaming,
      );
      final ctrl = StreamController<StreamingChunk>();
      stubOpenRouterStream(ctrl.stream);
      final session = (await service.startStreaming(
        conversationId: conv.id,
        assistantMessageId: asst.id,
        model: testModelGpt4o,
        messages: const [ChatMessage(role: 'user', content: 'delete')],
        userMessage: 'delete',
      ))!;
      final repo =
          container.read(messageRepositoryProvider)
              as _InterceptingMessageRepository;
      await (db.delete(
        db.messages,
      )..where((t) => t.conversationId.equals(conv.id))).go();
      await (db.delete(
        db.conversations,
      )..where((t) => t.id.equals(conv.id))).go();
      final terminal = session.statusStream.firstWhere(
        (status) => status == StreamingStatus.cancelled,
      );
      ctrl.add(const StreamingChunk(content: 'complete pending text'));
      await terminal.timeout(const Duration(seconds: 3));
      await ctrl.close();
      expect(session.persistenceDropped, isTrue);
      expect(session.isCancelled, isTrue);
      expect(session.content, 'complete pending text');
      expect(await repo.getMessage(asst.id), isNull);
      expect(repo.appendStreamingContentCallCount, 1);
      expect(repo.updateContentCallCount, 0);
    });
  });

  // ── 6. Cancellation ───────────────────────────────────────────

  for (final stop in [false, true]) {
    test(
      'terminal ${stop ? "Stop" : "completion"} joins an in-flight reasoning batch',
      () async {
        final conv = await insertTestConversation(db, title: 'Thought join');
        final row = await insertTestMessage(
          db,
          conversationId: conv.id,
          content: '',
          role: tables.MessageRole.assistant,
          status: tables.MessageStatus.streaming,
        );
        final ctrl = StreamController<StreamingChunk>();
        stubOpenRouterStream(ctrl.stream);
        final session = (await service.startStreaming(
          conversationId: conv.id,
          assistantMessageId: row.id,
          model: testModelGpt4o,
          messages: const [ChatMessage(role: 'user', content: 'reason')],
          userMessage: 'reason',
        ))!;
        final repo =
            container.read(messageRepositoryProvider)
                as _InterceptingMessageRepository;
        final entered = Completer<void>();
        final release = Completer<void>();
        repo.beforeThinkingWrite = () async {
          if (!entered.isCompleted) {
            entered.complete();
            await release.future;
          }
        };
        ctrl.add(const StreamingChunk(content: 'answer', reasoning: 'thought'));
        await entered.future.timeout(const Duration(seconds: 3));
        var finished = false;
        final work = stop
            ? service.cancelSession(conv.id)
            : session.statusStream.firstWhere(
                (status) => status == StreamingStatus.completed,
              );
        final terminal = work.then((_) => finished = true);
        final closed = ctrl.close();
        try {
          await pumpEventQueue(times: 30);
          expect(finished, isFalse);
          release.complete();
          await terminal.timeout(const Duration(seconds: 5));
          expect((await repo.getMessage(row.id))!.thinkingContent, 'thought');
        } finally {
          if (!release.isCompleted) release.complete();
          await terminal;
          await closed;
        }
      },
    );
  }

  test('reasoning batch failure is logged and retried on completion', () async {
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final conv = await insertTestConversation(db, title: 'Thought retry');
    final row = await insertTestMessage(
      db,
      conversationId: conv.id,
      content: '',
      role: tables.MessageRole.assistant,
      status: tables.MessageStatus.streaming,
    );
    final ctrl = StreamController<StreamingChunk>();
    stubOpenRouterStream(ctrl.stream);
    final session = (await service.startStreaming(
      conversationId: conv.id,
      assistantMessageId: row.id,
      model: testModelGpt4o,
      messages: const [ChatMessage(role: 'user', content: 'reason')],
      userMessage: 'reason',
    ))!;
    await db.customStatement(
      "CREATE TEMP TRIGGER reasoning_failure BEFORE UPDATE OF thinking_content ON messages BEGIN SELECT RAISE(FAIL, 'synthetic'); END",
    );
    ctrl.add(const StreamingChunk(reasoning: 'retained thought'));
    await Future<void>.delayed(const Duration(milliseconds: 650));
    await db.customStatement('DROP TRIGGER reasoning_failure');
    expect(lines.any((line) => line.contains('reasoning_flush')), isTrue);
    final done = session.statusStream.firstWhere(
      (status) => status == StreamingStatus.completed,
    );
    ctrl.add(const StreamingChunk(content: 'answer'));
    await ctrl.close();
    await done.timeout(const Duration(seconds: 5));
    final stored = await container
        .read(messageRepositoryProvider)
        .getMessage(row.id);
    expect(stored!.thinkingContent, 'retained thought');
  });

  for (final terminal in ['complete', 'error', 'stop']) {
    test('image-only output survives $terminal', () async {
      final images = generatedImages;
      final conv = await insertTestConversation(db, title: 'Image terminal');
      final asst = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: '',
        role: tables.MessageRole.assistant,
        status: tables.MessageStatus.streaming,
      );
      when(
        () => images.saveGeneratedImages(
          messageId: asst.id,
          imageUrls: ['data:image/png;base64,AAAA'],
        ),
      ).thenAnswer(
        (_) async => const GeneratedImageExternalizationResult(
          savedCount: 1,
          failedUrls: [],
          createdAttachments: [],
        ),
      );
      final ctrl = StreamController<StreamingChunk>();
      stubOpenRouterStream(ctrl.stream);
      final session = (await service.startStreaming(
        conversationId: conv.id,
        assistantMessageId: asst.id,
        model: testModelGpt4o,
        messages: const [ChatMessage(role: 'user', content: 'draw')],
        userMessage: 'draw',
      ))!;
      ctrl.add(const StreamingChunk(imageUrls: ['data:image/png;base64,AAAA']));
      await Future<void>.delayed(Duration.zero);
      expect(session.imageUrls, hasLength(1));
      if (terminal == 'stop') {
        await service.cancelSession(conv.id);
        await ctrl.close();
      } else {
        final done = session.statusStream.firstWhere(
          (status) =>
              status ==
              (terminal == 'error'
                  ? StreamingStatus.failed
                  : StreamingStatus.completed),
        );
        if (terminal == 'error') {
          ctrl.addError(StateError('synthetic image stream failure'));
        }
        await ctrl.close();
        await done.timeout(const Duration(seconds: 5));
      }
      final row = await container
          .read(messageRepositoryProvider)
          .getMessage(asst.id);
      expect(row, isNotNull);
      expect(row!.content, '[Image attached]');
      expect(
        session.status,
        terminal == 'stop'
            ? StreamingStatus.cancelled
            : terminal == 'error'
            ? StreamingStatus.failed
            : StreamingStatus.completed,
      );
      verify(
        () => images.saveGeneratedImages(
          messageId: asst.id,
          imageUrls: ['data:image/png;base64,AAAA'],
        ),
      ).called(1);
    });
  }

  group('cancellation', () {
    test('cancelSession mid-stream halts loop; partial content flushed '
        'to DB row, status marked sent, later chunks ignored', () async {
      final conv = await insertTestConversation(db, title: 'Test Conv');
      final asst = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: '',
        role: tables.MessageRole.assistant,
        status: tables.MessageStatus.streaming,
      );

      // A controllable stream that emits two chunks then waits.
      final ctrl = StreamController<StreamingChunk>();
      when(
        () => mockOpenRouter.streamMessage(
          requestIsCurrent: any(named: 'requestIsCurrent'),
          transferPurpose: AiTransferPurpose.chat,
          transferOperation: any(named: 'transferOperation'),
          modelId: any(named: 'modelId'),
          messages: any(named: 'messages'),
          temperature: any(named: 'temperature'),
          maxTokens: any(named: 'maxTokens'),
          reasoningEffort: any(named: 'reasoningEffort'),
          topP: any(named: 'topP'),
          topK: any(named: 'topK'),
          minP: any(named: 'minP'),
          topA: any(named: 'topA'),
          frequencyPenalty: any(named: 'frequencyPenalty'),
          presencePenalty: any(named: 'presencePenalty'),
          repetitionPenalty: any(named: 'repetitionPenalty'),
          seed: any(named: 'seed'),
          stopSequences: any(named: 'stopSequences'),
          supportsImageGeneration: any(named: 'supportsImageGeneration'),
          zdrEnabled: any(named: 'zdrEnabled'),
          webSearchEnabled: any(named: 'webSearchEnabled'),
          webSearchSettings: any(named: 'webSearchSettings'),
          tools: any(named: 'tools'),
          cancelToken: any(named: 'cancelToken'),
        ),
      ).thenAnswer((_) => ctrl.stream);

      final session = await service.startStreaming(
        conversationId: conv.id,
        assistantMessageId: asst.id,
        model: testModelGpt4o,
        messages: const [ChatMessage(role: 'user', content: 'hi')],
        userMessage: 'hi',
      );
      expect(session, isNotNull);

      // Feed two content chunks.
      ctrl.add(const StreamingChunk(content: 'Hel'));
      ctrl.add(const StreamingChunk(content: 'lo'));

      // Wait for the content stream to see both pieces.
      await _awaitContent(
        session!,
        (c) => c == 'Hello',
      ).timeout(const Duration(seconds: 2));
      expect(session.content, 'Hello');

      // Cancel mid-stream.
      await service.cancelSession(conv.id);

      // Late chunk after cancel must NOT corrupt content.
      ctrl.add(const StreamingChunk(content: 'CORRUPT'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await ctrl.close();

      expect(session.isCancelled, isTrue);
      expect(session.content, 'Hello');

      final repo = container.read(messageRepositoryProvider);
      final dbMsg = await repo.getMessage(asst.id);
      expect(dbMsg, isNotNull);
      // Non-empty partial content path → message kept, marked sent.
      // cancelSession flushes in-memory content to the DB row before
      // the status transition, so the partial the user already saw
      // survives even on fast cancels inside the 500ms batch window.
      expect(dbMsg!.status, tables.MessageStatus.sent);
      expect(dbMsg.content, 'Hello');
    });

    for (final (failStream, failStatus, description) in [
      (false, false, 'Stop'),
      (true, false, 'error'),
      (false, true, 'Stop with a failed status write'),
    ]) {
      test(
        'direct Gemini captured usage is billed once on $description',
        () async {
          final lines = <String>[];
          AppLogger.instance.installSessionSink(lines.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          final conv = await insertTestConversation(
            db,
            title: 'Direct terminal cost',
          );
          final asst = await insertTestMessage(
            db,
            conversationId: conv.id,
            content: '',
            role: tables.MessageRole.assistant,
            status: tables.MessageStatus.streaming,
          );
          final ctrl = StreamController<StreamingChunk>();
          when(
            () => mockGemini.streamMessage(
              requestIsCurrent: any(named: 'requestIsCurrent'),
              transferPurpose: AiTransferPurpose.chat,
              transferOperation: any(named: 'transferOperation'),
              modelId: any(named: 'modelId'),
              messages: any(named: 'messages'),
              systemPrompt: any(named: 'systemPrompt'),
              temperature: any(named: 'temperature'),
              maxTokens: any(named: 'maxTokens'),
              cancelToken: any(named: 'cancelToken'),
            ),
          ).thenAnswer((_) => ctrl.stream);
          final session = await service.startStreaming(
            conversationId: conv.id,
            assistantMessageId: asst.id,
            model: const UnifiedModel(
              id: 'gemini-2.5-pro',
              name: 'Qualified synthetic direct route',
              provider: ApiProviderType.google,
            ),
            messages: const [ChatMessage(role: 'user', content: 'hello')],
            userMessage: 'hello',
          );
          ctrl.add(
            StreamingChunk(
              content: 'partial',
              usage: TokenUsage(
                requestStartedAt: DateTime.utc(2026, 10, 1),
                promptTokens: 4,
                completionTokens: 2,
                totalTokens: 6,
              ),
            ),
          );
          await _awaitContent(
            session!,
            (c) => c == 'partial',
          ).timeout(const Duration(seconds: 2));
          final budget =
              container.read(budgetProvider.notifier)
                  as _RecordingBudgetNotifier;
          int? holdWritesBeforeRetry;
          if (failStream) {
            final failed = session.statusStream.firstWhere(
              (s) => s == StreamingStatus.failed,
            );
            ctrl.addError(StateError('synthetic stream failure'));
            await failed.timeout(const Duration(seconds: 2));
          } else {
            if (failStatus) {
              await db.customStatement(
                'CREATE TEMP TRIGGER reject_stop_status '
                'BEFORE UPDATE OF status ON messages '
                "WHEN NEW.id = ${asst.id} AND NEW.status = 'sent' "
                "BEGIN SELECT RAISE(ABORT, 'synthetic status refusal'); END",
              );
              try {
                await expectLater(
                  service.cancelSession(conv.id),
                  throwsA(anything),
                );
                expect(await db.select(db.costEvents).get(), hasLength(1));
                expect(budget.activeReservationCount(), 0);
                holdWritesBeforeRetry = budget.generationHoldWrites;
                expect(
                  (await db.select(db.messages).get()).single.status,
                  tables.MessageStatus.streaming,
                );
              } finally {
                await db.customStatement('DROP TRIGGER reject_stop_status');
              }
            }
            await service.cancelSession(conv.id);
            expect(
              (await db.select(db.messages).get()).single.status,
              tables.MessageStatus.sent,
            );
          }
          final events = await db.select(db.costEvents).get();
          await ctrl.close();
          expect(events, hasLength(1));
          expect(events.single.promptTokens, 4);
          expect(events.single.completionTokens, 2);
          expect(events.single.cost, closeTo(0.000025, 1e-12));
          // A live request can price its hold before settling it. Once the
          // bill is recorded, a message-only Retry owns no further hold.
          if (holdWritesBeforeRetry != null) {
            expect(budget.generationHoldWrites, holdWritesBeforeRetry);
          }
          expect(
            lines.where(
              (line) =>
                  line.contains('event=chat.cost_settlement.observed') &&
                  line.contains('phase=captured'),
            ),
            hasLength(1),
          );
          expect(budget.activeReservationCount(), 0);
        },
      );
    }

    test('replacement joins an actually held terminal SQL callback', () async {
      final conv = await insertTestConversation(db, title: 'Terminal owner');
      final firstRow = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: '',
        role: tables.MessageRole.assistant,
        status: tables.MessageStatus.streaming,
      );
      final firstStream = StreamController<StreamingChunk>();
      final nextStream = StreamController<StreamingChunk>();
      final entered = Completer<void>();
      final release = Completer<void>();
      beforeMessageTerminalCommit = (id) async {
        if (id == firstRow.id) {
          if (!entered.isCompleted) entered.complete();
          await release.future;
        }
      };
      stubOpenRouterStream(firstStream.stream);
      final first = (await service.startStreaming(
        conversationId: conv.id,
        assistantMessageId: firstRow.id,
        model: testModelGpt4o,
        messages: const [ChatMessage(role: 'user', content: 'Synthetic first')],
        userMessage: 'Synthetic first',
      ))!;
      firstStream.add(const StreamingChunk(content: 'Synthetic first answer'));
      await _awaitContent(first, (text) => text == 'Synthetic first answer');
      final firstClosed = firstStream.close();
      await entered.future.timeout(const Duration(seconds: 2));
      final nextRow = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: '',
        role: tables.MessageRole.assistant,
        status: tables.MessageStatus.streaming,
      );
      var stopped = false;
      final stopping = service.cancelSession(conv.id).then((_) {
        stopped = true;
      });
      stubOpenRouterStream(nextStream.stream);
      var nextStarted = false;
      final starting = service
          .startStreaming(
            conversationId: conv.id,
            assistantMessageId: nextRow.id,
            model: testModelGpt4o,
            messages: const [
              ChatMessage(role: 'user', content: 'Synthetic next'),
            ],
            userMessage: 'Synthetic next',
          )
          .then((session) {
            nextStarted = true;
            return session;
          });
      try {
        // Drain runnable asynchronous callbacks, without releasing the actual
        // SQL effect. Neither cancellation nor replacement may credit it.
        await pumpEventQueue(times: 30);
        expect(
          stopped,
          isFalse,
          reason: 'Stop must join the dispatched onDone',
        );
        expect(nextStarted, isFalse);
        release.complete();
        await stopping.timeout(const Duration(seconds: 2));
        final next = await starting.timeout(const Duration(seconds: 2));
        expect(next, isNotNull);
        await firstClosed;
        await pumpEventQueue(times: 30);
        expect(service.getSession(conv.id), same(next));
        expect(first.status, isNot(StreamingStatus.completed));
        final barrier = container.read(localDataWorkAdmissionBarrierProvider);
        final closing = barrier.closeAndWait();
        await closing.timeout(const Duration(seconds: 2));
        expect(next!.isCancelled, isTrue);
      } finally {
        if (!release.isCompleted) release.complete();
        await stopping;
        await starting;
        await service.cancelSession(conv.id);
        await firstClosed;
        await nextStream.close();
      }
    });

    test(
      'disposal leaves held final SQL owned until partition drain',
      () async {
        final conv = await insertTestConversation(
          db,
          title: 'Synthetic dispose',
        );
        final row = await insertTestMessage(
          db,
          conversationId: conv.id,
          content: '',
          role: tables.MessageRole.assistant,
          status: tables.MessageStatus.streaming,
        );
        final stream = StreamController<StreamingChunk>();
        final entered = Completer<void>();
        final release = Completer<void>();
        beforeMessageTerminalCommit = (_) async {
          if (!entered.isCompleted) entered.complete();
          await release.future;
        };
        stubOpenRouterStream(stream.stream);
        final session = (await service.startStreaming(
          conversationId: conv.id,
          assistantMessageId: row.id,
          model: testModelGpt4o,
          messages: const [
            ChatMessage(role: 'user', content: 'Synthetic dispose'),
          ],
          userMessage: 'Synthetic dispose',
        ))!;
        stream.add(const StreamingChunk(content: 'Synthetic retained'));
        await _awaitContent(session, (text) => text == 'Synthetic retained');
        final streamClosed = stream.close();
        await entered.future.timeout(const Duration(seconds: 2));
        service.dispose();
        final barrier = container.read(localDataWorkAdmissionBarrierProvider);
        var drained = false;
        final closing = barrier.closeAndWait().then((_) => drained = true);
        try {
          await pumpEventQueue(times: 30);
          expect(drained, isFalse);
          expect(service.getSession(conv.id), same(session));
          release.complete();
          await closing.timeout(const Duration(seconds: 2));
          await streamClosed;
          expect(session.status, StreamingStatus.cancelled);
          expect(service.getSession(conv.id), isNull);
        } finally {
          if (!release.isCompleted) release.complete();
          await streamClosed;
          await closing;
        }
      },
    );

    for (final background in [false, true]) {
      test('partition Retry reaches Guest only after retained chat SQL settles'
          '${background ? ' on a background executor' : ''}', () async {
        final partitionHookEvents = <String>[];
        container.dispose();
        if (background) {
          final isolate = await DriftIsolate.spawn(NativeDatabase.memory);
          final backgroundDb = AppDatabase.forTesting(
            await isolate.connect(singleClientMode: true),
          );
          final previousDb = db;
          db = backgroundDb;
          await previousDb.close();
        }
        container = createContainer(partitionHookEvents);
        const guest = LocalDataIdentity.guest();
        final account = LocalDataIdentity.authenticated('owner');
        container
            .read(localDataIdentityProvider.notifier)
            .setForTesting(account);
        service = container.read(chatStreamingServiceProvider);
        final controller = container.read(
          localDataPartitionControllerProvider.notifier,
        );
        final barrier = container.read(localDataWorkAdmissionBarrierProvider);
        final generation = barrier.captureGeneration(account);
        final conv = await insertTestConversation(db);
        final row = await insertTestMessage(
          db,
          conversationId: conv.id,
          content: '',
          role: tables.MessageRole.assistant,
          status: tables.MessageStatus.streaming,
        );
        final stream = StreamController<StreamingChunk>();
        stubOpenRouterStream(stream.stream);
        final session = (await service.startStreaming(
          conversationId: conv.id,
          assistantMessageId: row.id,
          model: testModelGpt4o,
          messages: const [
            ChatMessage(role: 'user', content: 'Synthetic send'),
          ],
          userMessage: 'Synthetic send',
        ))!;
        stream.add(const StreamingChunk(content: 'Retained partial answer'));
        await _awaitContent(
          session,
          (text) => text == 'Retained partial answer',
        );
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final entered = Completer<void>();
        final release = Completer<void>();
        try {
          await db.customStatement(
            'CREATE TEMP TRIGGER reject_chat_settlement '
            'BEFORE UPDATE OF status ON messages '
            "WHEN NEW.id = ${row.id} AND NEW.status = 'sent' "
            "BEGIN SELECT RAISE(ABORT, 'synthetic terminal refusal'); END",
          );
          try {
            final blocked = await controller.switchTo(guest);
            expect(blocked.status, LocalDataPartitionStatus.error);
            expect(blocked.activeIdentity, account);
            expect(
              blocked.errorCode,
              AppErrorCode.localDataWorkAdmissionCloseBlocked,
            );
            expect(service.getSession(conv.id), same(session));
            expect(partitionHookEvents, isEmpty);
            expect(
              lines,
              contains(
                allOf(
                  contains('event=storage.local_data_admission_close.failed'),
                  contains(
                    'errorCode=${AppErrorCode.localDataWorkAdmissionCloseBlocked}',
                  ),
                ),
              ),
            );
          } finally {
            await db.customStatement('DROP TRIGGER reject_chat_settlement');
          }

          final repo =
              container.read(messageRepositoryProvider)
                  as _InterceptingMessageRepository;
          final completedContentWrites = repo.updateContentCallCount;
          repo.beforeStatusWrite = (status) async {
            expect(status, tables.MessageStatus.sent);
            if (!entered.isCompleted) entered.complete();
            await release.future;
          };
          var finished = false;
          final retry = controller.retryFailedOperation().then((retried) {
            finished = true;
            return retried;
          });
          try {
            await Future.any<void>([entered.future, retry.then<void>((_) {})]);
            expect(entered.isCompleted, isTrue);
            expect(finished, isFalse);
            expect(container.read(localDataIdentityProvider), account);
            expect(partitionHookEvents, isEmpty);
            expect(
              () => barrier.acquire(account),
              throwsA(isA<LocalDataWorkAdmissionException>()),
            );
          } finally {
            release.complete();
            await retry;
          }

          final ready = container.read(localDataPartitionControllerProvider);
          expect(ready.isReady, isTrue);
          expect(ready.activeIdentity, guest);
          expect(partitionHookEvents, contains('database:entered'));
          expect(barrier.isCurrentGeneration(account, generation), isFalse);
          expect(service.getSession(conv.id), isNull);
          expect(repo.updateContentCallCount, completedContentWrites);
          final stored = await (db.select(
            db.messages,
          )..where((message) => message.id.equals(row.id))).getSingle();
          expect(stored.status, tables.MessageStatus.sent);
          expect(stored.content, 'Retained partial answer');
        } finally {
          if (!release.isCompleted) release.complete();
          await service.cancelSession(conv.id);
          await stream.close();
        }
      });
    }

    for (final failedColumn in ['status', 'thinking_content']) {
      test(
        'failed final SQL debt ($failedColumn) can be settled after storage recovers',
        () async {
          final lines = <String>[];
          AppLogger.instance.installSessionSink(lines.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          final conv = await insertTestConversation(
            db,
            title: 'Synthetic debt',
          );
          final row = await insertTestMessage(
            db,
            conversationId: conv.id,
            content: '',
            role: tables.MessageRole.assistant,
            status: tables.MessageStatus.streaming,
          );
          final stream = StreamController<StreamingChunk>();
          stubOpenRouterStream(stream.stream);
          final session = (await service.startStreaming(
            conversationId: conv.id,
            assistantMessageId: row.id,
            model: testModelGpt4o,
            messages: const [
              ChatMessage(role: 'user', content: 'Synthetic debt'),
            ],
            userMessage: 'Synthetic debt',
          ))!;
          stream.add(
            const StreamingChunk(content: 'Synthetic retained answer'),
          );
          await _awaitContent(
            session,
            (text) => text == 'Synthetic retained answer',
          );
          session.reasoning.append('Synthetic retained thought');
          await db.customStatement(
            'CREATE TEMP TRIGGER terminal_failure '
            'BEFORE UPDATE OF $failedColumn ON messages '
            "WHEN NEW.id = ${row.id} "
            "${failedColumn == 'status' ? "AND NEW.status = 'sent' " : ''}"
            "BEGIN SELECT RAISE(ABORT, 'synthetic terminal refusal'); END",
          );
          try {
            await stream.close();
            await expectLater(
              session.joinTerminalCallbacks(),
              throwsA(anything),
            );
            expect(service.getSession(conv.id), same(session));
            expect(session.status, isNot(StreamingStatus.completed));
            final barrier = container.read(
              localDataWorkAdmissionBarrierProvider,
            );
            await expectLater(barrier.closeAndWait(), throwsA(anything));
            expect(service.getSession(conv.id), same(session));
            final stored = await (db.select(
              db.messages,
            )..where((message) => message.id.equals(row.id))).getSingle();
            expect(stored.status, tables.MessageStatus.streaming);
            expect(
              lines,
              contains(
                allOf(
                  contains('event=chat.stream_status.failed'),
                  contains('name=dispatch_terminal_callback'),
                  contains('errorCode=unknown_chat'),
                ),
              ),
            );
            expect(
              lines,
              contains(
                allOf(
                  contains('event=chat.stream_status.failed'),
                  contains('name=cancel_active_session'),
                ),
              ),
            );
          } finally {
            await db.customStatement('DROP TRIGGER terminal_failure');
          }
          final entered = Completer<void>();
          final release = Completer<void>();
          final repo =
              container.read(messageRepositoryProvider)
                  as _InterceptingMessageRepository;
          final completedContentWrites = repo.updateContentCallCount;
          Future<void> holdFailedWrite() async {
            if (!entered.isCompleted) entered.complete();
            await release.future;
          }

          if (failedColumn == 'status') {
            repo.beforeStatusWrite = (_) => holdFailedWrite();
          } else {
            repo.beforeThinkingWrite = holdFailedWrite;
          }
          var settled = false;
          final retry = service.cancelSession(conv.id);
          expect(service.cancelSession(conv.id), same(retry));
          final done = retry.then((_) => settled = true);
          try {
            await entered.future.timeout(const Duration(seconds: 2));
            await pumpEventQueue(times: 10);
            expect(settled, isFalse);
            expect(service.getSession(conv.id), same(session));
            await expectLater(
              session.joinTerminalCallbacks(),
              throwsA(anything),
            );
          } finally {
            release.complete();
            await done;
          }
          await session.joinTerminalCallbacks();
          expect(service.getSession(conv.id), isNull);
          expect(repo.updateContentCallCount, completedContentWrites);
          final recovered = await (db.select(
            db.messages,
          )..where((message) => message.id.equals(row.id))).getSingle();
          expect(recovered.content, 'Synthetic retained answer');
          expect(recovered.status, tables.MessageStatus.sent);
          expect(recovered.thinkingContent, 'Synthetic retained thought');
          expect(
            lines,
            contains(
              allOf(
                contains('event=chat.streaming_message_reconciliation.ok'),
                contains('phase=terminal_persistence'),
                contains('count=1'),
              ),
            ),
          );
          await service.cancelAllSessionsAndWait();
        },
      );
    }

    test(
      'Stop joins dispatched error persistence before its final save',
      () async {
        final conv = await insertTestConversation(db, title: 'Synthetic error');
        final row = await insertTestMessage(
          db,
          conversationId: conv.id,
          content: '',
          role: tables.MessageRole.assistant,
          status: tables.MessageStatus.streaming,
        );
        final stream = StreamController<StreamingChunk>();
        stubOpenRouterStream(stream.stream);
        final session = (await service.startStreaming(
          conversationId: conv.id,
          assistantMessageId: row.id,
          model: testModelGpt4o,
          messages: const [
            ChatMessage(role: 'user', content: 'Synthetic error'),
          ],
          userMessage: 'Synthetic error',
        ))!;
        stream.add(const StreamingChunk(content: 'Synthetic partial'));
        await _awaitContent(session, (text) => text == 'Synthetic partial');
        final entered = Completer<void>();
        final release = Completer<void>();
        beforeMessageContentUpdate = () async {
          if (!entered.isCompleted) entered.complete();
          await release.future;
        };
        stream.addError(StateError('synthetic transport failure'));
        await entered.future.timeout(const Duration(seconds: 2));
        var stopped = false;
        final stop = service.cancelSession(conv.id).then((_) => stopped = true);
        try {
          await pumpEventQueue(times: 30);
          expect(stopped, isFalse);
          release.complete();
          await stop.timeout(const Duration(seconds: 2));
          expect(session.status, StreamingStatus.cancelled);
          expect(service.getSession(conv.id), isNull);
          final stored = await (db.select(
            db.messages,
          )..where((message) => message.id.equals(row.id))).getSingle();
          expect(stored.status, tables.MessageStatus.sent);
        } finally {
          if (!release.isCompleted) release.complete();
          await stop;
          await stream.close();
        }
      },
    );

    test('Stop during finalisation records one cost delta', () async {
      final conv = await insertTestConversation(db, title: 'Finalisation Stop');
      final asst = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: '',
        role: tables.MessageRole.assistant,
        status: tables.MessageStatus.streaming,
      );
      final ctrl = StreamController<StreamingChunk>();
      when(
        () => mockGemini.streamMessage(
          requestIsCurrent: any(named: 'requestIsCurrent'),
          transferPurpose: AiTransferPurpose.chat,
          transferOperation: any(named: 'transferOperation'),
          modelId: any(named: 'modelId'),
          messages: any(named: 'messages'),
          systemPrompt: any(named: 'systemPrompt'),
          temperature: any(named: 'temperature'),
          maxTokens: any(named: 'maxTokens'),
          cancelToken: any(named: 'cancelToken'),
        ),
      ).thenAnswer((_) => ctrl.stream);
      final session = (await service.startStreaming(
        conversationId: conv.id,
        assistantMessageId: asst.id,
        model: const UnifiedModel(
          id: 'gemini-2.5-pro',
          name: 'Qualified synthetic direct route',
          provider: ApiProviderType.google,
        ),
        messages: const [ChatMessage(role: 'user', content: 'hello')],
        userMessage: 'hello',
      ))!;
      ctrl.add(
        StreamingChunk(
          content: 'partial',
          usage: TokenUsage(
            requestStartedAt: DateTime.utc(2026, 10, 1),
            promptTokens: 4,
            completionTokens: 2,
            totalTokens: 6,
          ),
        ),
      );
      await _awaitContent(
        session,
        (c) => c == 'partial',
      ).timeout(const Duration(seconds: 2));
      session.dbBatchTimer?.cancel();
      final flushEntered = Completer<void>();
      final resumeFlush = Completer<void>();
      beforeMessageContentUpdate = () async {
        if (!flushEntered.isCompleted) {
          flushEntered.complete();
          await resumeFlush.future;
        }
      };
      final closed = ctrl.close();
      await flushEntered.future.timeout(const Duration(seconds: 2));
      var stopped = false;
      final stopping = service.cancelSession(conv.id).then((_) {
        stopped = true;
      });
      try {
        await pumpEventQueue(times: 30);
        expect(
          stopped,
          isFalse,
          reason: 'Stop must not credit the actual held final SQL write',
        );
        resumeFlush.complete();
        await stopping.timeout(const Duration(seconds: 2));
        await closed;
      } finally {
        if (!resumeFlush.isCompleted) resumeFlush.complete();
        await stopping;
        await closed;
      }
      expect(await db.select(db.costEvents).get(), hasLength(1));
      expect(session.isComplete, isTrue);
      expect(session.status, StreamingStatus.cancelled);
      // Cost settlement is detached from normal completion; drain its DB work.
      await pumpEventQueue(times: 100);
      final events = await db.select(db.costEvents).get();
      expect(events, hasLength(1));
      expect(events.single.promptTokens, 4);
      expect(events.single.completionTokens, 2);
      expect(events.single.cost, closeTo(0.000025, 1e-12));
      expect(session.usageTracker.totalPromptTokens, 4);
      expect(session.usageTracker.totalCompletionTokens, 2);
    });

    test('cancelled billed generation is persisted', () async {
      final conv = await insertTestConversation(db, title: 'Cancel cost');
      final asst = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: '',
        role: tables.MessageRole.assistant,
        status: tables.MessageStatus.streaming,
      );
      final ctrl = StreamController<StreamingChunk>();
      stubOpenRouterStream(ctrl.stream);
      when(
        () => mockOpenRouter.getGenerationInfo('generation-cancelled'),
      ).thenAnswer(
        (_) async => const GenerationInfo(
          id: 'generation-cancelled',
          totalCost: 0.012,
          model: 'openai/gpt-4o',
        ),
      );

      final session = await service.startStreaming(
        conversationId: conv.id,
        assistantMessageId: asst.id,
        model: testModelGpt4o,
        messages: const [ChatMessage(role: 'user', content: 'stop')],
        userMessage: 'stop',
      );
      ctrl.add(
        const StreamingChunk(
          content: 'partial',
          generationId: 'generation-cancelled',
        ),
      );
      await _awaitContent(session!, (content) => content == 'partial');

      await service.cancelSession(conv.id);

      final events = await db.select(db.costEvents).get();
      expect(events, hasLength(1));
      expect(events.single.generationId, 'generation-cancelled');
      expect(events.single.cost, 0.012);
      await ctrl.close();
    });

    test('terminal background cleanup failure can be retried', () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final background = _MockBackgroundStreamingService();
      final lease = _MockBackgroundStreamingLease();
      when(
        () => background.acquireStreamingLease(
          key: any(named: 'key'),
          userInitiated: true,
          onCancel: any(named: 'onCancel'),
          modelName: any(named: 'modelName'),
          conversationId: any(named: 'conversationId'),
        ),
      ).thenAnswer((_) async => lease);
      var cleanupAttempts = 0;
      when(
        () => lease.release(
          showCompletionNotification: any(named: 'showCompletionNotification'),
          wasSuccessful: any(named: 'wasSuccessful'),
          conversationId: any(named: 'conversationId'),
          messageId: any(named: 'messageId'),
        ),
      ).thenAnswer((_) async {
        cleanupAttempts++;
        if (cleanupAttempts == 1) throw StateError('synthetic cleanup failure');
      });
      final child = ProviderContainer(
        parent: container,
        overrides: [
          backgroundStreamingServiceProvider.overrideWithValue(background),
          chatStreamingServiceProvider.overrideWith((ref) {
            final childService = ChatStreamingService(ref);
            ref.onDispose(childService.dispose);
            return childService;
          }),
        ],
      );
      addTearDown(child.dispose);
      final retryService = child.read(chatStreamingServiceProvider);
      final conversation = await insertTestConversation(db);
      final row = await insertTestMessage(
        db,
        conversationId: conversation.id,
        role: tables.MessageRole.assistant,
        status: tables.MessageStatus.streaming,
      );
      final stream = StreamController<StreamingChunk>();
      stubOpenRouterStream(stream.stream);
      final session = (await retryService.startStreaming(
        conversationId: conversation.id,
        assistantMessageId: row.id,
        model: testModelGpt4o,
        messages: const [
          ChatMessage(role: 'user', content: 'Synthetic cleanup'),
        ],
        userMessage: 'Synthetic cleanup',
      ))!;
      stream.add(const StreamingChunk(content: 'Retained answer'));
      await _awaitContent(session, (text) => text == 'Retained answer');
      await stream.close();
      await expectLater(
        session.joinTerminalCallbacks(),
        throwsA(isA<StateError>()),
      );
      expect(retryService.getSession(conversation.id), same(session));
      expect(
        lines,
        contains(
          allOf(
            contains('event=chat.stream_status.failed'),
            contains('name=dispatch_terminal_callback'),
            contains('errorCode=unknown_chat'),
          ),
        ),
      );
      await retryService.cancelSession(conversation.id);
      expect(cleanupAttempts, 2);
      await session.joinTerminalCallbacks();
      expect(retryService.getSession(conversation.id), isNull);
      final stored = await (db.select(
        db.messages,
      )..where((message) => message.id.equals(row.id))).getSingle();
      expect(stored.status, tables.MessageStatus.sent);
      expect(stored.content, 'Retained answer');
    });

    test(
      'cancel cleanup errors remain departure debt across attempts',
      () async {
        final conv = await insertTestConversation(db, title: 'Test Conv');
        final asst = await insertTestMessage(
          db,
          conversationId: conv.id,
          content: '',
          role: tables.MessageRole.assistant,
          status: tables.MessageStatus.streaming,
        );

        final ctrl = StreamController<StreamingChunk>();
        ctrl.onCancel = () => Future<void>.error(
          StateError('synthetic provider cleanup failure'),
        );
        when(
          () => mockOpenRouter.streamMessage(
            requestIsCurrent: any(named: 'requestIsCurrent'),
            transferPurpose: AiTransferPurpose.chat,
            transferOperation: any(named: 'transferOperation'),
            modelId: any(named: 'modelId'),
            messages: any(named: 'messages'),
            temperature: any(named: 'temperature'),
            maxTokens: any(named: 'maxTokens'),
            reasoningEffort: any(named: 'reasoningEffort'),
            topP: any(named: 'topP'),
            topK: any(named: 'topK'),
            minP: any(named: 'minP'),
            topA: any(named: 'topA'),
            frequencyPenalty: any(named: 'frequencyPenalty'),
            presencePenalty: any(named: 'presencePenalty'),
            repetitionPenalty: any(named: 'repetitionPenalty'),
            seed: any(named: 'seed'),
            stopSequences: any(named: 'stopSequences'),
            supportsImageGeneration: any(named: 'supportsImageGeneration'),
            zdrEnabled: any(named: 'zdrEnabled'),
            webSearchEnabled: any(named: 'webSearchEnabled'),
            webSearchSettings: any(named: 'webSearchSettings'),
            tools: any(named: 'tools'),
            cancelToken: any(named: 'cancelToken'),
          ),
        ).thenAnswer((_) => ctrl.stream);

        final session = await service.startStreaming(
          conversationId: conv.id,
          assistantMessageId: asst.id,
          model: testModelGpt4o,
          messages: const [ChatMessage(role: 'user', content: 'hi')],
          userMessage: 'hi',
        );

        expect(session, isNotNull);
        final cancellation = service.cancelSession(conv.id);
        await expectLater(cancellation, throwsA(isA<StateError>()));
        expect(session!.isCancelled, isTrue);
        expect(session.isComplete, isFalse);
        expect(service.getSession(conv.id), same(session));
        final repeated = service.cancelSession(conv.id);
        expect(repeated, isNot(same(cancellation)));
        await expectLater(repeated, throwsA(isA<StateError>()));
        final barrier = container.read(localDataWorkAdmissionBarrierProvider);
        await expectLater(
          barrier.closeAndWait(),
          throwsA(isA<LocalDataWorkAdmissionCloseException>()),
        );
        expect(service.getSession(conv.id), same(session));
        final stored = await (db.select(
          db.messages,
        )..where((message) => message.id.equals(asst.id))).getSingle();
        expect(stored.status, tables.MessageStatus.streaming);
        await ctrl.close();
      },
    );

    test('overlapping cancels share one cancellation', () async {
      final conv = await insertTestConversation(db, title: 'Overlapping stop');
      final asst = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: '',
        role: tables.MessageRole.assistant,
        status: tables.MessageStatus.streaming,
      );
      final cancelSubscriptionEntered = Completer<void>();
      final releaseCancellation = Completer<void>();
      final ctrl = StreamController<StreamingChunk>();
      ctrl.onCancel = () {
        cancelSubscriptionEntered.complete();
        return releaseCancellation.future;
      };
      stubOpenRouterStream(ctrl.stream);

      final session = await service.startStreaming(
        conversationId: conv.id,
        assistantMessageId: asst.id,
        model: testModelGpt4o,
        messages: const [ChatMessage(role: 'user', content: 'stop twice')],
        userMessage: 'stop twice',
      );
      expect(session, isNotNull);

      final terminalStatuses = <StreamingStatus>[];
      final statusSubscription = session!.statusStream.listen((status) {
        if (status == StreamingStatus.completed ||
            status == StreamingStatus.failed ||
            status == StreamingStatus.cancelled) {
          terminalStatuses.add(status);
        }
      });
      addTearDown(() async {
        await statusSubscription.cancel();
        if (!ctrl.isClosed) await ctrl.close();
      });

      final firstCancel = service.cancelSession(conv.id);
      await cancelSubscriptionEntered.future;
      final secondCancel = service.cancelSession(conv.id);
      await Future<void>.delayed(Duration.zero);
      releaseCancellation.complete();

      await expectLater(Future.wait([firstCancel, secondCancel]), completes);
      await Future<void>.delayed(Duration.zero);

      expect(terminalStatuses, [StreamingStatus.cancelled]);
      expect(deleteMessageCallCount, 1);
    });

    test(
      'provider onError during suspended cancel publishes one terminal',
      () async {
        final conv = await insertTestConversation(
          db,
          title: 'Cancel error race',
        );
        final asst = await insertTestMessage(
          db,
          conversationId: conv.id,
          content: '',
          role: tables.MessageRole.assistant,
          status: tables.MessageStatus.streaming,
        );
        final ctrl = StreamController<StreamingChunk>();
        stubOpenRouterStream(ctrl.stream);

        final session = await service.startStreaming(
          conversationId: conv.id,
          assistantMessageId: asst.id,
          model: testModelGpt4o,
          messages: const [ChatMessage(role: 'user', content: 'race')],
          userMessage: 'race',
        );
        expect(session, isNotNull);

        final terminalStatuses = <StreamingStatus>[];
        final terminalObserved = Completer<void>();
        final statusSubscription = session!.statusStream.listen((status) {
          if (status == StreamingStatus.completed ||
              status == StreamingStatus.failed ||
              status == StreamingStatus.cancelled) {
            terminalStatuses.add(status);
            if (!terminalObserved.isCompleted) terminalObserved.complete();
          }
        });
        addTearDown(() async {
          await statusSubscription.cancel();
          if (!ctrl.isClosed) await ctrl.close();
        });

        ctrl.add(const StreamingChunk(content: 'partial'));
        await _awaitContent(session, (content) => content == 'partial');

        final contentUpdateEntered = Completer<void>();
        final releaseContentUpdate = Completer<void>();
        beforeMessageContentUpdate = () async {
          contentUpdateEntered.complete();
          await releaseContentUpdate.future;
        };

        final cancellation = service.cancelSession(conv.id);
        await contentUpdateEntered.future;
        try {
          ctrl.addError(StateError('synthetic provider error'));
          await pumpEventQueue(times: 30);
          expect(
            terminalStatuses,
            isEmpty,
            reason: 'The owning cancel SQL has not settled',
          );
          releaseContentUpdate.complete();
          await expectLater(cancellation, completes);
          await terminalObserved.future.timeout(const Duration(seconds: 2));
          await Future<void>.delayed(Duration.zero);
          expect(terminalStatuses, hasLength(1));
          expect(terminalStatuses.single, StreamingStatus.cancelled);
          expect(session.isComplete, isTrue);
        } finally {
          if (!releaseContentUpdate.isCompleted) {
            releaseContentUpdate.complete();
          }
          await cancellation;
        }
      },
    );

    test('cancelSession aborts the in-flight provider request and flushes '
        'content and reasoning exactly once', () async {
      final conv = await insertTestConversation(db, title: 'Stop request');
      final asst = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: '',
        role: tables.MessageRole.assistant,
        status: tables.MessageStatus.streaming,
      );
      final ctrl = StreamController<StreamingChunk>();
      stubOpenRouterStream(ctrl.stream);

      final session = await service.startStreaming(
        conversationId: conv.id,
        assistantMessageId: asst.id,
        model: testModelGpt4o,
        messages: const [ChatMessage(role: 'user', content: 'stop me')],
        userMessage: 'stop me',
      );
      expect(session, isNotNull);

      final repo =
          container.read(messageRepositoryProvider)
              as _InterceptingMessageRepository;
      ctrl.add(
        const StreamingChunk(content: 'Par', reasoning: 'weighing options'),
      );
      await _awaitContent(
        session!,
        (content) => content == 'Par',
      ).timeout(const Duration(seconds: 2));
      final contentWritesBeforeCancel = repo.updateContentCallCount;
      final reasoningWritesBeforeCancel = repo.updateThinkingContentCallCount;

      await service.cancelSession(conv.id);

      final tokens = capturedCancelTokens();
      expect(tokens, hasLength(1));
      expect(
        tokens.single?.isCancelled,
        isTrue,
        reason:
            'Stop must abort the provider HTTP request, not just the '
            'Dart subscription',
      );
      expect(
        repo.updateContentCallCount - contentWritesBeforeCancel,
        1,
        reason: 'the terminal content flush must happen exactly once',
      );
      expect(
        repo.updateThinkingContentCallCount - reasoningWritesBeforeCancel,
        1,
        reason: 'reasoning streamed inside the batch window must survive Stop',
      );

      final dbMsg = await repo.getMessage(asst.id);
      expect(dbMsg!.content, 'Par');
      expect(dbMsg.thinkingContent, 'weighing options');
      expect(dbMsg.status, tables.MessageStatus.sent);
      expect(session.isCancelled, isTrue);
      await ctrl.close();
    });

    test('cancel racing normal completion publishes one terminal and '
        'throws nothing', () async {
      final conv = await insertTestConversation(db, title: 'Stop race');
      final asst = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: '',
        role: tables.MessageRole.assistant,
        status: tables.MessageStatus.streaming,
      );
      final ctrl = StreamController<StreamingChunk>();
      stubOpenRouterStream(ctrl.stream);

      final session = await service.startStreaming(
        conversationId: conv.id,
        assistantMessageId: asst.id,
        model: testModelGpt4o,
        messages: const [ChatMessage(role: 'user', content: 'race me')],
        userMessage: 'race me',
      );
      expect(session, isNotNull);

      final terminalStatuses = <StreamingStatus>[];
      final statusSubscription = session!.statusStream.listen((status) {
        if (status != StreamingStatus.streaming) terminalStatuses.add(status);
      });
      addTearDown(statusSubscription.cancel);

      ctrl.add(const StreamingChunk(content: 'done', finishReason: 'stop'));
      final cancellation = service.cancelSession(conv.id);
      await ctrl.close();
      await expectLater(cancellation, completes);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(terminalStatuses, hasLength(1));
    });
  });

  // ── 7. API error 500 + retry produces a fresh session ─────────

  group('API error 500', () {
    test('stream error after generation ID persists billed cost', () async {
      final conv = await insertTestConversation(db, title: 'Error cost');
      final asst = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: '',
        role: tables.MessageRole.assistant,
        status: tables.MessageStatus.streaming,
      );
      stubOpenRouterStream(
        Stream<StreamingChunk>.fromIterable([
          const StreamingChunk(
            content: 'partial',
            generationId: 'generation-error',
          ),
        ]).asyncExpand((chunk) async* {
          yield chunk;
          throw OpenRouterException(
            'internal error',
            code: 'server_error',
            rawMessage: 'server_error',
          );
        }),
      );
      when(
        () => mockOpenRouter.getGenerationInfo('generation-error'),
      ).thenAnswer(
        (_) async => const GenerationInfo(
          id: 'generation-error',
          totalCost: 0.02,
          model: 'openai/gpt-4o',
        ),
      );

      final session = await runStreamAndWait(
        conversationId: conv.id,
        assistantMessageId: asst.id,
        messages: const [ChatMessage(role: 'user', content: 'fail')],
      );

      expect(session!.error, isNotNull);
      final events = await db.select(db.costEvents).get();
      expect(events, hasLength(1));
      expect(events.single.generationId, 'generation-error');
      expect(events.single.cost, 0.02);
    });

    test('stream-level OpenRouterException marks message failed; a '
        'subsequent startStreaming for the same conversation creates '
        'a fresh successful session', () async {
      final conv = await insertTestConversation(db, title: 'Test Conv');
      final asst = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: '',
        role: tables.MessageRole.assistant,
        status: tables.MessageStatus.streaming,
      );

      // First call errors out mid-stream BEFORE yielding content.
      // Second call yields a clean text response.
      var call = 0;
      when(
        () => mockOpenRouter.streamMessage(
          requestIsCurrent: any(named: 'requestIsCurrent'),
          transferPurpose: AiTransferPurpose.chat,
          transferOperation: any(named: 'transferOperation'),
          modelId: any(named: 'modelId'),
          messages: any(named: 'messages'),
          temperature: any(named: 'temperature'),
          maxTokens: any(named: 'maxTokens'),
          reasoningEffort: any(named: 'reasoningEffort'),
          topP: any(named: 'topP'),
          topK: any(named: 'topK'),
          minP: any(named: 'minP'),
          topA: any(named: 'topA'),
          frequencyPenalty: any(named: 'frequencyPenalty'),
          presencePenalty: any(named: 'presencePenalty'),
          repetitionPenalty: any(named: 'repetitionPenalty'),
          seed: any(named: 'seed'),
          stopSequences: any(named: 'stopSequences'),
          supportsImageGeneration: any(named: 'supportsImageGeneration'),
          zdrEnabled: any(named: 'zdrEnabled'),
          webSearchEnabled: any(named: 'webSearchEnabled'),
          webSearchSettings: any(named: 'webSearchSettings'),
          tools: any(named: 'tools'),
          cancelToken: any(named: 'cancelToken'),
        ),
      ).thenAnswer((_) {
        if (call++ == 0) {
          return Stream<StreamingChunk>.error(
            OpenRouterException(
              'internal error',
              code: 'server_error',
              rawMessage: 'server_error',
            ),
          );
        }
        return Stream.fromIterable([
          const StreamingChunk(content: 'recovered', finishReason: 'stop'),
        ]);
      });

      final firstSession = await runStreamAndWait(
        conversationId: conv.id,
        assistantMessageId: asst.id,
        messages: const [ChatMessage(role: 'user', content: 'oops')],
      );

      expect(firstSession, isNotNull);
      expect(firstSession!.error, isNotNull);

      final repo = container.read(messageRepositoryProvider);
      final failedMsg = await repo.getMessage(asst.id);
      expect(failedMsg, isNotNull);
      expect(failedMsg!.status, tables.MessageStatus.failed);

      // Retry: caller creates a new streaming assistant message and
      // invokes startStreaming again with the same conversation.
      final retryAsst = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: '',
        role: tables.MessageRole.assistant,
        status: tables.MessageStatus.streaming,
      );

      final secondSession = await runStreamAndWait(
        conversationId: conv.id,
        assistantMessageId: retryAsst.id,
        messages: const [ChatMessage(role: 'user', content: 'oops')],
      );

      expect(secondSession, isNotNull);
      expect(secondSession!.error, isNull);
      expect(secondSession.isComplete, isTrue);
      expect(secondSession.content, 'recovered');
      // Different session instance from the failed one.
      expect(identical(secondSession, firstSession), isFalse);

      final recoveredMsg = await repo.getMessage(retryAsst.id);
      expect(recoveredMsg!.status, tables.MessageStatus.sent);
      expect(recoveredMsg.content, 'recovered');
    });
  });

  void stubGemini(Stream<StreamingChunk> Function() stream) {
    when(
      () => mockGemini.streamMessage(
        requestIsCurrent: any(named: 'requestIsCurrent'),
        transferPurpose: AiTransferPurpose.chat,
        transferOperation: any(named: 'transferOperation'),
        modelId: any(named: 'modelId'),
        messages: any(named: 'messages'),
        systemPrompt: any(named: 'systemPrompt'),
        temperature: any(named: 'temperature'),
        maxTokens: any(named: 'maxTokens'),
        cancelToken: any(named: 'cancelToken'),
      ),
    ).thenAnswer((_) => stream());
  }

  group('Gemini-direct capacity failover', () {
    GeminiException overloaded() => GeminiException(
      'Google Gemini returned 503',
      code: 'service_error',
      statusCode: 503,
      rejectedBeforeOutput: true,
    );

    Stream<StreamingChunk> openRouterCall() => mockOpenRouter.streamMessage(
      requestIsCurrent: any(named: 'requestIsCurrent'),
      transferPurpose: AiTransferPurpose.chat,
      transferOperation: any(named: 'transferOperation'),
      modelId: captureAny(named: 'modelId'),
      messages: any(named: 'messages'),
      temperature: any(named: 'temperature'),
      maxTokens: any(named: 'maxTokens'),
      reasoningEffort: any(named: 'reasoningEffort'),
      topP: any(named: 'topP'),
      topK: any(named: 'topK'),
      minP: any(named: 'minP'),
      topA: any(named: 'topA'),
      frequencyPenalty: any(named: 'frequencyPenalty'),
      presencePenalty: any(named: 'presencePenalty'),
      repetitionPenalty: any(named: 'repetitionPenalty'),
      seed: any(named: 'seed'),
      stopSequences: any(named: 'stopSequences'),
      supportsImageGeneration: any(named: 'supportsImageGeneration'),
      zdrEnabled: any(named: 'zdrEnabled'),
      webSearchEnabled: any(named: 'webSearchEnabled'),
      webSearchSettings: any(named: 'webSearchSettings'),
      tools: any(named: 'tools'),
      cancelToken: any(named: 'cancelToken'),
    );

    const googleUnavailable =
        'Google Gemini returned 503: the service is busy or temporarily '
        'unavailable. Please try again in a moment.';

    Future<({StreamingSession session, int messageId})> send({
      UnifiedModel model = testModelGemini,
    }) async {
      final conv = await insertTestConversation(db, title: 'Failover');
      final asst = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: '',
        role: tables.MessageRole.assistant,
        status: tables.MessageStatus.streaming,
        modelId: model.id,
      );
      final session = await runStreamAndWait(
        conversationId: conv.id,
        assistantMessageId: asst.id,
        messages: const [ChatMessage(role: 'user', content: 'hello')],
        model: model,
      );
      await pumpEventQueue(times: 50);
      return (session: session!, messageId: asst.id);
    }

    _RecordingBudgetNotifier budget() =>
        container.read(budgetProvider.notifier) as _RecordingBudgetNotifier;

    test(
      'a refused OpenRouter twin releases its own hold after Gemini',
      () async {
        final unrelated = (await budget().reserveGenerationAdmission(
          identity: const LocalDataIdentity.guest(),
          provider: ApiProviderType.openRouter,
          modelId: testModelGpt4o.id,
        ))!;
        await unrelated.dispatch();
        stubGemini(() => Stream.error(overloaded()));
        final refusal = await parseOpenRouterRefusal(
          ResponseBody.fromString(
            '{"error":{"code":503,"message":"No providers"}}',
            503,
          ),
        );
        stubOpenRouterStream(Stream.error(refusal));

        final sent = await send();

        expect(sent.session.failoverModel?.id, 'google/gemini-2.0-flash');
        expect(budget().dispatchedAdmissions, [
          unrelated.reservationId,
          'test-admission:1',
          'test-admission:2',
        ]);
        expect(budget().releasedAdmissions, [
          'test-admission:1',
          'test-admission:2',
        ]);
        expect(budget().reservations, {unrelated.reservationId: null});
      },
    );

    test('answers through the OpenRouter twin under its own hold', () async {
      stubGemini(() => Stream.error(overloaded()));
      stubSingleGenerationStream('gen-failover');
      when(() => mockOpenRouter.getGenerationInfo('gen-failover')).thenAnswer(
        (_) async => const GenerationInfo(
          id: 'gen-failover',
          totalCost: 0.01,
          model: 'google/gemini-2.0-flash',
        ),
      );

      final sent = await send();

      expect(sent.session.error, isNull);
      expect(sent.session.content, 'done');
      expect(verify(openRouterCall).captured, ['google/gemini-2.0-flash']);
      expect(sent.session.failoverModel?.id, 'google/gemini-2.0-flash');
      // Google's hold and the OpenRouter hold were each durably dispatched.
      expect(budget().dispatchedAdmissions, [
        'test-admission:0',
        'test-admission:1',
      ]);
      List<CostEvent> events = const [];
      for (var poll = 0; poll < 50 && events.isEmpty; poll++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        events = await db.select(db.costEvents).get();
      }
      // Cost follows the provider that answered; Google's unbilled refusal
      // leaves nothing behind.
      expect(events.single.generationId, 'gen-failover');
      expect(events.single.cost, 0.01);
      expect(budget().reservations, isEmpty);

      final message = await container
          .read(messageRepositoryProvider)
          .getMessage(sent.messageId);
      expect(message!.status, tables.MessageStatus.sent);
      expect(jsonDecode(message.requestMetadata!), {
        'providerFailover': {
          'from': 'google',
          'to': 'openRouter',
          'modelId': 'google/gemini-2.0-flash',
        },
      });
    });

    test('without an OpenRouter key the Google error names Google', () async {
      when(
        () => mockSecureStorage.getApiKey(ApiProvider.openRouter),
      ).thenAnswer((_) async => null);
      stubGemini(() => Stream.error(overloaded()));

      final sent = await send();

      verifyNever(openRouterCall);
      expect(sent.session.error, googleUnavailable);
      expect(sent.session.failoverModel, isNull);
      // The dispatched Google hold is released: no unknown cost lingers.
      expect(budget().dispatchedAdmissions, ['test-admission:0']);
      expect(budget().reservations, isEmpty);
      expect(await db.select(db.costEvents).get(), isEmpty);
      final message = await container
          .read(messageRepositoryProvider)
          .getMessage(sent.messageId);
      expect(message!.status, tables.MessageStatus.failed);
      expect(message.requestMetadata, isNull);
    });

    test(
      'a model missing from the OpenRouter catalog does not fail over',
      () async {
        stubGemini(() => Stream.error(overloaded()));

        final sent = await send(
          model: const UnifiedModel(
            id: 'gemini-9.9-unlisted',
            name: 'Unlisted',
            provider: ApiProviderType.google,
          ),
        );

        verifyNever(openRouterCall);
        expect(sent.session.error, googleUnavailable);
        expect(budget().reservations, isEmpty);
      },
    );

    test('a refused OpenRouter transfer sends nothing and releases '
        'both holds', () async {
      stubGemini(() => Stream.error(overloaded()));
      stubOpenRouterStream(
        Stream.error(
          const AiTransferAdmissionException(
            AiTransferAdmissionFailure.permissionRequired,
          ),
        ),
      );

      final sent = await send();

      expect(verify(openRouterCall).captured, ['google/gemini-2.0-flash']);
      expect(sent.session.error, googleUnavailable);
      expect(sent.session.failoverModel, isNull);
      expect(budget().dispatchedAdmissions, hasLength(2));
      expect(budget().reservations, isEmpty);
      expect(await db.select(db.costEvents).get(), isEmpty);
      final message = await container
          .read(messageRepositoryProvider)
          .getMessage(sent.messageId);
      expect(message!.requestMetadata, isNull);
    });

    test('Stop during the failover reply aborts it at once', () async {
      stubGemini(() => Stream.error(overloaded()));
      final dispatched = Completer<CancelToken>();
      final reply = StreamController<StreamingChunk>();
      addTearDown(reply.close);
      when(openRouterCall).thenAnswer((invocation) {
        dispatched.complete(
          invocation.namedArguments[#cancelToken] as CancelToken,
        );
        return reply.stream;
      });
      final conv = await insertTestConversation(db, title: 'Stop failover');
      final asst = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: '',
        role: tables.MessageRole.assistant,
        status: tables.MessageStatus.streaming,
      );
      await service.startStreaming(
        conversationId: conv.id,
        assistantMessageId: asst.id,
        model: testModelGemini,
        messages: const [ChatMessage(role: 'user', content: 'hello')],
        userMessage: 'hello',
      );
      final token = await dispatched.future.timeout(const Duration(seconds: 5));

      // The reply never answers; Stop must not wait for it.
      await service.cancelSession(conv.id).timeout(const Duration(seconds: 5));

      expect(token.isCancelled, isTrue);
    });

    test('no failover once Google has streamed output', () async {
      stubGemini(
        () => Stream<StreamingChunk>.multi((controller) {
          controller
            ..add(const StreamingChunk(content: 'partial'))
            ..addError(overloaded())
            ..close();
        }),
      );

      final sent = await send();

      verifyNever(openRouterCall);
      expect(sent.session.content, 'partial');
      expect(sent.session.error, googleUnavailable);
    });

    group('a Google rate limit (429)', () {
      GeminiException rateLimited({Duration? retryAfter}) => GeminiException(
        'Google Gemini returned 429',
        code: 'rate_limit',
        statusCode: 429,
        retryAfter: retryAfter,
        rejectedBeforeOutput: true,
      );

      const tooManyRequests =
          'Google Gemini returned 429: too many requests, or the quota of '
          'your API key is used up.';
      const nextStep =
          'switch to another model, or check the plan and quota of your '
          'Google Gemini API key.';

      setUp(() {
        when(
          () => mockSecureStorage.getApiKey(ApiProvider.openRouter),
        ).thenAnswer((_) async => null);
      });

      for (final (retryAfter, wait) in [
        (const Duration(seconds: 45), '45 seconds'),
        (const Duration(milliseconds: 44200), '45 seconds'),
        (const Duration(seconds: 90), '2 minutes'),
      ]) {
        test('with Retry-After ${retryAfter.inMilliseconds} ms says to wait '
            'about $wait and what to do next', () async {
          stubGemini(() => Stream.error(rateLimited(retryAfter: retryAfter)));

          final sent = await send();

          verifyNever(openRouterCall);
          expect(
            sent.session.error,
            '$tooManyRequests Expected wait: about $wait. Then try again, '
            '$nextStep',
          );
        });
      }

      for (final retryAfter in [
        null,
        Duration.zero,
        GeminiException.waitPastDuration,
      ]) {
        test('with Retry-After $retryAfter gives the advice without '
            'a wait', () async {
          stubGemini(() => Stream.error(rateLimited(retryAfter: retryAfter)));

          final sent = await send();

          expect(
            sent.session.error,
            '$tooManyRequests Wait a moment and try again, $nextStep',
          );
        });
      }

      test('sending again starts a fresh Google request', () async {
        var requests = 0;
        stubGemini(() {
          if (requests++ == 0) {
            return Stream.error(
              rateLimited(retryAfter: const Duration(seconds: 45)),
            );
          }
          return Stream.fromIterable(const [
            StreamingChunk(content: 'recovered', finishReason: 'stop'),
          ]);
        });

        final first = await send();
        expect(first.session.error, startsWith(tooManyRequests));
        expect(requests, 1);

        // The person sends the same message again in the same chat.
        final retryAsst = await insertTestMessage(
          db,
          conversationId: first.session.conversationId,
          content: '',
          role: tables.MessageRole.assistant,
          status: tables.MessageStatus.streaming,
          modelId: testModelGemini.id,
        );
        final second = await runStreamAndWait(
          conversationId: first.session.conversationId,
          assistantMessageId: retryAsst.id,
          messages: const [ChatMessage(role: 'user', content: 'hello')],
          model: testModelGemini,
        );

        expect(requests, 2);
        expect(second!.error, isNull);
        expect(second.content, 'recovered');
      });
    });
  });

  group('direct-provider access denial', () {
    test(
      'an SSE key refusal after HTTP success retains the key message',
      () async {
        final frame = {
          'error': {
            'code': 403,
            'type': 'authentication_error',
            'message': 'Invalid API key',
          },
        };
        stubOpenRouterStream(
          Stream.value(
            frame,
          ).map((value) => OpenRouterResponseDecoder().decode(value)!),
        );
        final conv = await insertTestConversation(db, title: 'Key refusal');
        final row = await insertTestMessage(
          db,
          conversationId: conv.id,
          content: '',
          role: tables.MessageRole.assistant,
          status: tables.MessageStatus.streaming,
        );
        final session = await runStreamAndWait(
          conversationId: conv.id,
          assistantMessageId: row.id,
          messages: const [ChatMessage(role: 'user', content: 'hello')],
          model: testModelGpt4o,
        );
        expect(
          session!.error,
          'Invalid API key. Please check your API key in settings.',
        );
      },
    );

    for (final model in [testModelGpt4o, testModelGemini]) {
      for (final (status, keyRejected) in [
        (403, false),
        (403, true),
        (401, true),
      ]) {
        test(
          '${model.provider.name} HTTP $status with key refused: $keyRejected',
          () async {
            final platform =
                TestWidgetsFlutterBinding.instance.platformDispatcher;
            platform.localesTestValue = const [Locale('en')];
            addTearDown(platform.clearLocalesTestValue);
            SharedPreferences.setMockInitialValues({});
            addTearDown(() => SharedPreferences.setMockInitialValues({}));
            await container
                .read(localeProvider.notifier)
                .setLocale(const Locale('de'));

            final routerError = !keyRejected
                ? OpenRouterHttpAccessDenied(
                    rawMessage: 'Synthetic rejection',
                    retryAfter: null,
                  )
                : OpenRouterException(
                    'Synthetic rejection',
                    code: ApiErrorCode.authError,
                    statusCode: status,
                    credentialRejected: keyRejected,
                  );
            final geminiError = !keyRejected
                ? GeminiHttpAccessDenied()
                : GeminiException(
                    'Synthetic rejection',
                    code: 'auth_error',
                    statusCode: status,
                    credentialRejected: keyRejected,
                  );
            final isGemini = model.provider == ApiProviderType.google;
            if (isGemini) {
              stubGemini(() => Stream<StreamingChunk>.error(geminiError));
            } else {
              stubOpenRouterStream(Stream<StreamingChunk>.error(routerError));
            }

            final conv = await insertTestConversation(db, title: 'Denied');
            final asst = await insertTestMessage(
              db,
              conversationId: conv.id,
              content: '',
              role: tables.MessageRole.assistant,
              status: tables.MessageStatus.streaming,
            );
            final session = await runStreamAndWait(
              conversationId: conv.id,
              assistantMessageId: asst.id,
              messages: const [ChatMessage(role: 'user', content: 'hello')],
              model: model,
            );

            final existingCopy = isGemini
                ? 'Invalid Google API key. Please check your settings.'
                : 'Invalid API key. Please check your API key in settings.';
            expect(
              session!.error,
              keyRejected
                  ? existingCopy
                  : lookupAppLocalizations(const Locale('de')).runtimeFault403,
            );
            expect(
              isGemini ? geminiError.userMessage : routerError.userMessage,
              existingCopy,
            );
          },
        );
      }
    }
  });

  group('Gemini stream errors', () {
    test(
      'uses the provider user message and marks the message failed',
      () async {
        final conv = await insertTestConversation(db, title: 'Test Conv');
        final asst = await insertTestMessage(
          db,
          conversationId: conv.id,
          content: '',
          role: tables.MessageRole.assistant,
          status: tables.MessageStatus.streaming,
        );

        when(
          () => mockGemini.streamMessage(
            requestIsCurrent: any(named: 'requestIsCurrent'),
            transferPurpose: AiTransferPurpose.chat,
            transferOperation: any(named: 'transferOperation'),
            modelId: any(named: 'modelId'),
            messages: any(named: 'messages'),
            systemPrompt: any(named: 'systemPrompt'),
            temperature: any(named: 'temperature'),
            maxTokens: any(named: 'maxTokens'),
            cancelToken: any(named: 'cancelToken'),
          ),
        ).thenAnswer(
          (_) => Stream<StreamingChunk>.error(
            GeminiException(
              'Network error: connection failed',
              code: 'network_error',
            ),
          ),
        );

        final session = await runStreamAndWait(
          conversationId: conv.id,
          assistantMessageId: asst.id,
          messages: const [ChatMessage(role: 'user', content: 'hello')],
          model: testModelGemini,
        );

        expect(session, isNotNull);
        expect(session!.error, 'Network error. Please check your connection.');
        expect(session.isComplete, isTrue);

        final repo = container.read(messageRepositoryProvider);
        final failedMessage = await repo.getMessage(asst.id);
        expect(failedMessage, isNotNull);
        expect(failedMessage!.status, tables.MessageStatus.failed);
      },
    );
  });

  test('free-tier completion records proxy-reported usage cost', () async {
    testIsFreeTier = true;
    when(
      () => mockSecureStorage.getApiKey(ApiProvider.openRouter),
    ).thenAnswer((_) async => null);
    final conv = await insertTestConversation(db, title: 'Free-tier cost');
    final asst = await insertTestMessage(
      db,
      conversationId: conv.id,
      content: '',
      role: tables.MessageRole.assistant,
      status: tables.MessageStatus.streaming,
      modelId: testModelGpt4o.id,
    );
    stubOpenRouterStream(
      Stream.value(
        const StreamingChunk(
          content: 'free response',
          generationId: 'generation-free-tier',
          usage: TokenUsage(
            promptTokens: 12,
            completionTokens: 3,
            totalTokens: 15,
            cost: 0.0004,
          ),
          finishReason: 'stop',
        ),
      ),
    );

    await runStreamAndWait(
      conversationId: conv.id,
      assistantMessageId: asst.id,
      messages: const [ChatMessage(role: 'user', content: 'hello')],
    );

    final events = await db.select(db.costEvents).get();
    expect(events, hasLength(1));
    expect(events.single.generationId, 'generation-free-tier');
    expect(events.single.apiKeyHash, 'free_tier');
    expect(events.single.cost, 0.0004);
    expect(events.single.promptTokens, 12);
    expect(events.single.completionTokens, 3);
    verifyNever(() => mockOpenRouter.getGenerationInfo('generation-free-tier'));
  });

  test(
    'direct OpenAI preserves images on initial and follow-up streams',
    () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'chat_openai_image_',
      );
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });
      final image = File('${tempDir.path}/photo.png');
      await image.writeAsBytes([1, 2, 3, 4]);
      final conv = await insertTestConversation(db, title: 'Direct image');
      final user = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: 'describe this',
        role: tables.MessageRole.user,
      );
      await container
          .read(attachmentRepositoryProvider)
          .createAttachment(
            messageId: user.id,
            filePath: image.path,
            fileName: 'photo.png',
            type: tables.AttachmentType.image,
            fileSize: await image.length(),
            mimeType: 'image/png',
          );
      final asst = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: '',
        role: tables.MessageRole.assistant,
        status: tables.MessageStatus.streaming,
      );
      final captured = <List<OpenAIChatMessage>>[];
      when(
        () => mockOpenAI.streamMessage(
          requestIsCurrent: any(named: 'requestIsCurrent'),
          transferPurpose: AiTransferPurpose.chat,
          transferOperation: any(named: 'transferOperation'),
          modelId: any(named: 'modelId'),
          messages: any(named: 'messages'),
          temperature: any(named: 'temperature'),
          maxTokens: any(named: 'maxTokens'),
          reasoningEffort: any(named: 'reasoningEffort'),
          cancelToken: any(named: 'cancelToken'),
        ),
      ).thenAnswer((invocation) {
        captured.add(
          invocation.namedArguments[#messages] as List<OpenAIChatMessage>,
        );
        return captured.length == 1
            ? Stream.value(const StreamingChunk(finishReason: 'stop'))
            : Stream.value(
                const StreamingChunk(content: 'done', finishReason: 'stop'),
              );
      });

      final session = await runStreamAndWait(
        conversationId: conv.id,
        assistantMessageId: asst.id,
        messages: const [
          ChatMessage(
            role: 'user',
            content: 'describe this',
            images: [
              ImageAttachment(base64Data: 'AQIDBA==', mimeType: 'image/png'),
            ],
          ),
        ],
        model: testModelOpenAI,
        tools: const [],
      );

      expect(session, isNotNull);
      expect(session!.error, isNull);
      expect(captured, hasLength(2));
      for (final request in captured) {
        final content = request.last.toJson()['content'] as List;
        expect(
          content.where((part) => part['type'] == 'image_url'),
          hasLength(1),
        );
      }
    },
  );

  test(
    'direct Gemini stream records qualified per-request standard generation cost',
    () async {
      final conv = await insertTestConversation(db, title: 'Direct cost');
      final asst = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: '',
        role: tables.MessageRole.assistant,
        status: tables.MessageStatus.streaming,
      );
      when(
        () => mockGemini.streamMessage(
          requestIsCurrent: any(named: 'requestIsCurrent'),
          transferPurpose: AiTransferPurpose.chat,
          transferOperation: any(named: 'transferOperation'),
          modelId: any(named: 'modelId'),
          messages: any(named: 'messages'),
          systemPrompt: any(named: 'systemPrompt'),
          temperature: any(named: 'temperature'),
          maxTokens: any(named: 'maxTokens'),
          cancelToken: any(named: 'cancelToken'),
        ),
      ).thenAnswer(
        (_) => Stream.value(
          StreamingChunk(
            content: 'direct',
            usage: TokenUsage(
              requestStartedAt: DateTime.utc(2026, 10, 1),
              promptTokens: 4,
              completionTokens: 2,
              totalTokens: 6,
            ),
            finishReason: 'stop',
          ),
        ),
      );

      await runStreamAndWait(
        conversationId: conv.id,
        assistantMessageId: asst.id,
        messages: const [ChatMessage(role: 'user', content: 'hello')],
        model: const UnifiedModel(
          id: 'gemini-2.5-pro',
          name: 'Qualified synthetic direct route',
          provider: ApiProviderType.google,
        ),
      );

      final events = await db.select(db.costEvents).get();
      expect(events, hasLength(1));
      expect(events.single.modelId, 'gemini-2.5-pro');
      expect(events.single.cost, closeTo(0.000025, 1e-12));
      expect(events.single.promptTokens, 4);
      expect(events.single.completionTokens, 2);
      // OpenRouter's `/generation` knows nothing about a Google generation.
      verifyNever(() => mockOpenRouter.getGenerationInfo(any()));
      await service.cancelSession(conv.id);
      expect(await db.select(db.costEvents).get(), hasLength(1));
    },
  );

  for (final tariff in [
    (
      label: 'context tier belongs to each 120K generation',
      id: 'gemini-2.5-pro',
      prompt: 120000,
      completion: 100,
      first: DateTime.utc(2026, 10, 1),
      second: DateTime.utc(2026, 10, 1),
      costs: [0.151, 0.151],
    ),
    (
      label: 'promotion belongs to each dispatch date',
      id: 'gemini-3.8-flash',
      prompt: 1000,
      completion: 200,
      first: DateTime.utc(2026, 12, 31, 23, 59),
      second: DateTime.utc(2027, 1, 1),
      costs: [0.0015, 0.003],
    ),
  ]) {
    test('real direct recorder and ledger: ${tariff.label}', () async {
      testRealBudget = true;
      when(
        () => mockSecureStorage.localDataIdentity,
      ).thenReturn(const LocalDataIdentity.guest());
      final journal = <String, String>{};
      when(
        () => mockSecureStorage.read(any()),
      ).thenAnswer((call) async => journal[call.positionalArguments[0]]);
      when(() => mockSecureStorage.write(any(), any())).thenAnswer((
        call,
      ) async {
        journal[call.positionalArguments[0] as String] =
            call.positionalArguments[1] as String;
      });
      await container
          .read(budgetProvider.notifier)
          .updateSettings(
            const BudgetSettings(dailyLimit: 10, blockOnExceed: true),
          );
      var requests = 0;
      when(
        () => mockGemini.streamMessage(
          requestIsCurrent: any(named: 'requestIsCurrent'),
          transferPurpose: AiTransferPurpose.chat,
          transferOperation: any(named: 'transferOperation'),
          modelId: any(named: 'modelId'),
          messages: any(named: 'messages'),
          systemPrompt: any(named: 'systemPrompt'),
          temperature: any(named: 'temperature'),
          maxTokens: any(named: 'maxTokens'),
          cancelToken: any(named: 'cancelToken'),
        ),
      ).thenAnswer((_) {
        final number = requests++;
        return Stream.value(
          StreamingChunk(
            content: number == 0 ? null : 'Synthetic final answer',
            usage: TokenUsage(
              promptTokens: tariff.prompt,
              completionTokens: tariff.completion,
              totalTokens: tariff.prompt + tariff.completion,
              requestStartedAt: number == 0 ? tariff.first : tariff.second,
            ),
            finishReason: 'stop',
          ),
        );
      });
      final conversation = await insertTestConversation(db);
      final assistant = await insertTestMessage(
        db,
        conversationId: conversation.id,
        content: '',
        role: tables.MessageRole.assistant,
        status: tables.MessageStatus.streaming,
      );
      final model = UnifiedModel(
        id: tariff.id,
        name: 'Synthetic verified tariff',
        provider: ApiProviderType.google,
      );
      final session = await runStreamAndWait(
        conversationId: conversation.id,
        assistantMessageId: assistant.id,
        messages: const [
          ChatMessage(role: 'user', content: 'Synthetic request'),
        ],
        model: model,
        // An enabled tool loop retries a stripped empty provider response.
        // Keep two actual dispatches so each usage record settles separately.
        tools: const [],
      );
      expect(session!.error, isNull);
      expect(requests, 2);
      final events = await costEventsWhen((rows) => rows.length == 2);
      expect(events.map((event) => event.generationId).toSet(), hasLength(2));
      for (var index = 0; index < events.length; index++) {
        expect(events[index].promptTokens, tariff.prompt);
        expect(events[index].completionTokens, tariff.completion);
        expect(events[index].cost, closeTo(tariff.costs[index], 1e-12));
        expect(events[index].modelId, tariff.id);
      }
      final beforeIds = events.map((event) => event.generationId).toSet();
      await service.cancelSession(conversation.id);
      final after = await db.select(db.costEvents).get();
      expect(after.map((event) => event.generationId).toSet(), beforeIds);
      expect(after, hasLength(2));
      final holds = container
          .read(costReservationLedgerProvider)
          .totals(db.localDataIdentity, DateTime.now());
      expect(holds.daily, 0);
      expect(holds.unpricedDaily, isFalse);
      verifyNever(() => mockOpenRouter.getGenerationInfo(any()));
    });
  }

  test('direct OpenAI settles from its own usage and never asks OpenRouter '
      'for the bill', () async {
    const direct = UnifiedModel(
      id: 'gpt-4.1-mini',
      name: 'GPT-4.1 mini (Direct)',
      provider: ApiProviderType.openAi,
    );
    final conv = await insertTestConversation(db, title: 'Direct OpenAI');
    final asst = await insertTestMessage(
      db,
      conversationId: conv.id,
      content: '',
      role: tables.MessageRole.assistant,
      status: tables.MessageStatus.streaming,
    );
    when(
      () => mockOpenAI.streamMessage(
        requestIsCurrent: any(named: 'requestIsCurrent'),
        transferPurpose: AiTransferPurpose.chat,
        transferOperation: any(named: 'transferOperation'),
        modelId: any(named: 'modelId'),
        messages: any(named: 'messages'),
        temperature: any(named: 'temperature'),
        maxTokens: any(named: 'maxTokens'),
        reasoningEffort: any(named: 'reasoningEffort'),
        cancelToken: any(named: 'cancelToken'),
      ),
    ).thenAnswer(
      (_) => Stream.value(
        const StreamingChunk(
          content: 'direct',
          generationId: 'chatcmpl-direct',
          usage: TokenUsage(
            promptTokens: 1000,
            completionTokens: 200,
            totalTokens: 1200,
          ),
          finishReason: 'stop',
        ),
      ),
    );

    await runStreamAndWait(
      conversationId: conv.id,
      assistantMessageId: asst.id,
      messages: const [ChatMessage(role: 'user', content: 'hello')],
      model: direct,
    );

    final events = await costEventsWhen((events) => events.isNotEmpty);
    expect(events, hasLength(1));
    // Keyed by the send's own settlement key, not an OpenRouter generation.
    expect(events.single.generationId, isNotNull);
    expect(events.single.modelId, direct.id);
    // 1000 * $0.40/1M + 200 * $1.60/1M, from the OpenRouter catalog twin.
    expect(events.single.cost, closeTo(0.00072, 1e-12));
    expect(
      events.single.apiKeyHash,
      hashApiKeyForCostBucket(bucket: 'direct_openAi', apiKey: 'test-key'),
    );
    verifyNever(() => mockOpenRouter.getGenerationInfo(any()));
  });

  test('direct Gemini without a loaded OpenRouter twin is priced from the '
      'bundled table and settles without degrading', () async {
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    const flash = UnifiedModel(
      id: 'gemini-3.8-flash',
      name: 'Gemini 3.8 Flash',
      provider: ApiProviderType.google,
    );
    final conv = await insertTestConversation(db, title: 'Bundled price');
    final asst = await insertTestMessage(
      db,
      conversationId: conv.id,
      content: '',
      role: tables.MessageRole.assistant,
      status: tables.MessageStatus.streaming,
      modelId: flash.id,
    );
    when(
      () => mockGemini.streamMessage(
        requestIsCurrent: any(named: 'requestIsCurrent'),
        transferPurpose: AiTransferPurpose.chat,
        transferOperation: any(named: 'transferOperation'),
        modelId: any(named: 'modelId'),
        messages: any(named: 'messages'),
        systemPrompt: any(named: 'systemPrompt'),
        temperature: any(named: 'temperature'),
        maxTokens: any(named: 'maxTokens'),
        cancelToken: any(named: 'cancelToken'),
      ),
    ).thenAnswer(
      (_) => Stream.value(
        StreamingChunk(
          content: 'direct',
          usage: TokenUsage(
            requestStartedAt: DateTime.utc(2026, 10, 1),
            promptTokens: 1000,
            completionTokens: 200,
            totalTokens: 1200,
          ),
          finishReason: 'stop',
        ),
      ),
    );

    await runStreamAndWait(
      conversationId: conv.id,
      assistantMessageId: asst.id,
      messages: const [ChatMessage(role: 'user', content: 'hello')],
      model: flash,
    );

    final events = await db.select(db.costEvents).get();
    expect(events, hasLength(1));
    expect(events.single.modelId, flash.id);
    // 1000 * $0.75/1M + 200 * $3.75/1M.
    expect(events.single.cost, closeTo(0.0015, 1e-12));
    expect(events.single.promptTokens, 1000);
    expect(events.single.completionTokens, 200);
    expect(
      lines.where(
        (line) =>
            line.contains('direct_usage_unavailable') ||
            line.contains('pricing_unavailable'),
      ),
      isEmpty,
    );
  });

  // ── System prompt passthrough ─

  /// Test scope:
  ///   chat_streaming_service.dart does NOT internally merge a user
  ///   a system message; the caller provides it. This test verifies
  ///   that ChatStreamingService passes the caller-supplied system
  ///   message through verbatim.
  group('system prompt passthrough', () {
    test('caller-supplied system message reaches the outbound request '
        'list verbatim AND is cached on the session for re-streams', () async {
      final conv = await insertTestConversation(db, title: 'Test Conv');
      final asst = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: '',
        role: tables.MessageRole.assistant,
        status: tables.MessageStatus.streaming,
      );

      const systemContent = 'You are a helpful assistant.';

      when(
        () => mockOpenRouter.streamMessage(
          requestIsCurrent: any(named: 'requestIsCurrent'),
          transferPurpose: AiTransferPurpose.chat,
          transferOperation: any(named: 'transferOperation'),
          modelId: any(named: 'modelId'),
          messages: any(named: 'messages'),
          temperature: any(named: 'temperature'),
          maxTokens: any(named: 'maxTokens'),
          reasoningEffort: any(named: 'reasoningEffort'),
          topP: any(named: 'topP'),
          topK: any(named: 'topK'),
          minP: any(named: 'minP'),
          topA: any(named: 'topA'),
          frequencyPenalty: any(named: 'frequencyPenalty'),
          presencePenalty: any(named: 'presencePenalty'),
          repetitionPenalty: any(named: 'repetitionPenalty'),
          seed: any(named: 'seed'),
          stopSequences: any(named: 'stopSequences'),
          supportsImageGeneration: any(named: 'supportsImageGeneration'),
          zdrEnabled: any(named: 'zdrEnabled'),
          webSearchEnabled: any(named: 'webSearchEnabled'),
          webSearchSettings: any(named: 'webSearchSettings'),
          tools: any(named: 'tools'),
          cancelToken: any(named: 'cancelToken'),
        ),
      ).thenAnswer(
        (_) => Stream.fromIterable([
          const StreamingChunk(content: 'ok', finishReason: 'stop'),
        ]),
      );

      final session = await runStreamAndWait(
        conversationId: conv.id,
        assistantMessageId: asst.id,
        messages: const [
          ChatMessage(role: 'system', content: systemContent),
          ChatMessage(role: 'user', content: 'do a thing'),
        ],
      );

      // Capture the messages argument passed to streamMessage.
      final captured = verify(
        () => mockOpenRouter.streamMessage(
          requestIsCurrent: any(named: 'requestIsCurrent'),
          transferPurpose: AiTransferPurpose.chat,
          transferOperation: any(named: 'transferOperation'),
          modelId: any(named: 'modelId'),
          messages: captureAny(named: 'messages'),
          temperature: any(named: 'temperature'),
          maxTokens: any(named: 'maxTokens'),
          reasoningEffort: any(named: 'reasoningEffort'),
          topP: any(named: 'topP'),
          topK: any(named: 'topK'),
          minP: any(named: 'minP'),
          topA: any(named: 'topA'),
          frequencyPenalty: any(named: 'frequencyPenalty'),
          presencePenalty: any(named: 'presencePenalty'),
          repetitionPenalty: any(named: 'repetitionPenalty'),
          seed: any(named: 'seed'),
          stopSequences: any(named: 'stopSequences'),
          supportsImageGeneration: any(named: 'supportsImageGeneration'),
          zdrEnabled: any(named: 'zdrEnabled'),
          webSearchEnabled: any(named: 'webSearchEnabled'),
          webSearchSettings: any(named: 'webSearchSettings'),
          tools: any(named: 'tools'),
          cancelToken: any(named: 'cancelToken'),
        ),
      ).captured;
      expect(captured, hasLength(1));
      final outbound = captured.single as List<ChatMessage>;
      expect(outbound.first.role, 'system');
      expect(outbound.first.content, systemContent);

      // The service stashes the system message on the session for
      // tool-loop re-stream use (chat_streaming_service.dart:207-213).
      expect(session, isNotNull);
      expect(session!.systemPromptMessage, isNotNull);
      expect(session.systemPromptMessage!.role, 'system');
      expect(session.systemPromptMessage!.content, systemContent);
    });
  });

  // ── 9. Rich chunk fields ──────────────────────────────────────

  group('rich chunk', () {
    test('single chunk with content + reasoning + citations + token '
        'usage is processed and persisted correctly', () async {
      final conv = await insertTestConversation(db, title: 'Test Conv');
      final asst = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: '',
        role: tables.MessageRole.assistant,
        status: tables.MessageStatus.streaming,
      );

      when(
        () => mockOpenRouter.streamMessage(
          requestIsCurrent: any(named: 'requestIsCurrent'),
          transferPurpose: AiTransferPurpose.chat,
          transferOperation: any(named: 'transferOperation'),
          modelId: any(named: 'modelId'),
          messages: any(named: 'messages'),
          temperature: any(named: 'temperature'),
          maxTokens: any(named: 'maxTokens'),
          reasoningEffort: any(named: 'reasoningEffort'),
          topP: any(named: 'topP'),
          topK: any(named: 'topK'),
          minP: any(named: 'minP'),
          topA: any(named: 'topA'),
          frequencyPenalty: any(named: 'frequencyPenalty'),
          presencePenalty: any(named: 'presencePenalty'),
          repetitionPenalty: any(named: 'repetitionPenalty'),
          seed: any(named: 'seed'),
          stopSequences: any(named: 'stopSequences'),
          supportsImageGeneration: any(named: 'supportsImageGeneration'),
          zdrEnabled: any(named: 'zdrEnabled'),
          webSearchEnabled: any(named: 'webSearchEnabled'),
          webSearchSettings: any(named: 'webSearchSettings'),
          tools: any(named: 'tools'),
          cancelToken: any(named: 'cancelToken'),
        ),
      ).thenAnswer(
        (_) => Stream.fromIterable([
          const StreamingChunk(
            content: 'Result',
            reasoning: 'thinking out loud',
            citations: [
              WebSearchCitation(url: 'https://a.example', title: 'A'),
              WebSearchCitation(url: 'https://b.example', title: 'B'),
              WebSearchCitation(url: 'https://a.example', title: 'dup'),
            ],
            usage: TokenUsage(
              promptTokens: 10,
              completionTokens: 7,
              totalTokens: 17,
            ),
            webSearchUsed: true,
            finishReason: 'stop',
          ),
        ]),
      );

      final session = await runStreamAndWait(
        conversationId: conv.id,
        assistantMessageId: asst.id,
        messages: const [ChatMessage(role: 'user', content: 'q')],
      );

      expect(session, isNotNull);
      expect(session!.content, 'Result');
      expect(session.thinkingContent, 'thinking out loud');
      expect(session.webSearchUsed, isTrue);
      expect(session.tokenUsage, isNotNull);
      expect(session.tokenUsage!.totalTokens, 17);
      // Citations deduplicated by URL.
      expect(session.citations, hasLength(2));
      expect(
        session.citations.map((c) => c.url),
        containsAll(['https://a.example', 'https://b.example']),
      );

      // Citations persisted to DB.
      final cits = await container
          .read(messageRepositoryProvider)
          .getCitations(asst.id);
      expect(cits, hasLength(2));

      final msg = await container
          .read(messageRepositoryProvider)
          .getMessage(asst.id);
      expect(msg!.promptTokens, 10);
      expect(msg.completionTokens, 7);
      expect(msg.tokenCount, 17);
    });

    test(
      'settlement atomically preserves a racing message and search cost',
      () async {
        final conv = await insertTestConversation(
          db,
          title: 'Racing cost settlement',
          syncId: 'racing-cost-conversation',
        );
        final message = await insertTestMessage(
          db,
          conversationId: conv.id,
          content: '',
          role: tables.MessageRole.assistant,
          status: tables.MessageStatus.streaming,
          syncId: 'racing-cost-message',
        );
        final recordEntered = Completer<void>();
        final releaseRecord = Completer<void>();
        beforeCostEventRecord = () async {
          if (!recordEntered.isCompleted) recordEntered.complete();
          await releaseRecord.future;
        };
        stubSingleGenerationStream('generation-racing-cost');
        when(
          () => mockOpenRouter.getGenerationInfo('generation-racing-cost'),
        ).thenAnswer(
          (_) async => const GenerationInfo(
            id: 'generation-racing-cost',
            totalCost: 0.006,
            model: 'openai/gpt-4o',
            numSearchResults: 5,
          ),
        );

        final streaming = runStreamAndWait(
          conversationId: conv.id,
          assistantMessageId: message.id,
          messages: const [ChatMessage(role: 'user', content: 'search')],
        );
        await recordEntered.future;

        final messageRepo = container.read(messageRepositoryProvider);
        expect(await messageRepo.incrementCost(message.id, 0.004), isTrue);
        expect(
          await messageRepo.incrementSearchCost(message.id, 0.003),
          isTrue,
        );
        releaseRecord.complete();
        expect(await streaming, isNotNull);

        Message? persisted;
        for (var attempt = 0; attempt < 50; attempt++) {
          persisted = await messageRepo.getMessage(message.id);
          if (persisted?.cost != null &&
              persisted!.cost! >= 0.01 &&
              persisted.searchCost != null &&
              persisted.searchCost! >= 0.008) {
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(persisted, isNotNull);
        expect(persisted!.cost, closeTo(0.010, 0.000001));
        expect(persisted.searchCost, closeTo(0.008, 0.000001));
        expect(persisted.webSearchUsed, isTrue);
      },
    );

    test(
      'deleted conversation does not discard captured generation cost',
      () async {
        final conv = await insertTestConversation(db, title: 'Deleted cost');
        final asst = await insertTestMessage(
          db,
          conversationId: conv.id,
          content: '',
          role: tables.MessageRole.assistant,
          status: tables.MessageStatus.streaming,
        );
        final ctrl = StreamController<StreamingChunk>();
        stubOpenRouterStream(ctrl.stream);
        when(
          () => mockOpenRouter.getGenerationInfo('generation-deleted'),
        ).thenAnswer(
          (_) async => const GenerationInfo(
            id: 'generation-deleted',
            totalCost: 0.03,
            model: 'openai/gpt-4o',
          ),
        );

        final session = await service.startStreaming(
          conversationId: conv.id,
          assistantMessageId: asst.id,
          model: testModelGpt4o,
          messages: const [ChatMessage(role: 'user', content: 'delete')],
          userMessage: 'delete',
        );
        ctrl.add(
          const StreamingChunk(
            content: 'billed',
            generationId: 'generation-deleted',
            finishReason: 'stop',
          ),
        );
        await _awaitContent(session!, (content) => content == 'billed');
        await (db.delete(
          db.messages,
        )..where((message) => message.conversationId.equals(conv.id))).go();
        await (db.delete(
          db.conversations,
        )..where((conversation) => conversation.id.equals(conv.id))).go();
        final terminal = session.statusStream.firstWhere(
          (status) => status == StreamingStatus.cancelled,
        );
        await ctrl.close();
        await terminal;

        final events = await db.select(db.costEvents).get();
        expect(events, hasLength(1));
        expect(events.single.generationId, 'generation-deleted');
        expect(events.single.cost, 0.03);
      },
    );

    test(
      'enqueue failure after ledger insert still aggregates local cost',
      () async {
        final conv = await insertTestConversation(db, title: 'Enqueue failure');
        final asst = await insertTestMessage(
          db,
          conversationId: conv.id,
          content: '',
          role: tables.MessageRole.assistant,
          status: tables.MessageStatus.streaming,
        );
        when(
          () => mockSyncQueueManager.enqueueCostEvent(
            costEventId: any(named: 'costEventId'),
            syncId: any(named: 'syncId'),
          ),
        ).thenThrow(StateError('synthetic enqueue failure'));
        stubSingleGenerationStream('generation-enqueue-failure');
        when(
          () => mockOpenRouter.getGenerationInfo('generation-enqueue-failure'),
        ).thenAnswer(
          (_) async => const GenerationInfo(
            id: 'generation-enqueue-failure',
            totalCost: 0.035,
            model: 'openai/gpt-4o',
          ),
        );

        await runStreamAndWait(
          conversationId: conv.id,
          assistantMessageId: asst.id,
          messages: const [ChatMessage(role: 'user', content: 'cost')],
        );

        List<CostEvent> events = const [];
        double? persistedCost;
        for (var attempt = 0; attempt < 50; attempt++) {
          events = await db.select(db.costEvents).get();
          final persisted = await (db.select(
            db.messages,
          )..where((message) => message.id.equals(asst.id))).getSingle();
          persistedCost = persisted.cost;
          if (events.length == 1 &&
              persistedCost == 0.035 &&
              recordedBudgetCosts.length == 1) {
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(events, hasLength(1));
        expect(persistedCost, 0.035);
        expect(recordedBudgetCosts, [0.035]);
      },
    );

    test(
      'cost settlement continues durably after completion is published',
      () async {
        final budget =
            container.read(budgetProvider.notifier) as _RecordingBudgetNotifier;
        budget.blockOnReservations = true;
        budget.reconciliationObserved = Completer<void>();
        final conv = await insertTestConversation(db, title: 'Ordered cost');
        final asst = await insertTestMessage(
          db,
          conversationId: conv.id,
          content: '',
          role: tables.MessageRole.assistant,
          status: tables.MessageStatus.streaming,
        );
        final delayEntered = Completer<void>();
        final releaseDelay = Completer<void>();
        costPollDelay = (_) {
          if (!delayEntered.isCompleted) delayEntered.complete();
          return releaseDelay.future;
        };
        stubSingleGenerationStream('generation-ordered');
        when(
          () => mockOpenRouter.getGenerationInfo('generation-ordered'),
        ).thenAnswer(
          (_) async => const GenerationInfo(
            id: 'generation-ordered',
            totalCost: 0.04,
            model: 'openai/gpt-4o',
          ),
        );

        final session = await service.startStreaming(
          conversationId: conv.id,
          assistantMessageId: asst.id,
          model: testModelGpt4o,
          messages: const [ChatMessage(role: 'user', content: 'order')],
          userMessage: 'order',
        );
        final completed = session!.isComplete
            ? Future<StreamingStatus>.value(StreamingStatus.completed)
            : session.statusStream.firstWhere(
                (status) => status == StreamingStatus.completed,
              );
        await delayEntered.future;

        expect(
          await completed.timeout(const Duration(milliseconds: 250)),
          StreamingStatus.completed,
        );
        expect(session.isComplete, isTrue);
        expect(await db.select(db.costEvents).get(), isEmpty);
        expect(budget.reservations, contains('generation-ordered'));

        final nextConversation = await insertTestConversation(
          db,
          title: 'Reservation admission',
        );
        final nextAssistant = await insertTestMessage(
          db,
          conversationId: nextConversation.id,
          content: '',
          role: tables.MessageRole.assistant,
          status: tables.MessageStatus.streaming,
        );
        await expectLater(
          service.startStreaming(
            conversationId: nextConversation.id,
            assistantMessageId: nextAssistant.id,
            model: testModelGpt4o,
            messages: const [ChatMessage(role: 'user', content: 'next')],
            userMessage: 'next',
          ),
          throwsA(isA<BudgetExceededException>()),
        );

        releaseDelay.complete();
        await budget.reconciliationObserved!.future;
        final events = await db.select(db.costEvents).get();
        expect(events, hasLength(1));
        expect(events.single.generationId, 'generation-ordered');
        expect(events.single.cost, 0.04);
        expect(budget.reservations, isEmpty);
        expect(recordedBudgetCosts, [0.04]);
      },
    );

    test(
      'web search keeps authoritative total and flat search breakdown',
      () async {
        final conv = await insertTestConversation(
          db,
          title: 'Web search cost',
          syncId: 'web-search-cost-conversation',
        );
        final message = await insertTestMessage(
          db,
          conversationId: conv.id,
          content: '',
          role: tables.MessageRole.assistant,
          status: tables.MessageStatus.streaming,
          syncId: 'web-search-cost-message',
        );

        stubSingleGenerationStream('generation-web-search-cost');
        when(
          () => mockOpenRouter.getGenerationInfo('generation-web-search-cost'),
        ).thenAnswer(
          (_) async => const GenerationInfo(
            id: 'generation-web-search-cost',
            totalCost: 0.006,
            model: 'openai/gpt-4o',
            numSearchResults: 5,
          ),
        );

        final session = await runStreamAndWait(
          conversationId: conv.id,
          assistantMessageId: message.id,
          messages: const [ChatMessage(role: 'user', content: 'search')],
        );
        expect(session, isNotNull);

        CostEvent? event;
        for (var attempt = 0; attempt < 50; attempt++) {
          event = await (db.select(db.costEvents)..limit(1)).getSingleOrNull();
          if (event != null) break;
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(event, isNotNull);
        expect(event!.cost, closeTo(0.006, 0.000001));
        expect(event.searchCost, closeTo(0.005, 0.000001));

        final persistedMessage = await container
            .read(messageRepositoryProvider)
            .getMessage(message.id);
        expect(persistedMessage!.cost, closeTo(0.006, 0.000001));
        expect(persistedMessage.searchCost, closeTo(0.005, 0.000001));
        expect(
          await container
              .read(costEventRepositoryProvider)
              .getConversationCost('web-search-cost-conversation'),
          closeTo(0.006, 0.000001),
        );
        expect(recordedBudgetCosts, [closeTo(0.006, 0.000001)]);
      },
    );
  });
  test(
    'chat work attempted while partition admission is closed fails',
    () async {
      await container
          .read(localDataWorkAdmissionBarrierProvider)
          .closeAndWait();

      await expectLater(
        service.startStreaming(
          conversationId: 1,
          assistantMessageId: 1,
          model: testModelGpt4o,
          messages: const [ChatMessage(role: 'user', content: 'blocked')],
          userMessage: 'blocked',
          capturedIdentity: const LocalDataIdentity.guest(),
        ),
        throwsA(isA<LocalDataWorkAdmissionException>()),
      );
      expect(service.getSession(1), isNull);
    },
  );

  test('stream kind proof cannot cross an identity switch', () async {
    final conversation = await insertTestConversation(db);
    final kindReadEntered = Completer<void>();
    final releaseKindRead = Completer<void>();
    conversationReader = (id) async {
      expect(id, conversation.id);
      kindReadEntered.complete();
      await releaseKindRead.future;
      return conversation;
    };
    var releaseCount = 0;
    final reservation = GenerationAdmissionReservation(
      identity: const LocalDataIdentity.guest(),
      reservationId: 'identity-race',
      release: () => releaseCount++,
    );

    final starting = service.startStreaming(
      conversationId: conversation.id,
      assistantMessageId: 1,
      model: testModelGpt4o,
      messages: const [ChatMessage(role: 'user', content: 'hello')],
      userMessage: 'hello',
      capturedIdentity: const LocalDataIdentity.guest(),
      admissionReservation: reservation,
    );
    await kindReadEntered.future;
    container
        .read(localDataIdentityProvider.notifier)
        .setForTesting(LocalDataIdentity.authenticated('incoming-account'));
    releaseKindRead.complete();

    await expectLater(
      starting,
      throwsA(isA<LocalDataWorkAdmissionException>()),
    );
    expect(releaseCount, 1);
    expect(service.getSession(conversation.id), isNull);
    verifyNever(() => mockSecureStorage.getApiKey(ApiProvider.openRouter));
  });

  test('retry kind proof cannot cross an identity switch', () async {
    final conversation = await insertTestConversation(db);
    final failed = await insertTestMessage(
      db,
      conversationId: conversation.id,
      content: 'failed',
      role: tables.MessageRole.assistant,
      status: tables.MessageStatus.failed,
    );
    final kindReadEntered = Completer<void>();
    final releaseKindRead = Completer<void>();
    conversationReader = (id) async {
      expect(id, conversation.id);
      kindReadEntered.complete();
      await releaseKindRead.future;
      return conversation;
    };

    final retrying = service.retryMessage(
      conversationId: conversation.id,
      failedMessageId: failed.id,
      model: testModelGpt4o,
    );
    await kindReadEntered.future;
    container
        .read(localDataIdentityProvider.notifier)
        .setForTesting(LocalDataIdentity.authenticated('incoming-account'));
    releaseKindRead.complete();

    await expectLater(
      retrying,
      throwsA(isA<LocalDataWorkAdmissionException>()),
    );
    final budget =
        container.read(budgetProvider.notifier) as _RecordingBudgetNotifier;
    expect(budget.admissionSequence, 0);
    expect(await db.select(db.messages).get(), hasLength(1));
  });

  test('retry staging switch cannot leave an assistant placeholder', () async {
    final conversation = await insertTestConversation(db);
    final failed = await insertTestMessage(
      db,
      conversationId: conversation.id,
      content: 'failed',
      role: tables.MessageRole.assistant,
      status: tables.MessageStatus.failed,
    );
    final messageReadEntered = Completer<void>();
    final releaseMessageRead = Completer<void>();
    beforeMessageRead = () async {
      if (!messageReadEntered.isCompleted) messageReadEntered.complete();
      await releaseMessageRead.future;
    };

    final retrying = service.retryMessage(
      conversationId: conversation.id,
      failedMessageId: failed.id,
      model: testModelGpt4o,
    );
    await messageReadEntered.future;

    final barrier = container.read(localDataWorkAdmissionBarrierProvider);
    await barrier.closeAndWait();
    final incomingIdentity = LocalDataIdentity.authenticated(
      'retry-incoming-account',
    );
    container
        .read(localDataIdentityProvider.notifier)
        .setForTesting(incomingIdentity);
    barrier.open(incomingIdentity);
    releaseMessageRead.complete();

    await expectLater(
      retrying,
      throwsA(isA<LocalDataWorkAdmissionException>()),
    );
    expect(await db.select(db.messages).get(), hasLength(1));
    final budget =
        container.read(budgetProvider.notifier) as _RecordingBudgetNotifier;
    expect(budget.activeReservationCount(), 0);
  });

  test(
    'partition switch during sender setup rejects before stream registration',
    () async {
      final setupEntered = Completer<void>();
      final releaseSetup = Completer<void>();
      when(
        () => mockSecureStorage.getApiKey(ApiProvider.openRouter),
      ).thenAnswer((_) async {
        setupEntered.complete();
        await releaseSetup.future;
        return 'test-key';
      });
      final conversation = await insertTestConversation(db);
      final assistant = await insertTestMessage(
        db,
        conversationId: conversation.id,
        content: '',
        role: tables.MessageRole.assistant,
        status: tables.MessageStatus.streaming,
      );
      const outgoingIdentity = LocalDataIdentity.guest();
      final starting = service.startStreaming(
        conversationId: conversation.id,
        assistantMessageId: assistant.id,
        model: testModelGpt4o,
        messages: const [ChatMessage(role: 'user', content: 'hello')],
        userMessage: 'hello',
        capturedIdentity: outgoingIdentity,
      );
      // Admission close can finish this owner while metadata is still held.
      // Observe the expected rejection before yielding to that close hook.
      final rejected = expectLater(
        starting,
        throwsA(
          isA<AiTransferAdmissionException>().having(
            (error) => error.reason,
            'known unsent owner refusal',
            AiTransferAdmissionFailure.contextChanged,
          ),
        ),
      );
      await setupEntered.future;

      final barrier = container.read(localDataWorkAdmissionBarrierProvider);
      await barrier.closeAndWait();
      final incomingIdentity = LocalDataIdentity.authenticated(
        'incoming-account',
      );
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(incomingIdentity);
      barrier.open(incomingIdentity);
      releaseSetup.complete();

      await rejected;
      expect(service.getSession(conversation.id), isNull);
      verifyNever(
        () => mockOpenRouter.streamMessage(
          requestIsCurrent: any(named: 'requestIsCurrent'),
          transferPurpose: AiTransferPurpose.chat,
          transferOperation: any(named: 'transferOperation'),
          modelId: any(named: 'modelId'),
          messages: any(named: 'messages'),
          temperature: any(named: 'temperature'),
          maxTokens: any(named: 'maxTokens'),
          reasoningEffort: any(named: 'reasoningEffort'),
          topP: any(named: 'topP'),
          topK: any(named: 'topK'),
          minP: any(named: 'minP'),
          topA: any(named: 'topA'),
          frequencyPenalty: any(named: 'frequencyPenalty'),
          presencePenalty: any(named: 'presencePenalty'),
          repetitionPenalty: any(named: 'repetitionPenalty'),
          seed: any(named: 'seed'),
          stopSequences: any(named: 'stopSequences'),
          supportsImageGeneration: any(named: 'supportsImageGeneration'),
          zdrEnabled: any(named: 'zdrEnabled'),
          webSearchEnabled: any(named: 'webSearchEnabled'),
          webSearchSettings: any(named: 'webSearchSettings'),
          tools: any(named: 'tools'),
          cancelToken: any(named: 'cancelToken'),
        ),
      );
    },
  );

  group('partition-bound generation cost polling', () {
    testWidgets('disposing chat cancels the captured journal write deadline', (
      tester,
    ) async {
      final conversation = (await tester.runAsync(
        () => insertTestConversation(db, title: 'Pending'),
      ))!;
      final message = (await tester.runAsync(
        () => insertTestMessage(
          db,
          conversationId: conversation.id,
          content: '',
          role: tables.MessageRole.assistant,
          status: tables.MessageStatus.streaming,
        ),
      ))!;
      const identity = LocalDataIdentity.guest();
      when(() => mockSecureStorage.localDataIdentity).thenReturn(identity);
      when(() => mockSecureStorage.read(any())).thenAnswer((_) async => null);
      final ledger = container.read(costReservationLedgerProvider);
      await tester.runAsync(
        () => ledger.initialize(identity, mockSecureStorage),
      );
      ledger.reserve(
        identity: identity,
        generationId: 'pending-write',
        amount: null,
        provider: ApiProviderType.openRouter,
        modelId: testModelGpt4o.id,
        now: DateTime.now(),
        dispatched: true,
      );
      stubSingleGenerationStream('pending-write');
      await SettlementTimerProbe((duration) => tester.pump(duration)).run((
        clock,
      ) async {
        final write = Completer<void>();
        when(
          () => mockSecureStorage.write(any(), any()),
        ).thenAnswer((_) => write.future);
        unawaited(
          service.startStreaming(
            conversationId: conversation.id,
            assistantMessageId: message.id,
            model: testModelGpt4o,
            messages: const [ChatMessage(role: 'user', content: 'cost')],
            userMessage: 'cost',
          ),
        );
        await clock.flushMicrotasks();
        verify(() => mockSecureStorage.write(any(), any())).called(1);
        expect(clock.pendingTimers, isNotEmpty);
        container.dispose();
        await clock.flushMicrotasks();
        expect(clock.pendingTimers, isEmpty);
        expect(ledger.entries(identity).single.amount, isNull);
        expect(recordedBudgetCosts, isEmpty);
      });
    });

    testWidgets('disposing chat cancels its real settlement delay', (
      tester,
    ) async {
      final conversation = (await tester.runAsync(
        () => insertTestConversation(db, title: 'Pending'),
      ))!;
      final message = (await tester.runAsync(
        () => insertTestMessage(
          db,
          conversationId: conversation.id,
          content: '',
          role: tables.MessageRole.assistant,
          status: tables.MessageStatus.streaming,
        ),
      ))!;
      stubSingleGenerationStream('pending-dispose');
      await SettlementTimerProbe((duration) => tester.pump(duration)).run((
        clock,
      ) async {
        final realDelayService = container.read(
          Provider((ref) {
            final service = ChatStreamingService(ref);
            ref.onDispose(service.dispose);
            return service;
          }),
        );
        unawaited(
          realDelayService.startStreaming(
            conversationId: conversation.id,
            assistantMessageId: message.id,
            model: testModelGpt4o,
            messages: const [ChatMessage(role: 'user', content: 'cost')],
            userMessage: 'cost',
          ),
        );
        await clock.flushMicrotasks();
        expect(
          clock.pendingTimers.any(
            (timer) => timer.duration == const Duration(milliseconds: 1500),
          ),
          isTrue,
        );
        container.dispose();
        await clock.flushMicrotasks();
        expect(clock.pendingTimers, isEmpty);
        expect(recordedBudgetCosts, isEmpty);
        verifyNever(() => mockOpenRouter.getGenerationInfo('pending-dispose'));
      });
    });

    // This test used to send a paid model (openai/gpt-4o) and require the
    // first explicit zero to commit. That expectation was the bug: once a
    // generation is indexed, `/generation` answers a provisional zero before
    // its bill settles, and a committed zero is permanent because the ledger
    // dedupes by generation ID. A zero is now the bill only for a model the
    // catalog prices at zero; the paid-model cases follow below.
    test('a steady zero commits and releases the hold only for a model the '
        'catalog prices at zero', () async {
      final conversation = await insertTestConversation(db, title: 'Zero bill');
      final message = await insertTestMessage(
        db,
        conversationId: conversation.id,
        content: '',
        role: tables.MessageRole.assistant,
        status: tables.MessageStatus.streaming,
      );
      stubSingleGenerationStream('generation-zero');
      when(
        () => mockOpenRouter.getGenerationInfo('generation-zero'),
      ).thenAnswer(
        (_) async => GenerationInfo.fromJson({
          'id': 'generation-zero',
          'model': catalogFreeModel.id,
          'total_cost': 0,
        }),
      );
      await runStreamAndWait(
        conversationId: conversation.id,
        assistantMessageId: message.id,
        messages: const [ChatMessage(role: 'user', content: 'cost')],
        model: catalogFreeModel,
      );
      final events = await costEventsWhen((events) => events.isNotEmpty);
      expect(events, hasLength(1));
      expect(events.single.cost, 0);
      final budget =
          container.read(budgetProvider.notifier) as _RecordingBudgetNotifier;
      expect(budget.reservations, isEmpty);
    });

    test('a provisional zero is not the bill: the lookup keeps polling and '
        'records the real cost', () async {
      final conversation = await insertTestConversation(db, title: 'Late');
      final message = await insertTestMessage(
        db,
        conversationId: conversation.id,
        content: '',
        role: tables.MessageRole.assistant,
        status: tables.MessageStatus.streaming,
      );
      stubSingleGenerationStream('generation-late');
      var lookups = 0;
      when(
        () => mockOpenRouter.getGenerationInfo('generation-late'),
      ).thenAnswer(
        (_) async => GenerationInfo.fromJson({
          'id': 'generation-late',
          'model': 'openai/gpt-4o',
          'total_cost': ++lookups < 3 ? 0 : 0.042,
        }),
      );
      await runStreamAndWait(
        conversationId: conversation.id,
        assistantMessageId: message.id,
        messages: const [ChatMessage(role: 'user', content: 'cost')],
      );
      final events = await costEventsWhen((events) => events.isNotEmpty);
      expect(events, hasLength(1));
      expect(events.single.cost, 0.042);
      expect(lookups, 3);
      final budget =
          container.read(budgetProvider.notifier) as _RecordingBudgetNotifier;
      expect(budget.recordedCosts, [0.042]);
      expect(budget.reservations, isEmpty);
    });

    test(
      'a positive streamed bill settles without a generation lookup',
      () async {
        final conversation = await insertTestConversation(db, title: 'Stream');
        final message = await insertTestMessage(
          db,
          conversationId: conversation.id,
          content: '',
          role: tables.MessageRole.assistant,
          status: tables.MessageStatus.streaming,
        );
        stubOpenRouterStream(
          Stream<StreamingChunk>.value(
            const StreamingChunk(
              content: 'done',
              generationId: 'generation-streamed',
              usage: TokenUsage(
                promptTokens: 1200,
                completionTokens: 80,
                totalTokens: 1280,
                cost: 0.031,
              ),
              finishReason: 'stop',
            ),
          ),
        );
        var lookups = 0;
        when(
          () => mockOpenRouter.getGenerationInfo('generation-streamed'),
        ).thenAnswer((_) async {
          lookups++;
          // Not indexed, then indexed but still unbilled.
          return lookups < 3
              ? null
              : GenerationInfo.fromJson({
                  'id': 'generation-streamed',
                  'model': 'openai/gpt-4o',
                  'total_cost': 0,
                  'tokens_prompt': 0,
                  'tokens_completion': 0,
                });
        });
        await runStreamAndWait(
          conversationId: conversation.id,
          assistantMessageId: message.id,
          messages: const [ChatMessage(role: 'user', content: 'cost')],
        );
        final events = await costEventsWhen((events) => events.isNotEmpty);
        expect(events, hasLength(1));
        expect(events.single.cost, 0.031);
        expect(events.single.modelId, testModelGpt4o.id);
        expect(events.single.promptTokens, 1200);
        expect(events.single.completionTokens, 80);
        expect(lookups, 0);
        final budget =
            container.read(budgetProvider.notifier) as _RecordingBudgetNotifier;
        expect(budget.recordedCosts, [0.031]);
        expect(budget.reservations, isEmpty);
      },
    );

    test("a paid model's steady zero without a streamed cost records nothing "
        'and keeps its hold', () async {
      final conversation = await insertTestConversation(db, title: 'Held');
      final message = await insertTestMessage(
        db,
        conversationId: conversation.id,
        content: '',
        role: tables.MessageRole.assistant,
        status: tables.MessageStatus.streaming,
      );
      stubSingleGenerationStream('generation-held');
      var lookups = 0;
      when(
        () => mockOpenRouter.getGenerationInfo('generation-held'),
      ).thenAnswer((_) async {
        lookups++;
        return GenerationInfo.fromJson({
          'id': 'generation-held',
          'model': 'openai/gpt-4o',
          'total_cost': 0,
        });
      });
      await runStreamAndWait(
        conversationId: conversation.id,
        assistantMessageId: message.id,
        messages: const [ChatMessage(role: 'user', content: 'cost')],
      );
      for (var i = 0; i < 100; i++) {
        if (lookups >= GenerationCostLookup.retryDelays.length) break;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      // Let a (wrong) commit of the last zero land before asserting.
      await costEventsWhen((events) => events.isNotEmpty, attempts: 10);

      expect(lookups, GenerationCostLookup.retryDelays.length);
      expect(await db.select(db.costEvents).get(), isEmpty);
      final budget =
          container.read(budgetProvider.notifier) as _RecordingBudgetNotifier;
      expect(
        budget.reservations.keys,
        contains('generation-held'),
        reason: 'an unknown bill keeps its hold instead of settling as zero',
      );
    });

    // The consent fence lives inside the provider client, so the dispatch
    // hold is persisted before consent is known. A refusal is raised before
    // any byte leaves the device; any other failure may already have been
    // billed and must stay held as an unknown cost.
    Future<_RecordingBudgetNotifier> failStreamWith(
      Object error, {
      List<StreamingChunk> before = const [],
    }) async {
      final budget =
          container.read(budgetProvider.notifier) as _RecordingBudgetNotifier;
      final conversation = await insertTestConversation(
        db,
        title: 'Refused transfer',
      );
      final message = await insertTestMessage(
        db,
        conversationId: conversation.id,
        content: '',
        role: tables.MessageRole.assistant,
        status: tables.MessageStatus.streaming,
      );
      List<String>? dispatchedAtSend;
      Map<String, double?>? heldAtSend;
      stubOpenRouterStream(
        Stream<StreamingChunk>.multi((controller) {
          // What the provider client sees when its consent fence runs.
          dispatchedAtSend = [...budget.dispatchedAdmissions];
          heldAtSend = {...budget.reservations};
          before.forEach(controller.add);
          controller
            ..addError(error)
            ..close();
        }),
      );
      final session = await service.startStreaming(
        conversationId: conversation.id,
        assistantMessageId: message.id,
        model: testModelGpt4o,
        messages: const [ChatMessage(role: 'user', content: 'refused')],
        userMessage: 'refused',
      );
      if (!session!.isComplete) {
        await session.statusStream
            .firstWhere((status) => status == StreamingStatus.failed)
            .timeout(const Duration(seconds: 5));
      }
      await pumpEventQueue(times: 50);
      // The hold is durably dispatched before the request reaches the fence.
      expect(dispatchedAtSend, hasLength(1));
      expect(heldAtSend!.keys, dispatchedAtSend);
      expect(await db.select(db.costEvents).get(), isEmpty);
      return budget;
    }

    test(
      'proxy polling reports a missing bill once and keeps the hold',
      () async {
        // Another configured provider can make the session use the polling
        // path even though this OpenRouter client uses the free proxy.
        when(() => mockOpenRouter.isFreeTier).thenReturn(true);
        when(
          () => mockSecureStorage.getApiKey(ApiProvider.openRouter),
        ).thenAnswer((_) async => null);
        final waits = <Duration>[];
        costPollDelay = (delay) async => waits.add(delay);
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final budget = await failStreamWith(
          StateError('stream interrupted'),
          before: const [
            StreamingChunk(content: 'partial', generationId: 'proxy-held'),
          ],
        );
        expect(waits, isEmpty);
        verifyNever(() => mockOpenRouter.getGenerationInfo(any()));
        expect(budget.reservations.keys, contains('proxy-held'));
        expect(recordedBudgetCosts, isEmpty);
        final terminal = lines.where(
          (line) => line.contains('event=chat.generation_cost_fetch.degraded'),
        );
        expect(terminal, hasLength(1));
        expect(terminal.single, contains('phase=lookup_unavailable'));
        expect(terminal.single, contains('hasInfo=false'));
        expect(terminal.single, contains('reason=streamed_cost_missing'));
        expect(lines.join(), isNot(contains('lookup_exhausted')));
        expect(
          lines.join(),
          isNot(contains('event=chat.generation_cost_poll.degraded')),
        );
      },
    );

    test('a refused transfer releases its dispatched hold', () async {
      final budget = await failStreamWith(
        const AiTransferAdmissionException(
          AiTransferAdmissionFailure.permissionRequired,
        ),
      );
      expect(budget.reservations, isEmpty);
      expect(recordedBudgetCosts, isEmpty);
    });

    test('a provider failure after dispatch keeps the hold', () async {
      final budget = await failStreamWith(StateError('provider failed'));
      expect(budget.reservations, isNotEmpty);
    });

    // OpenRouter documents its pre-output JSON error as not charged. Only that
    // proven refusal of an own-key request releases the dispatched hold.
    Future<OpenRouterException> openRouterRefusal(
      int status,
      String body, {
      bool freeTier = false,
    }) => parseOpenRouterRefusal(
      ResponseBody.fromString(body, status),
      freeTier: freeTier,
    );

    String documented(int status, {Object? code}) => jsonEncode({
      'error': {'code': code ?? status, 'message': 'No providers'},
    });

    for (final failStatusWrite in [false, true]) {
      test(
        'Stop clears a confirmed OpenRouter refusal with '
        '${failStatusWrite ? 'a failed' : 'a successful'} status write',
        () async {
          const identity = LocalDataIdentity.guest();
          final storage = <String, String>{};
          when(() => mockSecureStorage.localDataIdentity).thenReturn(identity);
          when(() => mockSecureStorage.read(any())).thenAnswer(
            (call) async => storage[call.positionalArguments.single as String],
          );
          when(() => mockSecureStorage.write(any(), any())).thenAnswer((
            call,
          ) async {
            final [key, value] = call.positionalArguments.cast<String>();
            storage[key] = value;
          });
          testRealBudget = true;
          final budget = container.read(budgetProvider.notifier);
          await budget.updateSettings(
            const BudgetSettings(dailyLimit: 1, blockOnExceed: true),
          );
          final ledger = container.read(costReservationLedgerProvider);
          final journal = CostReservationJournal(mockSecureStorage, identity);
          final conversation = await insertTestConversation(db);
          final assistant = await insertTestMessage(
            db,
            conversationId: conversation.id,
            content: '',
            role: tables.MessageRole.assistant,
            status: tables.MessageStatus.streaming,
          );
          final providerListening = Completer<void>();
          final provider = StreamController<StreamingChunk>(
            onListen: providerListening.complete,
          );
          addTearDown(() => unawaited(provider.close()));
          stubOpenRouterStream(provider.stream);
          final refusal = await openRouterRefusal(402, documented(402));
          final lines = <String>[];
          AppLogger.instance.installSessionSink(lines.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          final failedStatusAttempted = Completer<void>();
          final statusFailure = StateError('failed message status write');
          final repo =
              container.read(messageRepositoryProvider)
                  as _InterceptingMessageRepository;
          repo.beforeStatusWrite = (status) async {
            if (status != tables.MessageStatus.failed ||
                failedStatusAttempted.isCompleted) {
              return;
            }
            failedStatusAttempted.complete();
            if (failStatusWrite) throw statusFailure;
          };

          final session = (await service.startStreaming(
            conversationId: conversation.id,
            assistantMessageId: assistant.id,
            model: testModelGpt4o,
            messages: const [ChatMessage(role: 'user', content: 'hello')],
            userMessage: 'hello',
          ))!;
          await providerListening.future.timeout(const Duration(seconds: 5));
          final hold = ledger.entries(identity).single;
          expect(hold.dispatched, isTrue);
          expect(hold.amount, isNull);
          expect((await journal.read()).single.operationId, hold.operationId);
          expect(await budget.shouldBlockSending(), isTrue);

          provider.addError(refusal);
          await failedStatusAttempted.future.timeout(
            const Duration(seconds: 5),
          );
          if (failStatusWrite) {
            await expectLater(
              session.joinTerminalCallbacks(),
              throwsA(same(statusFailure)),
            );
            expect(
              lines,
              contains(
                allOf(
                  contains('event=chat.stream_status.failed'),
                  contains('name=dispatch_terminal_callback'),
                ),
              ),
            );
          } else {
            await session.joinTerminalCallbacks();
          }
          await service.cancelSession(conversation.id);
          expect(service.getSession(conversation.id), isNull);
          expect(await db.select(db.costEvents).get(), isEmpty);
          final liveIds = ledger
              .entries(identity)
              .map((row) => row.operationId)
              .toList();
          final diskIds = (await journal.read())
              .map((row) => row.operationId)
              .toList();
          final next = await budget.reserveGenerationAdmission(
            identity: identity,
            provider: ApiProviderType.openRouter,
            modelId: testModelGpt4o.id,
          );
          expect([liveIds, diskIds, next != null], [[], [], true]);
          next?.release();
        },
      );
    }

    for (final status in [503, 402, 429]) {
      test(
        'a documented OpenRouter $status refusal releases the hold',
        () async {
          final budget = await failStreamWith(
            await openRouterRefusal(status, documented(status)),
          );
          expect(budget.reservations, isEmpty);
          budget.blockOnReservations = true;
          expect(
            await budget.reserveGenerationAdmission(
              identity: const LocalDataIdentity.guest(),
              provider: ApiProviderType.openRouter,
              modelId: testModelGpt4o.id,
            ),
            isNotNull,
          );
        },
      );
    }

    for (final (label, error) in <(String, Future<Object> Function())>[
      ('documented 408', () => openRouterRefusal(408, documented(408))),
      ('documented 504', () => openRouterRefusal(504, documented(504))),
      ('documented 500', () => openRouterRefusal(500, documented(500))),
      ('documented 403', () => openRouterRefusal(403, documented(403))),
      ('HTML 503', () => openRouterRefusal(503, '<html>busy</html>')),
      ('empty 503', () => openRouterRefusal(503, '')),
      (
        'invalid UTF-8 503',
        () => parseOpenRouterRefusal(
          ResponseBody.fromBytes([
            ...utf8.encode('{"error":{"code":503,"message":"'),
            0xff,
            ...utf8.encode('"}}'),
          ], 503),
        ),
      ),
      (
        '503 over 64 KiB',
        () => openRouterRefusal(
          503,
          jsonEncode({
            'error': {'code': 503, 'message': 'x' * (70 * 1024)},
          }),
        ),
      ),
      (
        'read error after a complete 503 body',
        () {
          Stream<Uint8List> failing() async* {
            yield Uint8List.fromList(utf8.encode(documented(503)));
            throw const HttpException('body read failed');
          }

          return parseOpenRouterRefusal(ResponseBody(failing(), 503));
        },
      ),
      (
        '503 with code 502',
        () => openRouterRefusal(503, documented(503, code: 502)),
      ),
      (
        'string code',
        () => openRouterRefusal(503, documented(503, code: '503')),
      ),
      ('string error', () => openRouterRefusal(503, '{"error":"text"}')),
      ('top-level message', () => openRouterRefusal(503, '{"message":"m"}')),
      (
        'connection timeout',
        () => handleOpenRouterDioErrorAsync(
          DioException(
            requestOptions: RequestOptions(path: '/chat/completions'),
            type: DioExceptionType.connectionTimeout,
          ),
        ),
      ),
      (
        'in-stream error frame',
        () async => OpenRouterException(
          'No providers',
          code: ApiErrorCode.serviceUnavailable,
          statusCode: 503,
        ),
      ),
      (
        'OpenAI 503',
        () async => OpenAIException('unavailable', statusCode: 503),
      ),
      (
        'free-tier 503',
        () => openRouterRefusal(503, documented(503), freeTier: true),
      ),
    ]) {
      test('$label keeps the hold', () async {
        final budget = await failStreamWith(await error());
        expect(budget.reservations, isNotEmpty);
      });
    }

    test('a refusal after a billed chunk keeps that generation held', () async {
      when(
        () => mockOpenRouter.getGenerationInfo('generation-before-refusal'),
      ).thenAnswer(
        (_) async => GenerationInfo.fromJson({
          'id': 'generation-before-refusal',
          'model': 'openai/gpt-4o',
          'total_cost': 0,
        }),
      );
      final budget = await failStreamWith(
        await openRouterRefusal(503, documented(503)),
        before: const [
          StreamingChunk(
            content: 'partial',
            generationId: 'generation-before-refusal',
          ),
        ],
      );
      expect(budget.reservations.keys, contains('generation-before-refusal'));
      // A released admission re-reserved by generation id would leave the
      // same key, so prove the hold was promoted and never released.
      expect(budget.promotedAdmissions, ['test-admission:0']);
      expect(budget.releasedAdmissions, isEmpty);
    });

    for (final (writeCase, writeFails, pointerUpdated, keepUnknown) in [
      ('success', false, true, null),
      ('failed after pointer update', true, true, null),
      ('failed before pointer update', true, false, null),
      ('overlapping Gemini refusal', true, false, false),
      ('overlapping Gemini refusal with an unrelated hold', true, false, true),
    ]) {
      test('Stop during the OpenRouter refusal flush retains the release '
          '($writeCase)', () async {
        const identity = LocalDataIdentity.guest();
        const journalKey = CostReservationJournal.storageName;
        final storage = <String, String>{};
        final releaseStarted = Completer<void>();
        final finishRelease = Completer<void>();
        final reloadStarted = Completer<void>();
        final finishReload = Completer<void>();
        final overlapping = keepUnknown != null;
        final lines = <String>[];
        String? dispatchedId;
        String? geminiAdmissionId;
        var releaseArmed = false;
        var gateReload = false;
        var failPointerWrite = false;
        var releasePointerWrites = 0;
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        addTearDown(() {
          if (!finishRelease.isCompleted) finishRelease.complete();
          if (!finishReload.isCompleted) finishReload.complete();
        });
        when(() => mockSecureStorage.localDataIdentity).thenReturn(identity);
        when(() => mockSecureStorage.read(any())).thenAnswer((call) async {
          final key = call.positionalArguments[0] as String;
          final value = storage[key];
          if (gateReload && key == journalKey && !reloadStarted.isCompleted) {
            reloadStarted.complete();
            await finishReload.future;
          }
          return value;
        });
        when(() => mockSecureStorage.write(any(), any())).thenAnswer((
          call,
        ) async {
          final key = call.positionalArguments[0] as String;
          final value = call.positionalArguments[1] as String;
          if (releaseArmed &&
              key.startsWith('$journalKey.') &&
              !(jsonDecode(value)['records'] as List).any(
                (row) => row['operationId'] == dispatchedId,
              ) &&
              !releaseStarted.isCompleted) {
            releaseStarted.complete();
            await finishRelease.future;
            failPointerWrite = writeFails;
          }
          if (key == journalKey && releaseStarted.isCompleted && !writeFails) {
            releasePointerWrites++;
            if (releasePointerWrites > 1) {
              throw StateError('unexpected second refusal pointer write');
            }
          }
          if (key == journalKey && failPointerWrite) {
            failPointerWrite = false;
            if (pointerUpdated) storage[key] = value;
            throw StateError('release pointer write was not confirmed');
          }
          storage[key] = value;
        });
        when(() => mockOpenRouter.isFreeTier).thenReturn(false);
        testRealBudget = true;
        if (overlapping) {
          disableBudgetRecovery = true;
          container.dispose();
          container = createContainer(null);
          service = container.read(chatStreamingServiceProvider);
        }
        final budget = container.read(budgetProvider.notifier);
        await budget.updateSettings(
          BudgetSettings(dailyLimit: 1, blockOnExceed: !overlapping),
        );
        final conversation = await insertTestConversation(db);
        final assistant = await insertTestMessage(
          db,
          conversationId: conversation.id,
          content: '',
          role: tables.MessageRole.assistant,
          status: tables.MessageStatus.streaming,
        );
        final ledger = container.read(costReservationLedgerProvider);
        final providerListening = Completer<void>();
        final provider = StreamController<StreamingChunk>(
          onListen: providerListening.complete,
        );
        addTearDown(() => unawaited(provider.close()));
        stubOpenRouterStream(provider.stream);
        final refusal = await openRouterRefusal(402, documented(402));
        final session = (await service.startStreaming(
          conversationId: conversation.id,
          assistantMessageId: assistant.id,
          model: testModelGpt4o,
          messages: const [ChatMessage(role: 'user', content: 'hello')],
          userMessage: 'hello',
        ))!;
        await providerListening.future.timeout(const Duration(seconds: 5));
        final admissionId = ledger.entries(identity).single.generationId;
        dispatchedId = admissionId;
        final adapter = _GeminiRefusalAdapter();
        Future<void>? geminiRetired;
        StreamingSession? geminiSession;
        if (overlapping) {
          const model = UnifiedModel(
            id: 'gemini-3.8-flash',
            name: 'Gemini without a twin',
            provider: ApiProviderType.google,
          );
          final dio = Dio()..httpClientAdapter = adapter;
          addTearDown(() {
            if (!adapter.reject.isCompleted) adapter.reject.complete();
            dio.close(force: true);
          });
          final gemini = GeminiService(
            apiKey: 'test-key',
            dio: dio,
            delay: (_) async {},
          );
          stubGemini(
            () => gemini.streamMessage(
              modelId: model.id,
              messages: const [
                GeminiChatMessage(role: 'user', content: 'hello'),
              ],
            ),
          );
          final other = await insertTestConversation(db);
          final reply = await insertTestMessage(
            db,
            conversationId: other.id,
            content: '',
            role: tables.MessageRole.assistant,
            status: tables.MessageStatus.streaming,
          );
          geminiSession = (await service.startStreaming(
            conversationId: other.id,
            assistantMessageId: reply.id,
            model: model,
            messages: const [ChatMessage(role: 'user', content: 'hello')],
            userMessage: 'hello',
          ))!;
          geminiRetired = geminiSession.statusStream.drain<void>();
          await adapter.listening.future.timeout(const Duration(seconds: 5));
          geminiAdmissionId = ledger
              .entries(identity)
              .singleWhere((row) => row.provider == ApiProviderType.google)
              .generationId;
        }
        final unknown = keepUnknown == true
            ? await budget.reserveGenerationAdmission(
                identity: identity,
                provider: ApiProviderType.openRouter,
                modelId: testModelGpt4o.id,
              )
            : null;
        await unknown?.dispatch();
        final dispatchEpoch = ledger.epoch(identity);
        final remainingIds = {if (unknown != null) unknown.reservationId};
        final initialIds = {admissionId, ?geminiAdmissionId, ...remainingIds};
        Future<List<CostReservationJournalEntry>> readJournal() =>
            CostReservationJournal(mockSecureStorage, identity).read();
        Future<Set<String>> diskIds() async =>
            (await readJournal()).map((row) => row.operationId).toSet();
        expect(await diskIds(), initialIds);
        releaseArmed = true;
        provider.addError(refusal);
        await releaseStarted.future.timeout(const Duration(seconds: 5));
        final stopping = service.cancelSession(conversation.id);
        final stopped = writeFails
            ? expectLater(stopping, throwsStateError)
            : stopping;
        expect(session.isCancelled, isTrue);
        finishRelease.complete();
        await stopped;
        if (!writeFails) expect(releasePointerWrites, 1);
        Set<String> liveIds() =>
            ledger.entries(identity).map((row) => row.generationId).toSet();
        expect(liveIds(), initialIds.difference({admissionId}));
        expect(ledger.epoch(identity), dispatchEpoch + 1);
        if (writeFails) {
          expect(ledger.journalReady(identity), isFalse);
          expect(lines, contains(contains('name=dispatch_terminal_callback')));
          expect(lines, contains(contains('name=cancel_active_session')));
          expect(await diskIds(), pointerUpdated ? isEmpty : initialIds);
          gateReload = overlapping;
          final retryStop = service.cancelSession(conversation.id);
          try {
            if (overlapping) {
              await reloadStarted.future.timeout(const Duration(seconds: 5));
              adapter.reject.complete();
              await Future.doWhile(() async {
                await pumpEventQueue(times: 1);
                return !finishReload.isCompleted &&
                    ledger.reservation(identity, geminiAdmissionId!) != null;
              }).timeout(const Duration(seconds: 5));
              expect(liveIds(), remainingIds);
            }
          } finally {
            finishReload.complete();
            await retryStop;
          }
        }
        await geminiRetired?.timeout(const Duration(seconds: 5));
        if (geminiSession != null) {
          expect(geminiSession.failoverModel, isNull);
          expect(service.getSession(geminiSession.conversationId), isNull);
          expect(await db.select(db.costEvents).get(), isEmpty);
          await budget.updateSettings(
            const BudgetSettings(dailyLimit: 1, blockOnExceed: true),
          );
        }
        expect(service.getSession(conversation.id), isNull);
        expect(ledger.journalReady(identity), isTrue);
        final live = ledger
            .entries(identity)
            .map((row) => (row.operationId, row.amount, row.dispatched))
            .toSet();
        final disk = (await readJournal())
            .map((row) => (row.operationId, row.amount))
            .toSet();
        final next = await budget.reserveGenerationAdmission(
          identity: identity,
          provider: ApiProviderType.openRouter,
          modelId: testModelGpt4o.id,
        );
        expect(
          [live, disk, next != null],
          [
            {for (final id in remainingIds) (id, null, true)},
            {for (final id in remainingIds) (id, null)},
            keepUnknown != true,
          ],
        );
        if (next != null) {
          expect(next.reservationId, isNot(admissionId));
          next.release();
        }
      });
    }

    test(
      'transient lookup failure does not abort later poll attempts',
      () async {
        final conversation = await insertTestConversation(
          db,
          title: 'Transient poll',
        );
        final message = await insertTestMessage(
          db,
          conversationId: conversation.id,
          content: '',
          role: tables.MessageRole.assistant,
          status: tables.MessageStatus.streaming,
        );
        stubSingleGenerationStream('generation-transient');
        var attempt = 0;
        when(
          () => mockOpenRouter.getGenerationInfo('generation-transient'),
        ).thenAnswer((_) async {
          attempt++;
          if (attempt == 1) throw StateError('transient');
          return const GenerationInfo(
            id: 'generation-transient',
            totalCost: 0.05,
            model: 'openai/gpt-4o',
          );
        });

        await runStreamAndWait(
          conversationId: conversation.id,
          assistantMessageId: message.id,
          messages: const [ChatMessage(role: 'user', content: 'cost')],
        );

        List<CostEvent> events = const [];
        for (var poll = 0; poll < 50; poll++) {
          events = await db.select(db.costEvents).get();
          if (events.isNotEmpty) break;
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(attempt, 2);
        expect(events.single.generationId, 'generation-transient');
        expect(events.single.cost, 0.05);
      },
    );

    test('identity switch during poll delay stops polling and does not block '
        'stream cancellation', () async {
      final outgoingConversation = await insertTestConversation(
        db,
        title: 'Outgoing',
        syncId: 'outgoing-conversation',
      );
      final outgoingMessage = await insertTestMessage(
        db,
        conversationId: outgoingConversation.id,
        content: '',
        role: tables.MessageRole.assistant,
        status: tables.MessageStatus.streaming,
        syncId: 'outgoing-message',
      );

      final incomingIdentity = LocalDataIdentity.authenticated(
        'incoming-account',
      );
      incomingDb = AppDatabase.forTesting(
        NativeDatabase.memory(),
        localDataIdentity: incomingIdentity,
      );
      final incomingConversation = await insertTestConversation(
        incomingDb!,
        title: 'Incoming',
        syncId: 'incoming-conversation',
      );
      final incomingMessage = await insertTestMessage(
        incomingDb!,
        conversationId: incomingConversation.id,
        content: 'incoming',
        role: tables.MessageRole.assistant,
        status: tables.MessageStatus.sent,
        syncId: 'incoming-message',
      );
      expect(incomingMessage.id, outgoingMessage.id);

      final delayEntered = Completer<void>();
      final releaseDelay = Completer<void>();
      costPollDelay = (_) {
        if (!delayEntered.isCompleted) delayEntered.complete();
        return releaseDelay.future;
      };
      stubSingleGenerationStream('generation-during-delay');

      final session = await runStreamAndWait(
        conversationId: outgoingConversation.id,
        assistantMessageId: outgoingMessage.id,
        messages: const [ChatMessage(role: 'user', content: 'cost')],
      );
      expect(session, isNotNull);
      await delayEntered.future.timeout(const Duration(seconds: 1));

      await service.cancelAllSessionsAndWait().timeout(
        const Duration(milliseconds: 250),
      );
      container
          .read(localDataPartitionAccessProvider.notifier)
          .setAccess(LocalDataPartitionAccess.switching);
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(incomingIdentity);
      container
          .read(localDataPartitionAccessProvider.notifier)
          .setAccess(LocalDataPartitionAccess.ready);
      releaseDelay.complete();
      await Future<void>.delayed(const Duration(milliseconds: 20));

      verifyNever(
        () => mockOpenRouter.getGenerationInfo('generation-during-delay'),
      );
      expect(await db.select(db.costEvents).get(), isEmpty);
      expect(await incomingDb!.select(incomingDb!.costEvents).get(), isEmpty);
      final untouchedIncoming = await (incomingDb!.select(
        incomingDb!.messages,
      )..where((table) => table.id.equals(incomingMessage.id))).getSingle();
      expect(untouchedIncoming.cost, isNull);
      expect(untouchedIncoming.generationId, isNull);
    });

    test(
      'identity switch just before commit cannot write incoming account',
      () async {
        final outgoingConversation = await insertTestConversation(
          db,
          title: 'Outgoing',
          syncId: 'outgoing-conversation',
        );
        final outgoingMessage = await insertTestMessage(
          db,
          conversationId: outgoingConversation.id,
          content: '',
          role: tables.MessageRole.assistant,
          status: tables.MessageStatus.streaming,
          syncId: 'outgoing-message',
        );

        final incomingIdentity = LocalDataIdentity.authenticated(
          'incoming-account',
        );
        incomingDb = AppDatabase.forTesting(
          NativeDatabase.memory(),
          localDataIdentity: incomingIdentity,
        );
        final incomingConversation = await insertTestConversation(
          incomingDb!,
          title: 'Incoming',
          syncId: 'incoming-conversation',
        );
        final incomingMessage = await insertTestMessage(
          incomingDb!,
          conversationId: incomingConversation.id,
          content: 'incoming',
          role: tables.MessageRole.assistant,
          status: tables.MessageStatus.sent,
          syncId: 'incoming-message',
        );
        expect(incomingMessage.id, outgoingMessage.id);

        stubSingleGenerationStream('generation-before-commit');
        final generationRead = Completer<void>();
        when(
          () => mockOpenRouter.getGenerationInfo('generation-before-commit'),
        ).thenAnswer((_) async {
          container
              .read(localDataPartitionAccessProvider.notifier)
              .setAccess(LocalDataPartitionAccess.switching);
          container
              .read(localDataIdentityProvider.notifier)
              .setForTesting(incomingIdentity);
          container
              .read(localDataPartitionAccessProvider.notifier)
              .setAccess(LocalDataPartitionAccess.ready);
          generationRead.complete();
          return const GenerationInfo(
            id: 'generation-before-commit',
            totalCost: 0.25,
            model: 'openai/gpt-4o',
            promptTokens: 2,
            completionTokens: 3,
          );
        });

        final session = await runStreamAndWait(
          conversationId: outgoingConversation.id,
          assistantMessageId: outgoingMessage.id,
          messages: const [ChatMessage(role: 'user', content: 'cost')],
        );
        expect(session, isNotNull);
        await generationRead.future.timeout(const Duration(seconds: 1));
        await Future<void>.delayed(const Duration(milliseconds: 20));

        expect(await db.select(db.costEvents).get(), isEmpty);
        expect(await incomingDb!.select(incomingDb!.costEvents).get(), isEmpty);
        final untouchedIncoming = await (incomingDb!.select(
          incomingDb!.messages,
        )..where((table) => table.id.equals(incomingMessage.id))).getSingle();
        expect(untouchedIncoming.cost, isNull);
        expect(untouchedIncoming.generationId, isNull);
      },
    );

    test(
      'same identity completion persists one idempotent cost event',
      () async {
        final conversation = await insertTestConversation(
          db,
          title: 'Same identity',
          syncId: 'same-identity-conversation',
        );
        final message = await insertTestMessage(
          db,
          conversationId: conversation.id,
          content: '',
          role: tables.MessageRole.assistant,
          status: tables.MessageStatus.streaming,
          syncId: 'same-identity-message',
        );

        stubSingleGenerationStream('generation-same-identity');
        when(
          () => mockOpenRouter.getGenerationInfo('generation-same-identity'),
        ).thenAnswer(
          (_) async => const GenerationInfo(
            id: 'generation-same-identity',
            totalCost: 0.25,
            model: 'openai/gpt-4o',
            promptTokens: 2,
            completionTokens: 3,
          ),
        );

        final session = await runStreamAndWait(
          conversationId: conversation.id,
          assistantMessageId: message.id,
          messages: const [ChatMessage(role: 'user', content: 'cost')],
        );
        expect(session, isNotNull);

        List<CostEvent> events = const [];
        for (var attempt = 0; attempt < 50; attempt++) {
          events = await db.select(db.costEvents).get();
          if (events.isNotEmpty) break;
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(events, hasLength(1));
        expect(events.single.generationId, 'generation-same-identity');
        expect(events.single.cost, closeTo(0.25, 0.000001));

        final persistedMessage = await (db.select(
          db.messages,
        )..where((table) => table.id.equals(message.id))).getSingle();
        expect(persistedMessage.cost, closeTo(0.25, 0.000001));
        expect(persistedMessage.generationId, 'generation-same-identity');
      },
    );
  });

  // ── 10. hasActiveSession / getSession ─────────────────────────

  group('background leases', () {
    for (final acquisitionFails in [false, true]) {
      test(
        'Stop joins pending lease acquisition (fails=$acquisitionFails)',
        () async {
          final lines = <String>[];
          AppLogger.instance.installSessionSink(lines.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          final background = _MockBackgroundStreamingService();
          final lease = _MockBackgroundStreamingLease();
          final acquiring = Completer<void>();
          final acquired = Completer<void>();
          var releases = 0;
          when(
            () => lease.release(
              showCompletionNotification: any(
                named: 'showCompletionNotification',
              ),
              wasSuccessful: any(named: 'wasSuccessful'),
              conversationId: any(named: 'conversationId'),
              messageId: any(named: 'messageId'),
            ),
          ).thenAnswer((_) async {
            releases++;
          });
          when(
            () => background.acquireStreamingLease(
              key: any(named: 'key'),
              userInitiated: true,
              onCancel: any(named: 'onCancel'),
              modelName: any(named: 'modelName'),
              conversationId: any(named: 'conversationId'),
            ),
          ).thenAnswer((_) async {
            acquiring.complete();
            await acquired.future;
            if (acquisitionFails) {
              throw StateError('synthetic acquisition failure');
            }
            return lease;
          });
          final child = ProviderContainer(
            parent: container,
            overrides: [
              backgroundStreamingServiceProvider.overrideWithValue(background),
              chatStreamingServiceProvider.overrideWith((ref) {
                final service = ChatStreamingService(ref);
                ref.onDispose(service.dispose);
                return service;
              }),
            ],
          );
          addTearDown(child.dispose);
          final streaming = child.read(chatStreamingServiceProvider);
          final conversation = await insertTestConversation(db);
          final message = await insertTestMessage(
            db,
            conversationId: conversation.id,
            role: tables.MessageRole.assistant,
            status: tables.MessageStatus.streaming,
          );
          final starting = streaming.startStreaming(
            conversationId: conversation.id,
            assistantMessageId: message.id,
            model: testModelGpt4o,
            messages: const [ChatMessage(role: 'user', content: 'hello')],
            userMessage: 'hello',
          );
          await acquiring.future;
          var stopped = false;
          final stopping = streaming.cancelSession(conversation.id).then((_) {
            stopped = true;
          });
          await pumpEventQueue();
          expect(stopped, isFalse);
          acquired.complete();
          await stopping;
          expect((await starting)!.isCancelled, isTrue);
          expect(releases, acquisitionFails ? 0 : 1);
          expect(streaming.getSession(conversation.id), isNull);
          if (acquisitionFails) {
            expect(
              lines,
              contains(contains('event=chat.background_protection.degraded')),
            );
          }
        },
      );
    }

    for (final completeFirst in [false, true]) {
      test('one chat ${completeFirst ? 'completing' : 'stopping'} preserves '
          'another chat lease', () async {
        final background = container.read(backgroundStreamingServiceProvider);
        final sessions = <StreamingSession>[];
        final streams = <StreamController<StreamingChunk>>[];
        for (var i = 0; i < 2; i++) {
          final conversation = await insertTestConversation(db);
          final message = await insertTestMessage(
            db,
            conversationId: conversation.id,
            role: tables.MessageRole.assistant,
            status: tables.MessageStatus.streaming,
          );
          final stream = StreamController<StreamingChunk>();
          streams.add(stream);
          stubOpenRouterStream(stream.stream);
          sessions.add(
            (await service.startStreaming(
              conversationId: conversation.id,
              assistantMessageId: message.id,
              model: testModelGpt4o,
              messages: const [ChatMessage(role: 'user', content: 'hello')],
              userMessage: 'hello',
            ))!,
          );
        }
        expect(background.isStreaming, isTrue);
        if (completeFirst) {
          streams.first.add(const StreamingChunk(content: 'done'));
          await _awaitContent(sessions.first, (text) => text == 'done');
          await streams.first.close();
          await sessions.first.joinTerminalCallbacks();
        } else {
          await service.cancelSession(sessions.first.conversationId);
        }
        expect(service.hasActiveSession(sessions.last.conversationId), isTrue);
        expect(background.isStreaming, isTrue);
        await service.cancelSession(sessions.last.conversationId);
        expect(background.isStreaming, isFalse);
        for (final stream in streams) {
          await stream.close();
        }
      });
    }

    test(
      'notification Cancel stops its owning chat and preserves a peer',
      () async {
        final background = container.read(backgroundStreamingServiceProvider);
        final sessions = <StreamingSession>[];
        final actions = <String>[];
        final streams = <StreamController<StreamingChunk>>[];
        for (var i = 0; i < 2; i++) {
          final conversation = await insertTestConversation(db);
          final message = await insertTestMessage(
            db,
            conversationId: conversation.id,
            role: tables.MessageRole.assistant,
            status: tables.MessageStatus.streaming,
          );
          final stream = StreamController<StreamingChunk>();
          streams.add(stream);
          stubOpenRouterStream(stream.stream);
          sessions.add(
            (await service.startStreaming(
              conversationId: conversation.id,
              assistantMessageId: message.id,
              model: testModelGpt4o,
              messages: const [ChatMessage(role: 'user', content: 'hello')],
              userMessage: 'hello',
            ))!,
          );
          actions.add(background.notificationCancellationAction!);
        }
        final first = sessions.first;
        await background.handleNotificationAction(actions.first);
        expect(first.isCancelled, isTrue);
        expect(service.getSession(first.conversationId), isNull);
        expect(service.hasActiveSession(sessions.last.conversationId), isTrue);
        expect(background.isStreaming, isTrue);
        await background.handleNotificationAction(actions.first);
        expect(sessions.last.isCancelled, isFalse);
        await service.cancelSession(sessions.last.conversationId);
        expect(background.isStreaming, isFalse);
        for (final stream in streams) {
          await stream.close();
        }
      },
    );

    test('chat stop preserves an active agent lease', () async {
      final background = container.read(backgroundStreamingServiceProvider);

      await background.startStreamingMode(
        modelName: 'chat-model',
        conversationId: 42,
      );
      final agentLease = await background.acquireStreamingLease(
        key: 'agent:run-1',
        modelName: 'agent-model',
      );

      expect(background.isStreaming, isTrue);

      await background.stopStreamingMode(
        showCompletionNotification: false,
        conversationId: 42,
      );

      expect(background.isStreaming, isTrue);

      await agentLease.release(showCompletionNotification: false);

      expect(background.isStreaming, isFalse);
    });
  });

  group('session bookkeeping', () {
    test('every terminal session disposal releases its admission', () {
      for (final status in [
        StreamingStatus.completed,
        StreamingStatus.failed,
        StreamingStatus.cancelled,
      ]) {
        var releaseCount = 0;
        final session = StreamingSession(
          conversationId: status.index + 1,
          assistantMessageId: status.index + 10,
          model: testModelGpt4o,
          admissionReservation: GenerationAdmissionReservation(
            identity: const LocalDataIdentity.guest(),
            reservationId: 'terminal-${status.name}',
            release: () => releaseCount++,
          ),
        );
        session.updateStatus(status);

        session.dispose();

        expect(releaseCount, 1, reason: status.name);
      }
    });

    test('getSession returns the active session before completion; '
        'hasActiveSession flips false after completion', () async {
      final conv = await insertTestConversation(db, title: 'Test Conv');
      final asst = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: '',
        role: tables.MessageRole.assistant,
        status: tables.MessageStatus.streaming,
      );

      // Use a controllable stream so we can probe state mid-flight.
      final ctrl = StreamController<StreamingChunk>();
      when(
        () => mockOpenRouter.streamMessage(
          requestIsCurrent: any(named: 'requestIsCurrent'),
          transferPurpose: AiTransferPurpose.chat,
          transferOperation: any(named: 'transferOperation'),
          modelId: any(named: 'modelId'),
          messages: any(named: 'messages'),
          temperature: any(named: 'temperature'),
          maxTokens: any(named: 'maxTokens'),
          reasoningEffort: any(named: 'reasoningEffort'),
          topP: any(named: 'topP'),
          topK: any(named: 'topK'),
          minP: any(named: 'minP'),
          topA: any(named: 'topA'),
          frequencyPenalty: any(named: 'frequencyPenalty'),
          presencePenalty: any(named: 'presencePenalty'),
          repetitionPenalty: any(named: 'repetitionPenalty'),
          seed: any(named: 'seed'),
          stopSequences: any(named: 'stopSequences'),
          supportsImageGeneration: any(named: 'supportsImageGeneration'),
          zdrEnabled: any(named: 'zdrEnabled'),
          webSearchEnabled: any(named: 'webSearchEnabled'),
          webSearchSettings: any(named: 'webSearchSettings'),
          tools: any(named: 'tools'),
          cancelToken: any(named: 'cancelToken'),
        ),
      ).thenAnswer((_) => ctrl.stream);

      expect(service.hasActiveSession(conv.id), isFalse);
      expect(service.getSession(conv.id), isNull);

      final session = await service.startStreaming(
        conversationId: conv.id,
        assistantMessageId: asst.id,
        model: testModelGpt4o,
        messages: const [ChatMessage(role: 'user', content: 'hi')],
        userMessage: 'hi',
      );

      expect(session, isNotNull);
      expect(service.hasActiveSession(conv.id), isTrue);
      expect(identical(service.getSession(conv.id), session), isTrue);

      // Complete the stream so the session marks itself done.
      ctrl.add(const StreamingChunk(content: 'ok', finishReason: 'stop'));
      await ctrl.close();
      await session!.statusStream.firstWhere(
        (s) => s == StreamingStatus.completed,
      );

      // After completion, _cleanupSession removes the session.
      expect(service.hasActiveSession(conv.id), isFalse);
    });
  });

  // ── Retry path for the legacy image stream ─────────

  group('retry path — legacy image stream', () {
    void stubStream({Object? error}) {
      final stub = when(
        () => mockOpenRouter.streamMessage(
          requestIsCurrent: any(named: 'requestIsCurrent'),
          transferPurpose: AiTransferPurpose.chat,
          transferOperation: any(named: 'transferOperation'),
          modelId: any(named: 'modelId'),
          messages: any(named: 'messages'),
          temperature: any(named: 'temperature'),
          maxTokens: any(named: 'maxTokens'),
          reasoningEffort: any(named: 'reasoningEffort'),
          topP: any(named: 'topP'),
          topK: any(named: 'topK'),
          minP: any(named: 'minP'),
          topA: any(named: 'topA'),
          frequencyPenalty: any(named: 'frequencyPenalty'),
          presencePenalty: any(named: 'presencePenalty'),
          repetitionPenalty: any(named: 'repetitionPenalty'),
          seed: any(named: 'seed'),
          stopSequences: any(named: 'stopSequences'),
          supportsImageGeneration: any(named: 'supportsImageGeneration'),
          zdrEnabled: any(named: 'zdrEnabled'),
          webSearchEnabled: any(named: 'webSearchEnabled'),
          webSearchSettings: any(named: 'webSearchSettings'),
          tools: any(named: 'tools'),
          cancelToken: any(named: 'cancelToken'),
        ),
      );
      if (error != null) {
        stub.thenThrow(error);
        return;
      }
      stub.thenAnswer(
        (_) => Stream<StreamingChunk>.fromIterable([
          const StreamingChunk(content: 'retry ok', finishReason: 'stop'),
        ]),
      );
    }

    Future<({List<ChatMessage> messages, List<Map<String, dynamic>>? tools})>
    runRetryAndCapture({
      required int conversationId,
      required int failedMessageId,
      UnifiedModel model = testModelGpt4o,
    }) async {
      stubStream();
      final session = await service.retryMessage(
        conversationId: conversationId,
        failedMessageId: failedMessageId,
        model: model,
      );
      expect(session, isNotNull);
      if (!session!.isComplete &&
          !session.isCancelled &&
          session.error == null) {
        await session.statusStream.firstWhere(
          (s) =>
              s == StreamingStatus.completed ||
              s == StreamingStatus.failed ||
              s == StreamingStatus.cancelled,
        );
      }
      await Future<void>.delayed(Duration.zero);

      final captured = verify(
        () => mockOpenRouter.streamMessage(
          requestIsCurrent: any(named: 'requestIsCurrent'),
          transferPurpose: AiTransferPurpose.chat,
          transferOperation: any(named: 'transferOperation'),
          modelId: any(named: 'modelId'),
          messages: captureAny(named: 'messages'),
          temperature: any(named: 'temperature'),
          maxTokens: any(named: 'maxTokens'),
          reasoningEffort: any(named: 'reasoningEffort'),
          topP: any(named: 'topP'),
          topK: any(named: 'topK'),
          minP: any(named: 'minP'),
          topA: any(named: 'topA'),
          frequencyPenalty: any(named: 'frequencyPenalty'),
          presencePenalty: any(named: 'presencePenalty'),
          repetitionPenalty: any(named: 'repetitionPenalty'),
          seed: any(named: 'seed'),
          stopSequences: any(named: 'stopSequences'),
          supportsImageGeneration: any(named: 'supportsImageGeneration'),
          zdrEnabled: any(named: 'zdrEnabled'),
          webSearchEnabled: any(named: 'webSearchEnabled'),
          webSearchSettings: any(named: 'webSearchSettings'),
          tools: captureAny(named: 'tools'),
          cancelToken: any(named: 'cancelToken'),
        ),
      ).captured;
      return (
        messages: captured[0] as List<ChatMessage>,
        tools: captured[1] as List<Map<String, dynamic>>?,
      );
    }

    Future<({int conversationId, int failedMessageId})> seedConversation({
      String? agentSettings,
    }) async {
      final conv = await insertTestConversation(db, title: 'Retry Conv');
      if (agentSettings != null) {
        await (db.update(
          db.conversations,
        )..where((t) => t.id.equals(conv.id))).write(
          ConversationsCompanion(agentSettings: drift.Value(agentSettings)),
        );
      }
      await insertTestMessage(
        db,
        conversationId: conv.id,
        content: 'question?',
        role: tables.MessageRole.user,
      );
      final failed = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: '',
        role: tables.MessageRole.assistant,
        status: tables.MessageStatus.failed,
      );
      return (conversationId: conv.id, failedMessageId: failed.id);
    }

    test('offline retry rehydrates documents from an earlier turn', () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'chat_retry_attachment_',
      );
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });
      final file = File('${tempDir.path}/facts.txt');
      await file.writeAsString('Second-page detail: Zagreb.');
      final conv = await insertTestConversation(db, title: 'Retry document');
      final firstUser = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: 'Read the document.',
        role: tables.MessageRole.user,
      );
      await container
          .read(attachmentRepositoryProvider)
          .createAttachment(
            messageId: firstUser.id,
            filePath: file.path,
            fileName: 'facts.txt',
            type: tables.AttachmentType.document,
            fileSize: await file.length(),
            mimeType: 'text/plain',
          );
      await insertTestMessage(
        db,
        conversationId: conv.id,
        content: 'I read it.',
        role: tables.MessageRole.assistant,
      );
      await insertTestMessage(
        db,
        conversationId: conv.id,
        content: 'Explain the second page.',
        role: tables.MessageRole.user,
      );
      final failed = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: '',
        role: tables.MessageRole.assistant,
        status: tables.MessageStatus.failed,
      );

      final capture = await runRetryAndCapture(
        conversationId: conv.id,
        failedMessageId: failed.id,
      );

      expect(
        capture.messages
            .firstWhere((message) => message.role == 'user')
            .content,
        contains('Second-page detail: Zagreb.'),
      );
      expect(capture.messages.last.content, 'Explain the second page.');
    });

    test(
      'retry rejects a missing historical file before provider start',
      () async {
        final conv = await insertTestConversation(
          db,
          title: 'Missing document',
        );
        final user = await insertTestMessage(
          db,
          conversationId: conv.id,
          content: 'Read the document.',
          role: tables.MessageRole.user,
        );
        await container
            .read(attachmentRepositoryProvider)
            .createAttachment(
              messageId: user.id,
              filePath: '/definitely/missing/retry-document.txt',
              fileName: 'retry-document.txt',
              type: tables.AttachmentType.document,
              fileSize: 12,
              mimeType: 'text/plain',
            );
        final failed = await insertTestMessage(
          db,
          conversationId: conv.id,
          content: '',
          role: tables.MessageRole.assistant,
          status: tables.MessageStatus.failed,
        );

        await expectLater(
          service.retryMessage(
            conversationId: conv.id,
            failedMessageId: failed.id,
            model: testModelGpt4o,
          ),
          throwsA(isA<ChatHistoryAttachmentException>()),
        );
        verifyNever(
          () => mockOpenRouter.streamMessage(
            requestIsCurrent: any(named: 'requestIsCurrent'),
            transferPurpose: AiTransferPurpose.chat,
            transferOperation: any(named: 'transferOperation'),
            modelId: any(named: 'modelId'),
            messages: any(named: 'messages'),
            temperature: any(named: 'temperature'),
            maxTokens: any(named: 'maxTokens'),
            reasoningEffort: any(named: 'reasoningEffort'),
            topP: any(named: 'topP'),
            topK: any(named: 'topK'),
            minP: any(named: 'minP'),
            topA: any(named: 'topA'),
            frequencyPenalty: any(named: 'frequencyPenalty'),
            presencePenalty: any(named: 'presencePenalty'),
            repetitionPenalty: any(named: 'repetitionPenalty'),
            seed: any(named: 'seed'),
            stopSequences: any(named: 'stopSequences'),
            supportsImageGeneration: any(named: 'supportsImageGeneration'),
            zdrEnabled: any(named: 'zdrEnabled'),
            webSearchEnabled: any(named: 'webSearchEnabled'),
            webSearchSettings: any(named: 'webSearchSettings'),
            tools: any(named: 'tools'),
            cancelToken: any(named: 'cancelToken'),
          ),
        );
        expect(await db.select(db.messages).get(), hasLength(2));
      },
    );

    test('retry of an older failure excludes every newer branch', () async {
      final conv = await insertTestConversation(db, title: 'Older retry');
      await insertTestMessage(
        db,
        conversationId: conv.id,
        content: 'original question',
        role: tables.MessageRole.user,
      );
      final olderFailed = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: 'old failure',
        role: tables.MessageRole.assistant,
        status: tables.MessageStatus.failed,
      );
      for (var index = 0; index < 55; index++) {
        await insertTestMessage(
          db,
          conversationId: conv.id,
          content: 'newer branch $index',
          role: index.isEven
              ? tables.MessageRole.user
              : tables.MessageRole.assistant,
        );
      }

      final capture = await runRetryAndCapture(
        conversationId: conv.id,
        failedMessageId: olderFailed.id,
      );

      final conversationMessages = capture.messages
          .where((message) => message.role != 'system')
          .toList();
      expect(conversationMessages, hasLength(1));
      expect(conversationMessages.single.content, 'original question');
    });

    test('provider start failure preserves the failed message', () async {
      SharedPreferences.setMockInitialValues({});
      final seeded = await seedConversation();
      await (db.update(db.messages)
            ..where((message) => message.id.equals(seeded.failedMessageId)))
          .write(const MessagesCompanion(content: drift.Value('partial')));
      stubStream(error: StateError('provider start failed'));

      final session = await service.retryMessage(
        conversationId: seeded.conversationId,
        failedMessageId: seeded.failedMessageId,
        model: testModelGpt4o,
      );

      expect(session, isNotNull);
      final failed =
          await (db.select(db.messages)
                ..where((message) => message.id.equals(seeded.failedMessageId)))
              .getSingleOrNull();
      expect(failed, isNotNull);
      expect(failed!.content, 'partial');
      expect(failed.status, tables.MessageStatus.failed);
      expect(await db.select(db.messages).get(), hasLength(2));
    });

    test('Hermes rejects retry before budget or tool work', () async {
      final budget =
          container.read(budgetProvider.notifier) as _RecordingBudgetNotifier;
      budget.blockPaidTurns = true;
      final seeded = await seedConversation();
      await (db.update(
        db.conversations,
      )..where((row) => row.id.equals(seeded.conversationId))).write(
        const ConversationsCompanion(
          kind: drift.Value(tables.ConversationKind.hermesRelay),
        ),
      );

      final session = await service.retryMessage(
        conversationId: seeded.conversationId,
        failedMessageId: seeded.failedMessageId,
        model: testModelGpt4o,
      );

      expect(session, isNull);
      expect(budget.admissionSequence, 0);
      final failed = await (db.select(
        db.messages,
      )..where((row) => row.id.equals(seeded.failedMessageId))).getSingle();
      expect(failed.status, tables.MessageStatus.failed);
    });
  });
}
