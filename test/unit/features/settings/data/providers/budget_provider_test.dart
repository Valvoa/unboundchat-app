// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:unboundchat/services/api/openai_service.dart';
import 'package:unboundchat/services/api/gemini_service.dart';
import 'package:unboundchat/services/api/openrouter/model_retry_scope.dart';
import 'package:unboundchat/services/chat/title_generation_service.dart';

import 'package:drift/native.dart';
import 'package:flutter/widgets.dart' show Locale;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/utils/hash_utils.dart';
import 'package:unboundchat/home_shell_gate.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/settings/data/models/budget_settings.dart';
import 'package:unboundchat/features/settings/data/providers/budget_provider.dart';
import 'package:unboundchat/features/settings/data/providers/budget_warning_localizer.dart';
import 'package:unboundchat/features/settings/data/repositories/cost_event_repository.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/cost/cost_reservation_ledger.dart';
import 'package:unboundchat/services/cost/cost_reservation_journal.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/chat/chat_streaming_service.dart';
import 'package:unboundchat/services/chat/streaming/streaming_orchestrator.dart';
import 'package:unboundchat/services/free_tier/free_tier_providers.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';

import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/services/agent/agent_orchestrator_service.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';
import '../../../../../helpers/silent_error_log_capture.dart';
import '../../../../services/agent/runtime/facade/runtime_facade_harness.dart';

import '../../../../../helpers/mock_services.dart';
import '../../../../../helpers/test_provider_overrides.dart';

class _TitleTransport implements HttpClientAdapter {
  int? status;
  int sends = 0;
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    sends++;
    if (sends == 2) {
      final reply = options.path.contains('chat/completions')
          ? '{"choices":[{"delta":{"content":"ok"},"finish_reason":"stop"}]}'
          : '{"candidates":[{"content":{"parts":[{"text":"ok"}]},"finishReason":"STOP"}]}';
      return ResponseBody.fromString(
        'data: $reply\n\ndata: [DONE]\n\n',
        200,
        headers: {
          Headers.contentTypeHeader: ['text/event-stream'],
        },
      );
    }
    if (status == null) {
      throw DioException.connectionError(
        requestOptions: options,
        reason: 'cut',
      );
    }
    return ResponseBody.fromString(
      '{"error":{"message":"refused"}}',
      status!,
      headers: {
        Headers.contentTypeHeader: ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

class _ReadableCostRepository extends CostEventRepository {
  _ReadableCostRepository(super.db);
  String? failingHash;
  bool failAll = false;
  int? successfulReadsRemaining;
  int fullLedgerSubscriptions = 0;
  int generationReads = 0;
  @override
  Stream<List<CostEvent>> watchCommittedEvents() {
    fullLedgerSubscriptions++;
    return super.watchCommittedEvents();
  }

  @override
  Future<CostEvent?> findGeneration(String id) {
    generationReads++;
    return super.findGeneration(id);
  }

  @override
  Future<double> getCostInDateRange(
    DateTime start,
    DateTime end, {
    String? apiKeyHash,
  }) {
    if (successfulReadsRemaining != null) {
      if (successfulReadsRemaining == 0) {
        throw StateError('fixture direct refresh unavailable');
      }
      successfulReadsRemaining = successfulReadsRemaining! - 1;
    }
    if (failAll || (failingHash != null && failingHash == apiKeyHash)) {
      throw StateError('fixture aggregate unavailable');
    }
    return super.getCostInDateRange(start, end, apiKeyHash: apiKeyHash);
  }
}

class _NetworkFixture extends Notifier<NetworkStatus> {
  @override
  NetworkStatus build() => NetworkStatus.online;

  void setStatus(NetworkStatus value) => state = value;
}

final _networkFixture = NotifierProvider<_NetworkFixture, NetworkStatus>(
  _NetworkFixture.new,
);

class _Preferences extends Mock implements SharedPreferences {}

class _TimerCostRepository extends Mock implements CostEventRepository {}

// Runs the real cost dispatch used by the runtime bridge, with real budget holds.
class _AudioAdmissionGateway extends CountingGateway {
  _AudioAdmissionGateway(this.orchestrator);
  final AgentOrchestratorService orchestrator;
  GenerationAdmissionReservation? dispatched;

  @override
  Future<GenerationAdmissionReservation?> admitPaidModelCall(
    RuntimeTurnScope turn,
    UnifiedModel model,
  ) async => dispatched = await orchestrator.runtimeV2AdmitPaidCall(
    model: model,
    token: turn.token,
  );
}

class _BudgetWriteStore extends InMemorySharedPreferencesStore {
  _BudgetWriteStore() : super.empty();
  final writes = <Completer<bool>>[];
  final values = <String>[];
  bool failReads = false;
  @override
  Future<Map<String, Object>> getAll() async {
    if (failReads) throw StateError('private-canary');
    return super.getAll();
  }

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if (!key.endsWith('budget_settings')) {
      return super.setValue(valueType, key, value);
    }
    final completion = Completer<bool>();
    writes.add(completion);
    values.add(value as String);
    final accepted = await completion.future;
    if (accepted) {
      await super.setValue(valueType, key, value);
    }
    return accepted;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    registerFallbackValue(ApiProvider.openRouter);
    registerFallbackValue(DateTime.utc(2026));
    registerFallbackValue(<String>[]);
  });

  test('UTC periods stay calendar-aligned across a DST transition', () {
    final beforeDst = utcBudgetPeriodBounds(
      DateTime.parse('2026-03-29T00:30:00+01:00'),
    );
    final afterDst = utcBudgetPeriodBounds(
      DateTime.parse('2026-03-30T00:30:00+02:00'),
    );

    expect(beforeDst.dayStart, DateTime.utc(2026, 3, 28));
    expect(beforeDst.nextDay, DateTime.utc(2026, 3, 29));
    expect(afterDst.dayStart, DateTime.utc(2026, 3, 29));
    expect(afterDst.nextDay, DateTime.utc(2026, 3, 30));
    expect(
      afterDst.nextDay.difference(afterDst.dayStart),
      const Duration(days: 1),
    );
  });

  test('local totals filter out spend from historical API keys', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final repository = CostEventRepository(db);
    final now = DateTime.utc(2026, 7, 24, 12);
    await repository.recordCostEvent(
      apiKeyHash: 'current-key',
      modelId: 'model',
      cost: 1.25,
      createdAt: now,
    );
    await repository.recordCostEvent(
      apiKeyHash: 'old-key',
      modelId: 'model',
      cost: 9.75,
      createdAt: now,
    );

    final total = await repository.getCostInDateRange(
      DateTime.utc(2026, 7, 24),
      DateTime.utc(2026, 7, 25),
      apiKeyHash: 'current-key',
    );

    expect(total, 1.25);
  });

  test('unsettled holds survive age and month rollover', () {
    final ledger = CostReservationLedger();
    const identity = LocalDataIdentity.guest();
    ledger.reserve(
      identity: identity,
      generationId: 'old',
      amount: 2,
      provider: ApiProviderType.openRouter,
      modelId: 'model',
      now: DateTime.utc(2026, 9, 1),
    );
    expect(ledger.totals(identity, DateTime.utc(2026, 9, 20)).monthly, 2);
    expect(ledger.activeCount(identity, DateTime.utc(2026, 10, 1)), 1);
    expect(ledger.totals(identity, DateTime.utc(2026, 10, 1)).monthly, 0);
  });

  test('shared fixture keeps live committed cost observation', () async {
    final fixture = createTestOverrides();
    final container = ProviderContainer(overrides: fixture.overrides);
    final repository = container.read(costEventRepositoryProvider);
    final initial = Completer<void>();
    final imported = Completer<void>();
    final subscription = repository.watchCommittedEvents().listen((events) {
      if (!initial.isCompleted) initial.complete();
      if (events.any((event) => event.generationId == 'live-generation') &&
          !imported.isCompleted) {
        imported.complete();
      }
    });
    try {
      await initial.future;
      await repository.insertSyncedEvent(
        syncId: 'live-import',
        apiKeyHash: 'key',
        modelId: 'model',
        generationId: 'live-generation',
        cost: 1,
        createdAt: DateTime.utc(2026),
      );
      await imported.future.timeout(const Duration(seconds: 2));
    } finally {
      await subscription.cancel();
      container.dispose();
      await fixture.db.close();
    }
  });

  group('budget settlement timer lifetime', () {
    late ProviderContainer owner;
    late CostReservationLedger ledger;
    late MockOpenRouterService api;
    late StreamController<List<CostEvent>> committed;
    const identity = LocalDataIdentity.guest();

    setUp(() {
      SharedPreferences.setMockInitialValues({});
      final storage = MockSecureStorageService();
      final values = <String, String>{};
      when(() => storage.localDataIdentity).thenReturn(identity);
      when(
        () => storage.read(any()),
      ).thenAnswer((call) async => values[call.positionalArguments[0]]);
      when(() => storage.write(any(), any())).thenAnswer((call) async {
        values[call.positionalArguments[0] as String] =
            call.positionalArguments[1] as String;
      });
      when(() => storage.getApiKey(any())).thenAnswer((_) async => 'fixture');
      final repository = _TimerCostRepository();
      committed = StreamController<List<CostEvent>>.broadcast();
      when(
        () => repository.getCostInDateRange(
          any(),
          any(),
          apiKeyHash: any(named: 'apiKeyHash'),
        ),
      ).thenAnswer((_) async => 0);
      when(
        () => repository.findGeneration(any()),
      ).thenAnswer((_) async => null);
      when(
        () => repository.watchCommittedChanges(),
      ).thenAnswer((_) => committed.stream.map((_) {}));
      when(() => repository.findGenerations(any())).thenAnswer((_) async => []);
      api = MockOpenRouterService();
      when(() => api.isFreeTier).thenReturn(false);
      when(() => api.getBalance()).thenAnswer(
        (_) async => const OpenRouterBalance(
          usage: 0,
          usageDaily: 0,
          usageWeekly: 0,
          usageMonthly: 0,
          isFreeTier: false,
        ),
      );
      ledger = CostReservationLedger();
      owner = ProviderContainer(
        overrides: [
          budgetProvider.overrideWith(
            () => BudgetNotifier(now: () => DateTime.utc(2026, 11, 16)),
          ),
          networkStatusProvider.overrideWith(
            (ref) => ref.watch(_networkFixture),
          ),
          secureStorageProvider.overrideWithValue(storage),
          costEventRepositoryProvider.overrideWithValue(repository),
          costReservationLedgerProvider.overrideWithValue(ledger),
          asyncOpenRouterServiceProvider.overrideWith((_) async => api),
          isFreeTierModeProvider.overrideWith((_) async => false),
        ],
      );
    });

    tearDown(() async {
      owner.dispose();
      await committed.close();
    });

    testWidgets('offline recovery holds rows once and coalesces reconnects', (
      tester,
    ) async {
      await SettlementTimerProbe((duration) => tester.pump(duration)).run((
        clock,
      ) async {
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        owner.read(_networkFixture.notifier).setStatus(NetworkStatus.offline);
        var calls = 0;
        final response = Completer<GenerationInfo?>();
        final recoveredResponse = Completer<GenerationInfo?>();
        when(() => api.getGenerationInfo('pending')).thenAnswer((_) {
          calls++;
          return calls == 1 ? response.future : recoveredResponse.future;
        });
        ledger.reserve(
          identity: identity,
          generationId: 'pending',
          amount: 3,
          provider: ApiProviderType.openRouter,
          modelId: 'model',
          operationId: 'operation',
          now: DateTime.utc(2026, 11, 16),
        );
        owner.read(budgetProvider);
        await clock.flushMicrotasks();
        await clock.elapse(const Duration(seconds: 1));
        expect(calls, 0, reason: 'known offline must not look up held rows');
        await clock.elapse(const Duration(seconds: 30));
        final receipt = lines.singleWhere(
          (line) => line.contains('event=settings.budget_recovery.observed'),
        );
        expect(receipt, contains('INFO'));
        expect(receipt, contains('heldRowCount=1'));
        expect(receipt, contains('reason=offline'));
        expect(receipt, contains('errorCode=network_unavailable'));
        expect(ledger.entries(identity).single.amount, 3);
        owner.read(_networkFixture.notifier).setStatus(NetworkStatus.online);
        await clock.flushMicrotasks();
        expect(calls, 1);
        committed.add([]);
        await clock.flushMicrotasks();
        expect(calls, 1);
        owner.read(_networkFixture.notifier).setStatus(NetworkStatus.offline);
        await clock.flushMicrotasks();
        response.complete(
          const GenerationInfo(id: 'pending', totalCost: 3, model: 'model'),
        );
        await clock.flushMicrotasks();
        expect(ledger.entries(identity).single.amount, 3);
        expect(
          lines.where(
            (line) => line.contains('event=settings.budget_recovery.observed'),
          ),
          hasLength(2),
        );
        owner.read(_networkFixture.notifier).setStatus(NetworkStatus.unknown);
        await clock.flushMicrotasks();
        owner.read(_networkFixture.notifier).setStatus(NetworkStatus.online);
        await clock.flushMicrotasks();
        expect(calls, 2);
        committed.add([]);
        await clock.flushMicrotasks();
        expect(calls, 2);
        owner.dispose();
        recoveredResponse.complete(null);
        await clock.flushMicrotasks();
        expect(ledger.entries(identity).single.amount, 3);
      });
    });

    testWidgets('online provider refusal retains bounded failure receipt', (
      tester,
    ) async {
      await SettlementTimerProbe((duration) => tester.pump(duration)).run((
        clock,
      ) async {
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        when(() => api.getGenerationInfo('pending')).thenAnswer(
          (_) async => throw OpenRouterException(
            'refusal',
            code: ApiErrorCode.authError,
            statusCode: 401,
          ),
        );
        ledger.reserve(
          identity: identity,
          generationId: 'pending',
          amount: 3,
          provider: ApiProviderType.openRouter,
          modelId: 'model',
          operationId: 'operation',
          now: DateTime.utc(2026, 11, 16),
        );
        owner.read(budgetProvider);
        await clock.flushMicrotasks();
        await clock.elapse(const Duration(seconds: 1));
        final receipt = lines.singleWhere(
          (line) => line.contains('event=performance.bounded_operation.failed'),
        );
        expect(receipt, contains('ERROR'));
        expect(
          receipt,
          contains('boundedEvent=chat_generation_cost_fetch_timed_out'),
        );
        expect(receipt, contains('errorCode=provider_authentication_failed'));
        expect(ledger.entries(identity).single.amount, 3);
        owner.dispose();
        await clock.flushMicrotasks();
      });
    });

    testWidgets('reading an empty budget starts no recovery timer', (
      tester,
    ) async {
      await SettlementTimerProbe((duration) => tester.pump(duration)).run((
        clock,
      ) async {
        owner.read(budgetProvider);
        await clock.flushMicrotasks();
        expect(owner.read(budgetProvider).isResolved, isTrue);
        expect(ledger.journalReady(identity), isTrue);
        expect(clock.pendingTimers, isEmpty);
        owner.dispose();
        await clock.flushMicrotasks();
        expect(clock.pendingTimers, isEmpty);
      });
    });

    testWidgets('a later paid reservation starts recovery after an idle read', (
      tester,
    ) async {
      await SettlementTimerProbe((duration) => tester.pump(duration)).run((
        clock,
      ) async {
        final budget = owner.read(budgetProvider.notifier);
        await clock.flushMicrotasks();
        expect(clock.pendingTimers, isEmpty);
        budget.reserveGenerationCost(
          identity: identity,
          generationId: 'later',
          amount: null,
          provider: ApiProviderType.openRouter,
          modelId: 'model',
        );
        expect(clock.pendingTimers, isNotEmpty);
        owner.dispose();
        await clock.flushMicrotasks();
        expect(clock.pendingTimers, isEmpty);
        expect(ledger.entries(identity).single.amount, isNull);
      });
    });

    testWidgets('an idle journal write failure starts recovery', (
      tester,
    ) async {
      await SettlementTimerProbe((duration) => tester.pump(duration)).run((
        clock,
      ) async {
        owner.read(budgetProvider);
        await clock.flushMicrotasks();
        expect(clock.pendingTimers, isEmpty);
        final storage = owner.read(secureStorageProvider);
        when(
          () => storage.write(any(), any()),
        ).thenThrow(StateError('storage unavailable'));
        committed.add([]);
        await clock.flushMicrotasks();
        expect(ledger.journalReady(identity), isFalse);
        expect(clock.pendingTimers, isNotEmpty);
        owner.dispose();
        await clock.flushMicrotasks();
        expect(clock.pendingTimers, isEmpty);
      });
    });

    for (final lookupPending in [false, true]) {
      testWidgets(
        'dispose cancels recovery waits; lookupPending=$lookupPending',
        (tester) async {
          await SettlementTimerProbe((duration) => tester.pump(duration)).run((
            clock,
          ) async {
            final response = Completer<GenerationInfo?>();
            when(() => api.getGenerationInfo('pending')).thenAnswer(
              (_) => lookupPending ? response.future : Future.value(null),
            );
            ledger.reserve(
              identity: identity,
              generationId: 'pending',
              amount: null,
              provider: ApiProviderType.openRouter,
              modelId: 'model',
              operationId: 'operation',
              now: DateTime.now(),
            );
            owner.read(budgetProvider);
            await clock.flushMicrotasks();
            await clock.elapse(const Duration(seconds: 1));
            verify(() => api.getGenerationInfo('pending')).called(1);
            expect(clock.pendingTimers, isNotEmpty);

            owner.dispose();
            await clock.flushMicrotasks();
            expect(clock.pendingTimers, isEmpty);
            expect(ledger.entries(identity).single.amount, isNull);
            response.complete(
              const GenerationInfo(id: 'pending', totalCost: 0, model: 'model'),
            );
            await clock.flushMicrotasks();
            expect(ledger.entries(identity), hasLength(1));
            expect(clock.pendingTimers, isEmpty);
          });
        },
      );
    }
  });

  group('BudgetNotifier', () {
    late AppDatabase db;
    late MockSecureStorageService storage;
    late _ReadableCostRepository readableRepository;
    late MockOpenRouterService openRouter;
    late ProviderContainer container;
    var isFreeTierMode = false;
    Completer<SharedPreferences>? preferencesLoad;
    SharedPreferences? preferencesOverride;
    Future<void> Function()? admissionCommitGate;
    final initialNow = DateTime.utc(2026, 7, 24, 23, 59);
    var now = initialNow;
    late _TitleTransport transport;

    setUp(() {
      now = initialNow;
      transport = _TitleTransport();
      SharedPreferences.setMockInitialValues({});
      db = AppDatabase.forTesting(NativeDatabase.memory());
      readableRepository = _ReadableCostRepository(db);
      storage = MockSecureStorageService();
      final durable = <String, String>{};
      when(
        () => storage.localDataIdentity,
      ).thenAnswer((_) => container.read(localDataIdentityProvider));
      when(() => storage.read(any())).thenAnswer(
        (call) async =>
            durable['${storage.localDataIdentity.safeLabel}:${call.positionalArguments[0]}'],
      );
      when(() => storage.write(any(), any())).thenAnswer((call) async {
        durable['${storage.localDataIdentity.safeLabel}:${call.positionalArguments[0]}'] =
            call.positionalArguments[1] as String;
      });
      when(() => storage.delete(any())).thenAnswer((call) async {
        durable.remove(
          '${storage.localDataIdentity.safeLabel}:${call.positionalArguments[0]}',
        );
      });
      openRouter = MockOpenRouterService();
      isFreeTierMode = false;
      preferencesLoad = null;
      preferencesOverride = null;
      admissionCommitGate = null;
      when(() => storage.getApiKey(any())).thenAnswer((_) async => null);
      when(
        () => storage.getApiKey(ApiProvider.openRouter),
      ).thenAnswer((_) async => 'current-api-key');
      when(() => openRouter.isFreeTier).thenReturn(false);
      container = ProviderContainer(
        overrides: [
          networkStatusProvider.overrideWith(
            (ref) => ref.watch(_networkFixture),
          ),
          databaseProvider.overrideWithValue(db),
          secureStorageProvider.overrideWithValue(storage),
          isFreeTierModeProvider.overrideWith((_) async => isFreeTierMode),
          costEventRepositoryProvider.overrideWith((_) => readableRepository),
          asyncOpenAIServiceProvider.overrideWith(
            (_) async => OpenAIService(
              apiKey: 'synthetic',
              dio: Dio()..httpClientAdapter = transport,
            ),
          ),
          asyncGeminiServiceProvider.overrideWith(
            (_) async => GeminiService(
              apiKey: 'synthetic',
              dio: Dio()..httpClientAdapter = transport,
            ),
          ),
          asyncOpenRouterServiceProvider.overrideWith((_) async => openRouter),
          localDataSharedPreferencesProvider.overrideWith((ref, identity) {
            return preferencesLoad?.future ??
                (preferencesOverride == null
                    ? SharedPreferences.getInstance()
                    : Future.value(preferencesOverride));
          }),
          budgetProvider.overrideWith(
            () => BudgetNotifier(
              now: () => now,
              beforeAdmissionCommit: () async {
                await admissionCommitGate?.call();
              },
            ),
          ),
        ],
      );
    });

    tearDown(() async {
      container.dispose();
      await db.close();
    });

    test('startup follows the budget across sign-in and sign-out', () async {
      const guest = LocalDataIdentity.guest();
      final a = LocalDataIdentity.authenticated('account-a');
      final b = LocalDataIdentity.authenticated('account-b');
      final preferences = await SharedPreferences.getInstance();
      final started = <LocalDataIdentity>[];
      // The app is already open and has resolved the guest budget.
      await container.read(budgetProvider.notifier).shouldBlockSending();
      for (final identity in [a, b, a, guest]) {
        preferencesLoad = Completer<SharedPreferences>();
        container.invalidate(localDataSharedPreferencesProvider(identity));
        container
            .read(localDataIdentityProvider.notifier)
            .setForTesting(identity);
        await container.pump();
        final count = started.length;
        final startup = startHomeShellRuntimeServices(
          refreshModels: () async {},
          initializeBudget: () => initializeHomeShellBudget(container.read),
          migrate: () async {},
          isCurrent: () =>
              container.read(localDataIdentityProvider) == identity,
          startSync: () async => started.add(identity),
          startBackground: () async {},
        );
        await container.pump();
        expect(container.read(budgetProvider).isResolved, isFalse);
        expect(started, hasLength(count));
        preferencesLoad!.complete(preferences);
        await container.read(budgetProvider.notifier).waitForResolution();
        expect(container.read(budgetProvider).isResolved, isTrue);
        // Normal initialization must finish without the startup fallback.
        await startup.timeout(const Duration(seconds: 2));
        expect(started, hasLength(count + 1));
      }
      expect(started, [a, b, a, guest]);
    });

    test(
      'startup timeout never grants paid admission before the account cap loads',
      () async {
        final identity = LocalDataIdentity.authenticated('capped');
        container
            .read(localDataIdentityProvider.notifier)
            .setForTesting(identity);
        SharedPreferences.setMockInitialValues({
          localDataPreferenceKey(identity, 'budget_settings'):
              const BudgetSettings(dailyLimit: 0, blockOnExceed: true).encode(),
        });
        preferencesLoad = Completer<SharedPreferences>();
        var syncStarted = false;
        final startup = startHomeShellRuntimeServices(
          refreshModels: () async {},
          initializeBudget: () => initializeHomeShellBudget(container.read),
          migrate: () async {},
          isCurrent: () => true,
          startSync: () async => syncStarted = true,
          startBackground: () async {},
        );
        var decided = false;
        final admission = container
            .read(budgetProvider.notifier)
            .reserveGenerationAdmission(
              identity: identity,
              provider: ApiProviderType.openRouter,
              modelId: 'paid',
            )
            .whenComplete(() => decided = true);
        await startup;
        expect(syncStarted, isTrue);
        expect(decided, isFalse);
        preferencesLoad!.complete(await SharedPreferences.getInstance());
        expect(await admission, isNull);
        expect(container.read(budgetProvider).dailyLimit, 0);
      },
    );

    for (final failure in ['refused', 'exception', 'timeout']) {
      test(
        'budget saves await durable acknowledgement and serialize retries ($failure)',
        () async {
          final notifier = container.read(budgetProvider.notifier);
          await notifier.waitForResolution();
          final old = container.read(budgetProvider);
          final previous = SharedPreferencesStorePlatform.instance;
          final store = _BudgetWriteStore();
          addTearDown(() {
            for (final write in store.writes) {
              if (!write.isCompleted) write.complete(false);
            }
          });
          SharedPreferencesStorePlatform.instance = store;
          addTearDown(() => SharedPreferencesStorePlatform.instance = previous);
          final logs = SilentErrorLogCapture()..install();
          addTearDown(logs.clear);
          final first = notifier.updateSettings(old.copyWith(dailyLimit: 1));
          final firstOutcome = first;
          await Future<void>.delayed(Duration.zero);
          expect(container.read(budgetProvider).dailyLimit, old.dailyLimit);
          final second = notifier.updateSettings(old.copyWith(dailyLimit: 2));
          await Future<void>.delayed(Duration.zero);
          expect(store.writes, hasLength(1));
          if (failure == 'timeout') {
            store.writes.first.completeError(
              TimeoutException('private-canary'),
            );
          } else if (failure == 'exception') {
            store.writes.first.completeError(StateError('private-canary'));
          } else {
            store.writes.first.complete(false);
          }
          expect(
            await firstOutcome,
            failure == 'timeout'
                ? BudgetSaveOutcome.unknown
                : BudgetSaveOutcome.failed,
          );
          await Future<void>.delayed(Duration.zero);
          expect(container.read(budgetProvider).dailyLimit, old.dailyLimit);
          expect(store.writes, hasLength(2));
          store.writes.last.complete(true);
          await second;
          expect(container.read(budgetProvider).dailyLimit, 2);
          expect(
            logs.lines.join('\n'),
            contains(
              'event=settings.budget_settings_save.${failure == 'timeout' ? 'timed_out' : 'failed'}',
            ),
          );
          expect(
            logs.lines.join('\n'),
            contains(
              'errorCode=budget_settings_persist_${failure == 'timeout' ? 'unknown' : 'failed'}',
            ),
          );
          expect(logs.lines.join('\n'), isNot(contains('private-canary')));
          final prefs = await SharedPreferences.getInstance();
          await prefs.reload();
          expect(
            BudgetSettings.decode(
              prefs.getString('budget_settings')!,
            ).dailyLimit,
            2,
          );
        },
      );
    }

    test(
      'rebuild waits for an old save before loading its speculative preference cache',
      () async {
        final notifier = container.read(budgetProvider.notifier);
        await notifier.waitForResolution();
        final old = container.read(budgetProvider);
        final previous = SharedPreferencesStorePlatform.instance;
        final store = _BudgetWriteStore();
        SharedPreferencesStorePlatform.instance = store;
        addTearDown(() => SharedPreferencesStorePlatform.instance = previous);
        addTearDown(() {
          for (final write in store.writes) {
            if (!write.isCompleted) write.complete(false);
          }
        });
        final logs = SilentErrorLogCapture()..install();
        addTearDown(logs.clear);
        final save = notifier.updateSettings(old.copyWith(dailyLimit: 1));
        final result = save;
        await Future<void>.delayed(Duration.zero);
        container.invalidate(budgetProvider);
        final rebuilt = container.read(budgetProvider.notifier);
        expect(container.read(budgetProvider).isResolved, isFalse);
        await Future<void>.delayed(Duration.zero);
        expect(container.read(budgetProvider).isResolved, isFalse);
        store.writes.single.complete(true);
        expect(await result, BudgetSaveOutcome.ownerChanged);
        await rebuilt.waitForResolution();
        expect(container.read(budgetProvider).dailyLimit, 1);
        expect(
          logs.lines.join('\n'),
          contains('event=settings.budget_settings_save.cancelled'),
        );
      },
    );

    test(
      'failed cache reconciliation stays unresolved after a rebuild',
      () async {
        final notifier = container.read(budgetProvider.notifier);
        await notifier.waitForResolution();
        final old = container.read(budgetProvider);
        final previous = SharedPreferencesStorePlatform.instance;
        final store = _BudgetWriteStore()..failReads = true;
        SharedPreferencesStorePlatform.instance = store;
        addTearDown(() => SharedPreferencesStorePlatform.instance = previous);
        addTearDown(() {
          for (final write in store.writes) {
            if (!write.isCompleted) write.complete(false);
          }
        });
        final logs = SilentErrorLogCapture()..install();
        addTearDown(logs.clear);
        final save = notifier.updateSettings(old.copyWith(dailyLimit: 100));
        final result = save;
        await Future<void>.delayed(Duration.zero);
        store.writes.single.complete(false);
        expect(await result, BudgetSaveOutcome.failed);
        expect(container.read(budgetProvider).dailyLimit, old.dailyLimit);
        container.invalidate(budgetProvider);
        await container.read(budgetProvider.notifier).waitForResolution();
        expect(container.read(budgetProvider).isResolved, isFalse);
        expect(
          logs.lines.join('\n'),
          contains('event=settings.budget_settings_load.degraded'),
        );
        expect(logs.lines.join('\n'), contains('errorCode=async_read_failed'));
        expect(
          logs.lines.join('\n'),
          contains('event=settings.budget_settings_save.failed'),
        );
        expect(logs.lines.join('\n'), isNot(contains('private-canary')));
      },
    );

    test(
      'a stale budget editor cannot save another account and reports ownership',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final notifier = container.read(budgetProvider.notifier);
        await notifier.waitForResolution();
        expect(
          await notifier.updateSettings(
            const BudgetSettings(dailyLimit: 1),
            expectedIdentity: LocalDataIdentity.authenticated('other-account'),
          ),
          BudgetSaveOutcome.ownerChanged,
        );
        expect(container.read(budgetProvider).dailyLimit, isNull);
        expect(logs.join('\n'), contains('phase=settings_save_owner_changed'));
        expect(logs.join('\n'), contains('errorCode=operation_invalid_state'));
      },
    );

    for (final throwsError in [false, true]) {
      test(
        'budget write confirms persistence before publication throws=$throwsError',
        () async {
          final prefs = _Preferences();
          when(() => prefs.getString(any())).thenReturn(null);
          when(prefs.reload).thenAnswer((_) async {});
          final write = Completer<bool>();
          when(
            () => prefs.setString(any(), any()),
          ).thenAnswer((_) => write.future);
          preferencesOverride = prefs;
          final logs = <String>[];
          AppLogger.instance.installSessionSink(logs.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          final notifier = container.read(budgetProvider.notifier);
          await notifier.waitForResolution();
          final saving = notifier.updateSettings(
            const BudgetSettings(dailyLimit: 1),
          );
          await Future<void>.delayed(Duration.zero);
          expect(container.read(budgetProvider).dailyLimit, isNull);
          if (throwsError) {
            write.completeError(StateError('private-canary'));
          } else {
            write.complete(false);
          }
          expect(await saving, BudgetSaveOutcome.failed);
          expect(container.read(budgetProvider).dailyLimit, isNull);
          expect(
            logs.join('\n'),
            contains('event=settings.budget_settings_save.failed'),
          );
          expect(
            logs.join('\n'),
            contains('errorCode=budget_settings_persist_failed'),
          );
          expect(logs.join('\n'), isNot(contains('private-canary')));
          when(
            () => prefs.setString(any(), any()),
          ).thenAnswer((_) async => true);
          expect(
            await notifier.updateSettings(const BudgetSettings(dailyLimit: 0)),
            BudgetSaveOutcome.saved,
          );
          expect(container.read(budgetProvider).dailyLimit, 0);
          expect(
            await notifier.updateSettings(const BudgetSettings()),
            BudgetSaveOutcome.saved,
          );
          expect(container.read(budgetProvider).dailyLimit, isNull);
        },
      );
    }

    for (final remote in [false, true]) {
      for (final failure in ['aggregate', 'direct', 'attribution']) {
        test(
          'incomplete $failure spending blocks admission remote=$remote',
          () async {
            final logs = <String>[];
            AppLogger.instance.installSessionSink(logs.add);
            addTearDown(AppLogger.instance.clearSessionSink);
            when(() => openRouter.isFreeTier).thenReturn(!remote);
            when(() => openRouter.getBalance()).thenAnswer(
              (_) async => const OpenRouterBalance(
                usage: 0,
                usageDaily: 0,
                usageWeekly: 0,
                usageMonthly: 0,
                isFreeTier: false,
              ),
            );
            when(
              () => storage.getApiKey(ApiProvider.openAi),
            ).thenAnswer((_) async => 'direct-key');
            if (failure == 'aggregate') readableRepository.failAll = true;
            if (failure == 'direct') {
              readableRepository.failingHash = hashApiKeyForCostBucket(
                bucket: 'direct_openAi',
                apiKey: 'direct-key',
              );
            }
            if (failure == 'attribution') {
              when(
                () => storage.getApiKey(ApiProvider.openAi),
              ).thenThrow(StateError('fixture attribution unavailable'));
            }
            final notifier = container.read(budgetProvider.notifier);
            await notifier.updateSettings(
              const BudgetSettings(dailyLimit: 1, blockOnExceed: true),
            );
            await notifier.recalculate();
            expect(await notifier.shouldBlockSending(), isTrue);
            expect(notifier.checkBudgetStatus(), BudgetStatus.unavailable);
            expect(notifier.source, BudgetSource.unavailable);
            expect(
              logs.join('\n'),
              contains(
                failure == 'attribution'
                    ? 'settings.budget_attribution.degraded'
                    : 'settings.budget_totals.degraded',
              ),
            );
            readableRepository.failAll = false;
            readableRepository.failingHash = null;
            when(
              () => storage.getApiKey(ApiProvider.openAi),
            ).thenAnswer((_) async => 'direct-key');
            await notifier.recalculate();
            expect(await notifier.shouldBlockSending(), isFalse);
          },
        );
      }
    }

    test(
      'failed direct refresh invalidates previously complete spending',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        when(
          () => storage.getApiKey(ApiProvider.openAi),
        ).thenAnswer((_) async => 'direct-key');
        when(() => openRouter.getBalance()).thenAnswer(
          (_) async => const OpenRouterBalance(
            usage: 0,
            usageDaily: 0,
            usageWeekly: 0,
            usageMonthly: 0,
            isFreeTier: false,
          ),
        );
        final notifier = container.read(budgetProvider.notifier);
        await notifier.updateSettings(
          const BudgetSettings(dailyLimit: 1, blockOnExceed: true),
        );
        await notifier.recalculate();
        expect(await notifier.shouldBlockSending(), isFalse);
        // The local three OR + three direct aggregates succeed; the second
        // direct read set, immediately before publishing the remote balance,
        // fails. Previously that failure left the old zero counters trusted.
        readableRepository.successfulReadsRemaining = 6;
        await notifier.recalculate();
        expect(await notifier.shouldBlockSending(), isTrue);
        expect(notifier.source, BudgetSource.unavailable);
        expect(logs.join('\n'), contains('phase=direct_refresh'));
        expect(logs.join('\n'), contains('errorCode=async_read_failed'));
        readableRepository.successfulReadsRemaining = null;
        await notifier.recalculate();
        expect(await notifier.shouldBlockSending(), isFalse);
      },
    );

    test(
      'zero cap remains blocking and invalid caps cannot replace it',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        when(() => openRouter.isFreeTier).thenReturn(true);
        final notifier = container.read(budgetProvider.notifier);
        await notifier.updateSettings(
          const BudgetSettings(dailyLimit: 0, blockOnExceed: true),
        );
        await notifier.recalculate();
        expect(await notifier.shouldBlockSending(), isTrue);
        expect(notifier.getBudgetWarning(), isA<BudgetLimitsWarning>());
        for (final cap in [double.nan, double.infinity, -1.0]) {
          await expectLater(
            notifier.updateSettings(BudgetSettings(dailyLimit: cap)),
            throwsArgumentError,
          );
          expect(container.read(budgetProvider).dailyLimit, 0);
          expect(await notifier.shouldBlockSending(), isTrue);
        }
        expect(logs.join('\n'), contains('phase=settings_validation'));
        expect(
          logs.join('\n'),
          contains('errorCode=operation_invalid_argument'),
        );
      },
    );

    test(
      'budget observation never materializes the permanent ledger',
      () async {
        when(() => openRouter.isFreeTier).thenReturn(true);
        final notifier = container.read(budgetProvider.notifier);
        await notifier.recalculate();
        expect(readableRepository.fullLedgerSubscriptions, 0);
        notifier.reserveGenerationCost(
          identity: const LocalDataIdentity.guest(),
          generationId: 'imported-hold',
          amount: 2,
          provider: ApiProviderType.openAi,
          modelId: 'model',
        );
        await readableRepository.insertSyncedEvent(
          syncId: 'imported-event',
          apiKeyHash: hashApiKey('current-api-key'),
          modelId: 'model',
          generationId: 'imported-hold',
          cost: 2,
          createdAt: now,
        );
        for (
          var i = 0;
          i < 100 && notifier.activeReservationCount() != 0;
          i++
        ) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(notifier.activeReservationCount(), 0);
        expect(notifier.dailySpend, 2);
        expect(readableRepository.generationReads, 0);
      },
    );

    test('restart recovery stays with A through A to B to A', () async {
      container.dispose();
      final a = LocalDataIdentity.authenticated('journal-a');
      final b = LocalDataIdentity.authenticated('journal-b');
      final databases = {
        a: AppDatabase.forTesting(
          NativeDatabase.memory(),
          localDataIdentity: a,
        ),
        b: AppDatabase.forTesting(
          NativeDatabase.memory(),
          localDataIdentity: b,
        ),
      };
      final stores = <LocalDataIdentity, MockSecureStorageService>{};
      final apis = <LocalDataIdentity, MockOpenRouterService>{};
      for (final owner in [a, b]) {
        addTearDown(databases[owner]!.close);
        final store = MockSecureStorageService();
        final values = <String, String>{};
        when(() => store.localDataIdentity).thenReturn(owner);
        when(
          () => store.read(any()),
        ).thenAnswer((call) async => values[call.positionalArguments[0]]);
        when(() => store.write(any(), any())).thenAnswer((call) async {
          values[call.positionalArguments[0] as String] =
              call.positionalArguments[1] as String;
        });
        when(() => store.getApiKey(any())).thenAnswer((_) async => null);
        when(
          () => store.getApiKey(ApiProvider.openRouter),
        ).thenAnswer((_) async => owner == a ? 'key-a' : 'key-b');
        stores[owner] = store;
        final api = MockOpenRouterService();
        when(() => api.isFreeTier).thenReturn(false);
        when(() => api.getBalance()).thenAnswer(
          (_) async => const OpenRouterBalance(
            usage: 0,
            usageDaily: 0,
            usageWeekly: 0,
            usageMonthly: 0,
            isFreeTier: false,
          ),
        );
        apis[owner] = api;
      }
      final entered = Completer<void>();
      final response = Completer<GenerationInfo?>();
      when(() => apis[a]!.getGenerationInfo('gen-a')).thenAnswer((_) {
        if (!entered.isCompleted) entered.complete();
        return response.future;
      });
      ProviderContainer reopen() {
        final next = ProviderContainer(
          overrides: [
            networkStatusProvider.overrideWith(
              (ref) => ref.watch(_networkFixture),
            ),
            databaseProvider.overrideWith(
              (ref) => databases[ref.watch(localDataIdentityProvider)]!,
            ),
            costEventRepositoryProvider.overrideWith(
              (ref) => CostEventRepository(ref.watch(databaseProvider)),
            ),
            secureStorageProvider.overrideWith(
              (ref) => stores[ref.watch(localDataIdentityProvider)]!,
            ),
            asyncOpenRouterServiceProvider.overrideWith(
              (ref) async => apis[ref.watch(localDataIdentityProvider)]!,
            ),
            isFreeTierModeProvider.overrideWith((_) async => false),
            budgetProvider.overrideWith(
              () => BudgetNotifier(now: () => initialNow),
            ),
          ],
        );
        next.read(localDataIdentityProvider.notifier).setForTesting(a);
        return next;
      }

      container = reopen();
      var notifier = container.read(budgetProvider.notifier);
      await notifier.updateSettings(
        const BudgetSettings(monthlyLimit: 5, blockOnExceed: true),
      );
      final admission = await notifier.reserveGenerationAdmission(
        identity: a,
        provider: ApiProviderType.openRouter,
        modelId: 'model',
      );
      await admission!.dispatch();
      notifier.promoteGenerationAdmission(
        admission: admission,
        generationId: 'gen-a',
        amount: null,
        provider: ApiProviderType.openRouter,
        modelId: 'model',
      );
      await container.read(costReservationLedgerProvider).flush(a);
      container.dispose();
      container = reopen();
      notifier = container.read(budgetProvider.notifier);
      expect(await notifier.shouldBlockSending(), isTrue);
      await entered.future;
      container.read(localDataIdentityProvider.notifier).setForTesting(b);
      notifier = container.read(budgetProvider.notifier);
      expect(await notifier.shouldBlockSending(), isFalse);
      response.complete(
        const GenerationInfo(id: 'gen-a', totalCost: 3, model: 'model'),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(
        await databases[b]!.select(databases[b]!.costEvents).get(),
        isEmpty,
      );
      verifyNever(() => apis[b]!.getGenerationInfo('gen-a'));
      container.read(localDataIdentityProvider.notifier).setForTesting(a);
      notifier = container.read(budgetProvider.notifier);
      await notifier.recalculate();
      for (var i = 0; i < 200 && notifier.activeReservationCount() != 0; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(notifier.activeReservationCount(), 0);
      final rows = await databases[a]!.select(databases[a]!.costEvents).get();
      expect(rows, hasLength(1));
      expect(rows.single.apiKeyHash, hashApiKey('key-a'));
      expect(rows.single.createdAt.toUtc(), initialNow);
      expect(
        await databases[b]!.select(databases[b]!.costEvents).get(),
        isEmpty,
      );
    });

    test(
      'priced holds report pending; committed excess stays exceeded',
      () async {
        when(() => openRouter.isFreeTier).thenReturn(true);
        final notifier = container.read(budgetProvider.notifier);
        await notifier.updateSettings(
          const BudgetSettings(monthlyLimit: 1, blockOnExceed: true),
        );
        await notifier.recalculate();
        notifier.reserveGenerationCost(
          identity: const LocalDataIdentity.guest(),
          generationId: 'pending',
          amount: 2,
          provider: ApiProviderType.openRouter,
          modelId: 'model',
        );
        expect(await notifier.shouldBlockSending(), isTrue);
        expect(notifier.pendingReason, BudgetPendingReason.unsettledCost);
        expect(
          notifier.getBudgetWarning(),
          isA<BudgetSpendingUnavailableWarning>(),
        );
        await CostEventRepository(db).recordCostEvent(
          apiKeyHash: hashApiKey('current-api-key'),
          modelId: 'model',
          cost: 2,
          generationId: 'another',
          createdAt: initialNow,
        );
        await notifier.recalculate();
        expect(notifier.checkBudgetStatus(), BudgetStatus.exceeded);
        expect(notifier.getBudgetWarning(), isA<BudgetLimitsWarning>());
      },
    );

    for (final provider in [ApiProviderType.openAi, ApiProviderType.google]) {
      for (final status in <int?>[429, 400, 401, 503, null]) {
        test(
          '${provider.name} title ${status ?? "cut"} preserves only uncertain charges',
          () async {
            when(() => openRouter.isFreeTier).thenReturn(true);
            when(
              () => storage.getApiKey(any()),
            ).thenAnswer((_) async => 'synthetic');
            final budget = container.read(budgetProvider.notifier);
            await budget.updateSettings(
              const BudgetSettings(dailyLimit: 1, blockOnExceed: true),
            );
            await budget.recalculate();
            expect(await budget.shouldBlockSending(), isFalse);
            transport.status = status;
            final Object client = provider == ApiProviderType.openAi
                ? (await container.read(asyncOpenAIServiceProvider.future))!
                : (await container.read(asyncGeminiServiceProvider.future))!;
            final model = UnifiedModel(
              id: 'helper-model',
              name: 'Helper',
              provider: provider,
            );
            final title = await ModelRetryScope.run(
              () => container
                  .read(titleGenerationServiceProvider)
                  .generateTitleAndEmoji(
                    'private',
                    recipient: (model: model, client: client),
                  ),
              toolDelta: () {},
            );
            expect(title, isNull);
            expect(transport.sends, 1);
            expect(await budget.shouldBlockSending(), status == null);
            expect(budget.pendingSpend.unpricedDaily, status == null);
            final next = await budget.reserveGenerationAdmission(
              identity: const LocalDataIdentity.guest(),
              provider: provider,
              modelId: model.id,
            );
            expect(next, status == null ? isNull : isNotNull);
            if (next != null) {
              await next.dispatch();
              expect(next.isDispatched, isTrue);
              final reply = client is OpenAIService
                  ? client.streamMessage(
                      modelId: model.id,
                      messages: [
                        const OpenAIChatMessage(role: 'user', content: 'next'),
                      ],
                    )
                  : (client as GeminiService).streamMessage(
                      modelId: model.id,
                      messages: [
                        const GeminiChatMessage(role: 'user', content: 'next'),
                      ],
                    );
              expect(
                await reply.map((chunk) => chunk.content ?? '').join(),
                'ok',
              );
              expect(transport.sends, 2);
            }
          },
        );
      }
    }

    test('cap reached only by an unpriced hold reads as pending, settled '
        'overspend still reads as exceeded', () async {
      final de = lookupAppLocalizations(const Locale('de'));
      when(() => openRouter.isFreeTier).thenReturn(true);
      final notifier = container.read(budgetProvider.notifier);
      await notifier.updateSettings(
        const BudgetSettings(dailyLimit: 1, blockOnExceed: true),
      );
      await notifier.recalculate();
      notifier.reserveGenerationCost(
        identity: const LocalDataIdentity.guest(),
        generationId: 'dispatched-unknown',
        amount: null,
        provider: ApiProviderType.openRouter,
        modelId: 'model',
      );

      expect(await notifier.shouldBlockSending(), isTrue);
      expect(notifier.pendingReason, BudgetPendingReason.unsettledCost);
      expect(
        localizeBudgetWarning(notifier.getBudgetWarning(), de),
        de.budgetPendingCostBlocked,
      );
      expect(notifier.pendingSpend.unpricedDaily, isTrue);
      expect(notifier.dailySpend, 0);

      await CostEventRepository(db).recordCostEvent(
        apiKeyHash: hashApiKey('current-api-key'),
        modelId: 'model',
        cost: 2,
        generationId: 'settled',
        createdAt: initialNow,
      );
      await notifier.recalculate();

      expect(await notifier.shouldBlockSending(), isTrue);
      final settled = localizeBudgetWarning(notifier.getBudgetWarning(), de);
      expect(settled, contains(de.budgetDailyExceeded(r'$2.00', r'$1.00')));
      expect(settled, isNot(de.budgetPendingCostBlocked));
    });

    test(
      'a failed authoritative check is not blamed on pending holds',
      () async {
        final de = lookupAppLocalizations(const Locale('de'));
        when(() => openRouter.getBalance()).thenThrow(Exception('offline'));
        final notifier = container.read(budgetProvider.notifier);
        await notifier.updateSettings(
          const BudgetSettings(dailyLimit: 10, blockOnExceed: true),
        );
        await notifier.recalculate();
        expect(notifier.source, BudgetSource.unavailable);
        notifier.reserveGenerationCost(
          identity: const LocalDataIdentity.guest(),
          generationId: 'direct-unknown',
          amount: null,
          provider: ApiProviderType.openAi,
          modelId: 'model',
        );

        expect(await notifier.shouldBlockSending(), isTrue);
        expect(notifier.pendingReason, isNull);
        expect(
          localizeBudgetWarning(notifier.getBudgetWarning(), de),
          de.budgetSpendingUnavailableBlocked,
        );
      },
    );

    test(
      'fresh install has guest journal identity before its first send',
      () async {
        FlutterSecureStorage.setMockInitialValues({});
        when(() => openRouter.isFreeTier).thenReturn(true);
        container.dispose();
        final realStorage = SecureStorageService();
        container = ProviderContainer(
          overrides: [
            networkStatusProvider.overrideWith(
              (ref) => ref.watch(_networkFixture),
            ),
            databaseProvider.overrideWithValue(db),
            secureStorageProvider.overrideWithValue(realStorage),
            isFreeTierModeProvider.overrideWith((_) async => false),
            asyncOpenRouterServiceProvider.overrideWith(
              (_) async => openRouter,
            ),
          ],
        );
        final identity = container.read(localDataIdentityProvider);
        expect(identity, const LocalDataIdentity.guest());
        expect(realStorage.localDataIdentity, identity);
        final admission = await container
            .read(budgetProvider.notifier)
            .reserveGenerationAdmission(
              identity: identity,
              provider: ApiProviderType.openRouter,
              modelId: 'model',
            );
        expect(admission, isNotNull);
        await admission!.dispatch();
        final restored = CostReservationLedger();
        await restored.initialize(identity, realStorage);
        expect(
          restored.entries(identity).single.operationId,
          admission.reservationId,
        );
      },
    );

    test(
      'legacy helper admission does not require the chat dispatch journal',
      () async {
        when(() => openRouter.isFreeTier).thenReturn(true);
        when(
          () => storage.read(any()),
        ).thenThrow(StateError('storage unavailable'));
        final notifier = container.read(budgetProvider.notifier);
        expect(await notifier.shouldBlockSending(), isFalse);
        final admission = await notifier.reserveGenerationAdmission(
          identity: const LocalDataIdentity.guest(),
          provider: ApiProviderType.openRouter,
          modelId: 'helper-model',
        );
        expect(admission, isNotNull);
        admission!.release();
        expect(admission.isDispatched, isFalse);
        await notifier.updateSettings(
          const BudgetSettings(monthlyLimit: 1, blockOnExceed: true),
        );
        expect(await notifier.shouldBlockSending(), isFalse);
        final capped = await notifier.reserveGenerationAdmission(
          identity: const LocalDataIdentity.guest(),
          provider: ApiProviderType.openRouter,
          modelId: 'helper-model',
        );
        expect(capped, isNotNull);
        capped!.release();
      },
    );

    test(
      'two turns keep separate durable holds when the next has no ID',
      () async {
        when(() => openRouter.isFreeTier).thenReturn(true);
        const identity = LocalDataIdentity.guest();
        const model = UnifiedModel(
          id: 'model',
          name: 'Model',
          provider: ApiProviderType.openRouter,
        );
        final owner = Provider(
          (ref) => StreamingOrchestrator(
            ref: ref,
            cleanupSession: (_) {},
            fetchAndStoreCost:
                ({
                  required generationId,
                  required messageId,
                  required conversationId,
                  required apiKeyHash,
                  required originIdentity,
                  required persistMessageCost,
                  knownGenerationInfo,
                  modelId,
                  streamedUsage,
                }) async => null,
          ),
        );
        final orchestrator = container.read(owner);
        final budget = container.read(budgetProvider.notifier);
        final session = StreamingSession(
          conversationId: 1,
          assistantMessageId: 2,
          model: model,
        );
        addTearDown(session.dispose);
        final first = (await budget.reserveGenerationAdmission(
          identity: identity,
          provider: model.provider,
          modelId: model.id,
        ))!;
        session.replaceAdmissionReservation(first);
        await first.dispatch();
        session.generationId = 'first-generation';
        await orchestrator.settleCapturedCosts(
          session: session,
          model: model,
          conversationId: 1,
        );
        final second = (await budget.reserveGenerationAdmission(
          identity: identity,
          provider: model.provider,
          modelId: model.id,
        ))!;
        session.replaceAdmissionReservation(second);
        session.generationId = null;
        session.tokenUsage = null;
        await second.dispatch();
        await orchestrator.settleCapturedCosts(
          session: session,
          model: model,
          conversationId: 1,
        );
        session.dispose();
        final restored = CostReservationLedger();
        await restored.initialize(identity, storage);
        expect(restored.entries(identity), hasLength(2));
        expect(
          restored.entries(identity).map((row) => row.operationId),
          unorderedEquals([first.reservationId, second.reservationId]),
        );
        restored.reconcile(
          identity: identity,
          generationId: 'first-generation',
          now: now,
        );
        await restored.flush(identity);
        final again = CostReservationLedger();
        await again.initialize(identity, storage);
        expect(
          again.entries(identity).single.operationId,
          second.reservationId,
        );
        expect(again.totals(identity, now).unpricedMonthly, isTrue);
      },
    );

    test('unreadable journal blocks dispatch with a pending reason', () async {
      when(() => openRouter.isFreeTier).thenReturn(true);
      await storage.write('${CostReservationJournal.storageName}.0', '{broken');
      final notifier = container.read(budgetProvider.notifier);
      await notifier.recalculate();
      expect(notifier.pendingReason, BudgetPendingReason.journalUnavailable);
      final admission = await notifier.reserveGenerationAdmission(
        identity: const LocalDataIdentity.guest(),
        provider: ApiProviderType.openRouter,
        modelId: 'model',
      );
      expect(admission, isNotNull);
      await expectLater(admission!.dispatch(), throwsStateError);
    });

    test(
      'unknown journal expires once at the hold age through budget recovery',
      () async {
        when(() => openRouter.isFreeTier).thenReturn(true);
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        await storage.write(
          '${CostReservationJournal.storageName}.0',
          '{broken',
        );
        final notifier = container.read(budgetProvider.notifier);
        await notifier.updateSettings(
          const BudgetSettings(monthlyLimit: 5, blockOnExceed: true),
        );
        await notifier.recalculate();
        expect(
          container
              .read(costReservationLedgerProvider)
              .journalReady(const LocalDataIdentity.guest()),
          isFalse,
        );
        final bound = CostReservationLedger().maxAge;
        expect(notifier.pendingReason, BudgetPendingReason.journalUnavailable);
        final blockedAdmission = await notifier.reserveGenerationAdmission(
          identity: const LocalDataIdentity.guest(),
          provider: ApiProviderType.openRouter,
          modelId: 'model',
        );
        expect(blockedAdmission, isNotNull);
        await expectLater(blockedAdmission!.dispatch(), throwsStateError);
        now = initialNow.add(bound).subtract(const Duration(seconds: 1));
        await notifier.recalculate();
        expect(notifier.pendingReason, BudgetPendingReason.journalUnavailable);
        now = initialNow.subtract(const Duration(days: 1));
        await notifier.recalculate();
        expect(notifier.pendingReason, BudgetPendingReason.journalUnavailable);
        now = initialNow.add(bound).add(const Duration(seconds: 1));
        await notifier.recalculate();
        expect(notifier.pendingReason, isNull);
        final journal = CostReservationJournal(
          storage,
          const LocalDataIdentity.guest(),
        );
        expect(await journal.read(), isEmpty);
        expect(journal.recoveredFromCorruption, isFalse);
        expect(
          await storage.read('${CostReservationJournal.storageName}.unknown'),
          isNull,
        );
        final admission = await notifier.reserveGenerationAdmission(
          identity: const LocalDataIdentity.guest(),
          provider: ApiProviderType.openRouter,
          modelId: 'model',
        );
        expect(admission, isNotNull);
        await expectLater(admission!.dispatch(), completes);
        await notifier.recalculate();
        expect(
          lines.where(
            (line) =>
                line.contains('event=analytics.cost_unknown_expiry.observed'),
          ),
          hasLength(1),
        );
      },
    );

    test('settling readable holds never clears the unknown marker', () async {
      when(() => openRouter.isFreeTier).thenReturn(true);
      const identity = LocalDataIdentity.guest();
      final journal = CostReservationJournal(storage, identity);
      final rows = [
        CostReservationJournalEntry(
          operationId: 'known-operation',
          generationId: 'known-generation',
          provider: ApiProviderType.openRouter,
          modelId: 'model',
          createdAt: now,
          amount: 2,
        ),
      ];
      await journal.read(now: now);
      await journal.replace(rows);
      await journal.replace(rows);
      await storage.write('${CostReservationJournal.storageName}.0', '{broken');
      final notifier = container.read(budgetProvider.notifier);
      await notifier.recalculate();
      expect(notifier.activeReservationCount(), 1);
      const markerKey = '${CostReservationJournal.storageName}.unknown';
      final marker = await storage.read(markerKey);
      expect(marker, isNotNull);
      await CostEventRepository(db).recordCostEvent(
        apiKeyHash: hashApiKey('current-api-key'),
        generationId: 'known-generation',
        modelId: 'model',
        cost: 2,
        createdAt: now,
      );
      await notifier.recalculate();
      expect(notifier.activeReservationCount(), 0);
      expect(notifier.pendingReason, BudgetPendingReason.journalUnavailable);
      expect(await storage.read(markerKey), marker);
      final admission = await notifier.reserveGenerationAdmission(
        identity: identity,
        provider: ApiProviderType.openRouter,
        modelId: 'model',
      );
      expect(admission, isNotNull);
      await expectLater(admission!.dispatch(), throwsStateError);
      final restarted = CostReservationJournal(storage, identity);
      await restarted.read(now: now);
      expect(restarted.recoveredFromCorruption, isTrue);
      expect(await storage.read(markerKey), marker);
    });

    test('bad unknown marker restarts the full bound from now', () async {
      when(() => openRouter.isFreeTier).thenReturn(true);
      await storage.write('${CostReservationJournal.storageName}.0', '{broken');
      final notifier = container.read(budgetProvider.notifier);
      await notifier.recalculate();
      final bound = CostReservationLedger().maxAge;
      now = initialNow.add(bound).subtract(const Duration(seconds: 1));
      await storage.write(
        '${CostReservationJournal.storageName}.unknown',
        '{broken',
      );
      await notifier.recalculate();
      final resetAt = now;
      now = resetAt.add(bound).subtract(const Duration(seconds: 1));
      await notifier.recalculate();
      expect(notifier.pendingReason, BudgetPendingReason.journalUnavailable);
      now = resetAt.add(bound).add(const Duration(seconds: 1));
      await notifier.recalculate();
      expect(notifier.pendingReason, isNull);
    });

    test('failed journal write cannot admit a paid dispatch', () async {
      when(() => openRouter.isFreeTier).thenReturn(true);
      final notifier = container.read(budgetProvider.notifier);
      await notifier.recalculate();
      final admission = await notifier.reserveGenerationAdmission(
        identity: const LocalDataIdentity.guest(),
        provider: ApiProviderType.openRouter,
        modelId: 'model',
      );
      expect(admission, isNotNull);
      when(
        () => storage.write(any(), any()),
      ).thenThrow(StateError('write failed'));
      await expectLater(admission!.dispatch(), throwsStateError);
      await expectLater(admission.dispatch(), throwsStateError);
      expect(notifier.pendingReason, BudgetPendingReason.journalUnavailable);
    });

    for (final commitBeforeRestart in [false, true]) {
      test(
        'restart restores holds before admission; committed=$commitBeforeRestart',
        () async {
          when(() => openRouter.isFreeTier).thenReturn(true);
          var notifier = container.read(budgetProvider.notifier);
          await notifier.updateSettings(
            const BudgetSettings(monthlyLimit: 5, blockOnExceed: true),
          );
          final admission = await notifier.reserveGenerationAdmission(
            identity: const LocalDataIdentity.guest(),
            provider: ApiProviderType.openRouter,
            modelId: 'model',
          );
          expect(admission, isNotNull);
          await admission!.dispatch();
          notifier.promoteGenerationAdmission(
            admission: admission,
            generationId: 'restart-generation',
            amount: null,
            provider: ApiProviderType.openRouter,
            modelId: 'model',
          );
          await container
              .read(costReservationLedgerProvider)
              .flush(const LocalDataIdentity.guest());
          container.dispose();
          if (commitBeforeRestart) {
            await CostEventRepository(db).recordCostEvent(
              apiKeyHash: hashApiKey('current-api-key'),
              modelId: 'model',
              cost: 2,
              generationId: 'restart-generation',
              createdAt: initialNow,
            );
          }
          container = ProviderContainer(
            overrides: [
              networkStatusProvider.overrideWith(
                (ref) => ref.watch(_networkFixture),
              ),
              databaseProvider.overrideWithValue(db),
              secureStorageProvider.overrideWithValue(storage),
              isFreeTierModeProvider.overrideWith((_) async => false),
              costEventRepositoryProvider.overrideWith(
                (_) => CostEventRepository(db),
              ),
              asyncOpenRouterServiceProvider.overrideWith(
                (_) async => openRouter,
              ),
              budgetProvider.overrideWith(() => BudgetNotifier(now: () => now)),
            ],
          );
          notifier = container.read(budgetProvider.notifier);
          expect(await notifier.shouldBlockSending(), !commitBeforeRestart);
          expect(
            notifier.activeReservationCount(),
            commitBeforeRestart ? 0 : 1,
          );
          if (!commitBeforeRestart) {
            await CostEventRepository(db).insertSyncedEvent(
              syncId: 'late-import',
              apiKeyHash: hashApiKey('current-api-key'),
              modelId: 'model',
              cost: 2,
              generationId: 'restart-generation',
              createdAt: initialNow,
            );
            for (
              var i = 0;
              i < 50 && notifier.activeReservationCount() != 0;
              i++
            ) {
              await Future<void>.delayed(const Duration(milliseconds: 10));
            }
            await notifier.recalculate();
            expect(notifier.activeReservationCount(), 0);
            expect(await notifier.shouldBlockSending(), isFalse);
          }
          expect(notifier.monthlySpend, 2);
        },
      );
    }

    // `/generation` reports an indexed generation with a zero cost before its
    // bill settles. Recording that zero dedupes the real bill away forever.
    for (final (estimate, expectedCost) in [(0.0521, 0.0534), (null, 0.0)]) {
      test('recovery of a hold priced at $estimate records $expectedCost '
          'from a provisional zero lookup', () async {
        var lookups = 0;
        when(() => openRouter.getGenerationInfo('priced')).thenAnswer(
          (_) async => GenerationInfo(
            id: 'priced',
            totalCost: lookups++ == 0 ? 0 : 0.0534,
            model: 'model',
          ),
        );
        final notifier = container.read(budgetProvider.notifier);
        final admission = await notifier.reserveGenerationAdmission(
          identity: const LocalDataIdentity.guest(),
          provider: ApiProviderType.openRouter,
          modelId: 'model',
        );
        await admission!.dispatch();
        // The live settlement priced the hold, e.g. from the streamed cost.
        notifier.promoteGenerationAdmission(
          admission: admission,
          generationId: 'priced',
          amount: estimate,
          provider: ApiProviderType.openRouter,
          modelId: 'model',
        );

        List<CostEvent> rows = const [];
        for (var i = 0; i < 600 && rows.isEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
          rows = await db.select(db.costEvents).get();
        }
        expect(rows, hasLength(1));
        expect(rows.single.generationId, 'priced');
        expect(rows.single.cost, expectedCost);
      });
    }

    // A priced hold whose real bill is zero (BYOK, a promotion) must not stay
    // reserved until its period rolls over: once the provisional window has
    // passed, the lookup's zero is the bill.
    test('recovery of a priced hold older than the provisional window records '
        'the lookup zero and clears the hold', () async {
      when(() => openRouter.getGenerationInfo('byok')).thenAnswer(
        (_) async =>
            const GenerationInfo(id: 'byok', totalCost: 0, model: 'model'),
      );
      final notifier = container.read(budgetProvider.notifier);
      now = initialNow.subtract(const Duration(minutes: 5));
      final admission = await notifier.reserveGenerationAdmission(
        identity: const LocalDataIdentity.guest(),
        provider: ApiProviderType.openRouter,
        modelId: 'model',
      );
      await admission!.dispatch();
      notifier.promoteGenerationAdmission(
        admission: admission,
        generationId: 'byok',
        amount: 0.0521,
        provider: ApiProviderType.openRouter,
        modelId: 'model',
      );
      now = initialNow;

      // Recovery first runs one second after admission and then every 30
      // seconds; under load the promotion can miss the first pass.
      List<CostEvent> rows = const [];
      for (var i = 0; i < 4500 && rows.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        rows = await db.select(db.costEvents).get();
      }
      expect(rows, hasLength(1));
      expect(rows.single.generationId, 'byok');
      expect(rows.single.cost, 0);
      for (var i = 0; i < 100 && notifier.activeReservationCount() != 0; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(notifier.activeReservationCount(), 0);
    }, timeout: const Timeout(Duration(seconds: 60)));

    test(
      'admission waits for persisted cap resolution and applies stored spend',
      () async {
        const persisted = BudgetSettings(dailyLimit: 1, blockOnExceed: true);
        SharedPreferences.setMockInitialValues({
          'budget_settings': persisted.encode(),
        });
        final preferences = await SharedPreferences.getInstance();
        preferencesLoad = Completer<SharedPreferences>();
        await container
            .read(costEventRepositoryProvider)
            .recordCostEvent(
              apiKeyHash: hashApiKey('current-api-key'),
              modelId: 'model',
              cost: 2,
              createdAt: DateTime.utc(2026, 7, 24, 12),
            );
        final notifier = container.read(budgetProvider.notifier);

        expect(container.read(budgetProvider).isResolved, isFalse);
        expect(container.read(isBudgetResolvedProvider), isFalse);
        expect(notifier.checkBudgetStatus(), BudgetStatus.unavailable);
        var admissionCompleted = false;
        final admission = notifier.shouldBlockSending().then((value) {
          admissionCompleted = true;
          return value;
        });
        await Future<void>.delayed(Duration.zero);
        expect(admissionCompleted, isFalse);

        preferencesLoad!.complete(preferences);

        expect(await admission, isTrue);
        final resolved = container.read(budgetProvider);
        expect(resolved.isResolved, isTrue);
        expect(container.read(isBudgetResolvedProvider), isTrue);
        expect(resolved.dailyLimit, 1);
        expect(resolved.blockOnExceed, isTrue);
        expect(notifier.dailySpend, 2);
      },
    );

    test(
      'persisted settings read error keeps budget admission closed',
      () async {
        preferencesLoad = Completer<SharedPreferences>();
        final notifier = container.read(budgetProvider.notifier);
        final admission = notifier.shouldBlockSending();

        preferencesLoad!.completeError(StateError('preferences unavailable'));

        expect(await admission, isTrue);
        expect(container.read(budgetProvider).isResolved, isFalse);
        expect(notifier.checkBudgetStatus(), BudgetStatus.unavailable);
      },
    );

    test(
      'free tier enforces local totals without failing closed below limit',
      () async {
        isFreeTierMode = true;
        when(
          () => storage.getApiKey(ApiProvider.openRouter),
        ).thenAnswer((_) async => null);
        when(() => openRouter.isFreeTier).thenReturn(true);
        await container
            .read(costEventRepositoryProvider)
            .recordCostEvent(
              apiKeyHash: 'free_tier',
              modelId: 'model',
              cost: 2,
              createdAt: DateTime.utc(2026, 7, 24, 12),
            );
        await container
            .read(costEventRepositoryProvider)
            .recordCostEvent(
              apiKeyHash: hashApiKey('current-api-key'),
              modelId: 'openrouter-model',
              cost: 9,
              createdAt: DateTime.utc(2026, 7, 24, 12),
            );

        final notifier = container.read(budgetProvider.notifier);
        await notifier.updateSettings(
          const BudgetSettings(dailyLimit: 10, blockOnExceed: true),
        );
        await notifier.recalculate();

        expect(notifier.dailySpend, 2);
        expect(notifier.source, BudgetSource.local);
        expect(notifier.checkBudgetStatus(), BudgetStatus.ok);
        expect(await notifier.shouldBlockSending(), isFalse);

        await notifier.recordCost(8);
        expect(notifier.checkBudgetStatus(), BudgetStatus.exceeded);
        expect(await notifier.shouldBlockSending(), isTrue);
        verifyNever(() => openRouter.getBalance());
      },
    );

    test(
      'local daily counter rolls over while notifier remains alive',
      () async {
        when(() => openRouter.getBalance()).thenThrow(Exception('offline'));
        final keyHash = hashApiKey('current-api-key');
        await container
            .read(costEventRepositoryProvider)
            .recordCostEvent(
              apiKeyHash: keyHash,
              modelId: 'model',
              cost: 2,
              createdAt: DateTime.utc(2026, 7, 24, 12),
            );
        final notifier = container.read(budgetProvider.notifier);
        await notifier.recalculate();
        expect(notifier.dailySpend, 2);

        now = DateTime.utc(2026, 7, 25, 0, 1);
        notifier.checkBudgetStatus();
        await Future<void>.delayed(Duration.zero);

        expect(notifier.dailySpend, 0);
      },
    );

    test(
      'BYOK remote balance failure is unavailable and fails closed',
      () async {
        when(() => openRouter.getBalance()).thenThrow(Exception('offline'));
        final notifier = container.read(budgetProvider.notifier);
        await notifier.updateSettings(
          const BudgetSettings(dailyLimit: 10, blockOnExceed: true),
        );
        await notifier.recalculate();

        expect(notifier.source, BudgetSource.unavailable);
        expect(notifier.checkBudgetStatus(), BudgetStatus.unavailable);
        expect(await notifier.shouldBlockSending(), isTrue);
        expect(
          notifier.getBudgetWarning(),
          isA<BudgetSpendingUnavailableWarning>(),
        );
      },
    );

    test(
      'OpenRouter refresh adds direct-provider spend to the cap total',
      () async {
        when(
          () => storage.getApiKey(ApiProvider.openAi),
        ).thenAnswer((_) async => 'direct-openai-key');
        when(() => openRouter.getBalance()).thenAnswer(
          (_) async => const OpenRouterBalance(
            usage: 5,
            usageDaily: 5,
            usageWeekly: 5,
            usageMonthly: 5,
            isFreeTier: false,
          ),
        );
        await container
            .read(costEventRepositoryProvider)
            .recordCostEvent(
              apiKeyHash: hashApiKeyForCostBucket(
                bucket: 'direct_${ApiProvider.openAi.name}',
                apiKey: 'direct-openai-key',
              ),
              modelId: 'gpt-direct',
              cost: 2,
              createdAt: DateTime.utc(2026, 7, 24, 12),
            );

        final notifier = container.read(budgetProvider.notifier);
        await notifier.updateSettings(
          const BudgetSettings(dailyLimit: 6, blockOnExceed: true),
        );
        await notifier.recalculate();

        expect(notifier.source, BudgetSource.openRouter);
        expect(notifier.dailySpend, 7);
        expect(notifier.weeklySpend, 7);
        expect(notifier.monthlySpend, 7);
        expect(notifier.checkBudgetStatus(), BudgetStatus.exceeded);
        expect(await notifier.shouldBlockSending(), isTrue);
      },
    );

    test('status admission refreshes stale remote spend once', () async {
      when(() => openRouter.getBalance()).thenAnswer(
        (_) async => const OpenRouterBalance(
          usage: 1,
          usageDaily: 1,
          usageWeekly: 1,
          usageMonthly: 1,
          isFreeTier: false,
        ),
      );
      final notifier = container.read(budgetProvider.notifier);
      await notifier.updateSettings(
        const BudgetSettings(dailyLimit: 10, blockOnExceed: true),
      );
      await notifier.recalculate();
      clearInteractions(openRouter);

      now = now.add(const Duration(seconds: 61));
      expect(await notifier.shouldBlockSending(), isFalse);

      verify(() => openRouter.getBalance()).called(1);
    });

    test(
      'duplicate exact settlement removes reservation without double count',
      () async {
        isFreeTierMode = true;
        when(() => openRouter.isFreeTier).thenReturn(true);
        final notifier = container.read(budgetProvider.notifier);
        await notifier.updateSettings(
          const BudgetSettings(dailyLimit: 1, blockOnExceed: true),
        );
        await notifier.recalculate();

        notifier.reserveGenerationCost(
          identity: const LocalDataIdentity.guest(),
          generationId: 'duplicate-generation',
          amount: 1,
          provider: ApiProviderType.openRouter,
          modelId: 'model',
        );
        expect(await notifier.shouldBlockSending(), isTrue);

        notifier.reconcileGenerationCost(
          identity: const LocalDataIdentity.guest(),
          generationId: 'duplicate-generation',
          exactCost: 1,
          isNewCostEvent: false,
          provider: ApiProviderType.openRouter,
        );

        expect(notifier.activeReservationCount(), 0);
        expect(notifier.dailySpend, 0);
        expect(notifier.effectiveDailySpend, 0);
        expect(await notifier.shouldBlockSending(), isFalse);
      },
    );

    test(
      'concurrent admissions serialize check-and-reserve so only one passes',
      () async {
        isFreeTierMode = true;
        when(() => openRouter.isFreeTier).thenReturn(true);
        final notifier = container.read(budgetProvider.notifier);
        await notifier.updateSettings(
          const BudgetSettings(dailyLimit: 1, blockOnExceed: true),
        );
        await notifier.recalculate();
        final firstEnteredCommit = Completer<void>();
        final releaseFirstCommit = Completer<void>();
        admissionCommitGate = () async {
          if (!firstEnteredCommit.isCompleted) {
            firstEnteredCommit.complete();
            await releaseFirstCommit.future;
          }
        };

        final first = notifier.reserveGenerationAdmission(
          identity: const LocalDataIdentity.guest(),
          provider: ApiProviderType.openRouter,
          modelId: 'model',
        );
        await firstEnteredCommit.future;
        final second = notifier.reserveGenerationAdmission(
          identity: const LocalDataIdentity.guest(),
          provider: ApiProviderType.openRouter,
          modelId: 'model',
        );
        releaseFirstCommit.complete();

        final admitted = await Future.wait([first, second]);
        expect(
          admitted.whereType<GenerationAdmissionReservation>(),
          hasLength(1),
        );
        expect(notifier.activeReservationCount(), 1);

        admitted.firstWhere((value) => value != null)!.release();
        expect(notifier.activeReservationCount(), 0);
      },
    );

    test('estimated cost is atomically replaced by exact cost', () async {
      isFreeTierMode = true;
      when(() => openRouter.isFreeTier).thenReturn(true);
      final notifier = container.read(budgetProvider.notifier);
      await notifier.updateSettings(
        const BudgetSettings(dailyLimit: 10, blockOnExceed: true),
      );
      await notifier.recalculate();

      notifier.reserveGenerationCost(
        identity: const LocalDataIdentity.guest(),
        generationId: 'estimate-up',
        amount: 0.4,
        provider: ApiProviderType.openRouter,
        modelId: 'model',
      );
      expect(notifier.effectiveDailySpend, closeTo(0.4, 0.000001));
      notifier.reconcileGenerationCost(
        identity: const LocalDataIdentity.guest(),
        generationId: 'estimate-up',
        exactCost: 0.7,
        isNewCostEvent: true,
        provider: ApiProviderType.openRouter,
      );
      expect(notifier.dailyReservedSpend, 0);
      expect(notifier.effectiveDailySpend, closeTo(0.7, 0.000001));

      notifier.reserveGenerationCost(
        identity: const LocalDataIdentity.guest(),
        generationId: 'estimate-down',
        amount: 0.6,
        provider: ApiProviderType.openRouter,
        modelId: 'model',
      );
      expect(notifier.effectiveDailySpend, closeTo(1.3, 0.000001));
      notifier.reconcileGenerationCost(
        identity: const LocalDataIdentity.guest(),
        generationId: 'estimate-down',
        exactCost: 0.2,
        isNewCostEvent: true,
        provider: ApiProviderType.openRouter,
      );
      expect(notifier.dailyReservedSpend, 0);
      expect(notifier.effectiveDailySpend, closeTo(0.9, 0.000001));
    });

    test('admission promotes to generation estimate then exact cost', () async {
      isFreeTierMode = true;
      when(() => openRouter.isFreeTier).thenReturn(true);
      final notifier = container.read(budgetProvider.notifier);
      await notifier.updateSettings(
        const BudgetSettings(dailyLimit: 10, blockOnExceed: true),
      );
      await notifier.recalculate();
      final admission = await notifier.reserveGenerationAdmission(
        identity: const LocalDataIdentity.guest(),
        provider: ApiProviderType.openRouter,
        modelId: 'model',
      );

      expect(admission, isNotNull);
      notifier.promoteGenerationAdmission(
        admission: admission!,
        generationId: 'captured-generation',
        amount: 0.4,
        provider: ApiProviderType.openRouter,
        modelId: 'model',
      );
      expect(notifier.activeReservationCount(), 1);
      expect(notifier.dailyReservedSpend, closeTo(0.4, 0.000001));

      notifier.reconcileGenerationCost(
        identity: const LocalDataIdentity.guest(),
        generationId: 'captured-generation',
        exactCost: 0.7,
        isNewCostEvent: true,
        provider: ApiProviderType.openRouter,
      );
      expect(notifier.activeReservationCount(), 0);
      expect(notifier.effectiveDailySpend, closeTo(0.7, 0.000001));
    });

    test(
      'unpriced generation fails closed only for blocking admission',
      () async {
        isFreeTierMode = true;
        when(() => openRouter.isFreeTier).thenReturn(true);
        final notifier = container.read(budgetProvider.notifier);
        await notifier.updateSettings(
          const BudgetSettings(dailyLimit: 10, blockOnExceed: true),
        );
        await notifier.recalculate();

        notifier.reserveGenerationCost(
          identity: const LocalDataIdentity.guest(),
          generationId: 'unpriced-generation',
          amount: null,
          provider: ApiProviderType.openRouter,
          modelId: 'unpriced-model',
        );

        expect(notifier.checkBudgetStatus(), BudgetStatus.unavailable);
        expect(await notifier.shouldBlockSending(), isTrue);

        await notifier.updateSettings(
          const BudgetSettings(dailyLimit: 10, blockOnExceed: false),
        );
        expect(await notifier.shouldBlockSending(), isFalse);
      },
    );

    for (final period in ['daily', 'weekly', 'monthly']) {
      for (final otherCost in [
        'none',
        'unpriced',
        'priced',
        'own-priced',
        'released',
      ]) {
        test('audio runtime reuses admission: $period $otherCost', () async {
          final logs = SilentErrorLogCapture()..install();
          addTearDown(logs.clear);
          isFreeTierMode = true;
          when(() => openRouter.isFreeTier).thenReturn(true);
          final budget = container.read(budgetProvider.notifier);
          await budget.updateSettings(
            BudgetSettings(
              dailyLimit: period == 'daily' ? 1 : null,
              weeklyLimit: period == 'weekly' ? 1 : null,
              monthlyLimit: period == 'monthly' ? 1 : null,
              blockOnExceed: true,
            ),
          );
          await budget.recalculate();
          final admission = (await budget.reserveGenerationAdmission(
            identity: db.localDataIdentity,
            provider: harnessModel.provider,
            modelId: harnessModel.id,
          ))!;
          // The helper has its own hold and settles before runtime startup.
          final helper = (await budget.reserveNestedGenerationAdmission(
            parent: admission,
            identity: db.localDataIdentity,
            provider: harnessModel.provider,
            modelId: 'transcription',
          ))!;
          await helper.dispatch();
          budget.reconcileGenerationCost(
            identity: db.localDataIdentity,
            generationId: helper.reservationId,
            exactCost: 0.1,
            isNewCostEvent: true,
            provider: harnessModel.provider,
          );
          if (otherCost == 'released') {
            admission.release();
          } else if (otherCost != 'none') {
            budget.reserveGenerationCost(
              identity: db.localDataIdentity,
              generationId: otherCost == 'own-priced'
                  ? admission.reservationId
                  : 'other-operation',
              amount: otherCost == 'unpriced' ? null : 2,
              provider: harnessModel.provider,
              modelId: harnessModel.id,
            );
          }
          final runs = AgentRunRepository(db);
          final gateway = _AudioAdmissionGateway(
            AgentOrchestratorService(
              runRepository: runs,
              budgetAdmissionReader: ({required model, required identity}) =>
                  budget.reserveGenerationAdmission(
                    identity: identity,
                    provider: model.provider,
                    modelId: model.id,
                  ),
            ),
          );
          final conversations = ConversationRepositoryImpl(db);
          final messages = MessageRepositoryImpl(db);
          final chat = await conversations.createConversation(
            title: 'Audio admission',
          );
          final user = (await messages.createMessage(
            conversationId: chat.id,
            content: 'Transcribed audio',
            role: MessageRole.user,
          ))!;
          final model = ScriptedModel([textReply('Audio answer')]);
          final facade = buildHarnessFacade(
            db: db,
            sessions: DriftSessionStore(db),
            runs: runs,
            messages: messages,
            conversations: conversations,
            model: model,
            gateway: gateway,
            budgetWait: budget.shouldBlockSending,
            admittedBudgetWait: budget.shouldBlockSendingForAdmission,
          );
          addTearDown(facade.dispose);
          final done = otherCost == 'none'
              ? facade
                    .watchTurn(chat.id)
                    .firstWhere(
                      (state) => !state.active && state.lastStopReason != null,
                    )
              : null;
          final result = await facade.send(
            RuntimeSendRequest(
              conversationId: chat.id,
              isNewConversation: false,
              text: user.content,
              model: harnessModel,
              identity: db.localDataIdentity,
              existingUserMessageId: user.id,
              adoptExistingUserMessage: true,
              admissionReservation: admission,
            ),
          );
          if (otherCost == 'none') {
            expect(result.status, RuntimeSendStatus.started);
            await done!.timeout(const Duration(seconds: 2));
            expect(gateway.dispatched, same(admission));
            expect(admission.isDispatched, isTrue);
            expect(model.seen, hasLength(1));
            expect(
              container
                  .read(costReservationLedgerProvider)
                  .entries(db.localDataIdentity)
                  .single
                  .generationId,
              admission.reservationId,
            );
          } else {
            expect(result.status, RuntimeSendStatus.blockedBudget);
            expect(model.seen, isEmpty);
            expect(admission.isActive, isFalse);
            expect(
              logs.lines,
              contains(contains('phase=startup_budget_blocked')),
            );
          }
        });
      }
    }

    group('nested helper admission', () {
      const guest = LocalDataIdentity.guest();

      Future<BudgetNotifier> blocking({double dailyLimit = 10}) async {
        isFreeTierMode = true;
        when(() => openRouter.isFreeTier).thenReturn(true);
        final notifier = container.read(budgetProvider.notifier);
        await notifier.updateSettings(
          BudgetSettings(dailyLimit: dailyLimit, blockOnExceed: true),
        );
        await notifier.recalculate();
        return notifier;
      }

      Future<GenerationAdmissionReservation?> send(BudgetNotifier notifier) =>
          notifier.reserveGenerationAdmission(
            identity: guest,
            provider: ApiProviderType.openRouter,
            modelId: 'chat-model',
          );

      Future<GenerationAdmissionReservation?> helper(
        BudgetNotifier notifier,
        GenerationAdmissionReservation parent, {
        LocalDataIdentity identity = guest,
      }) => notifier.reserveNestedGenerationAdmission(
        parent: parent,
        identity: identity,
        provider: ApiProviderType.openRouter,
        modelId: 'helper-model',
      );

      test("a send's own unknown hold does not refuse its helpers", () async {
        final notifier = await blocking();
        final chat = (await send(notifier))!;
        await chat.dispatch();

        // An unrelated admission is still refused by the send's unknown.
        expect(await send(notifier), isNull);
        final title = await helper(notifier, chat);

        expect(title, isNotNull);
        expect(title!.reservationId, isNot(chat.reservationId));
        // A separate durable hold: saved as dispatched on its own row.
        await title.dispatch();
        final rows = container
            .read(costReservationLedgerProvider)
            .entries(guest);
        expect(rows.map((row) => row.operationId), {
          chat.reservationId,
          title.reservationId,
        });
        expect(rows.every((row) => row.dispatched && row.isUnpriced), isTrue);
        // Each settles once, independently of the other.
        notifier.reconcileGenerationCost(
          identity: guest,
          generationId: title.reservationId,
          exactCost: 0.1,
          isNewCostEvent: true,
          provider: ApiProviderType.openRouter,
        );
        notifier.reconcileGenerationCost(
          identity: guest,
          generationId: title.reservationId,
          exactCost: 0.1,
          isNewCostEvent: true,
          provider: ApiProviderType.openRouter,
        );
        expect(notifier.dailySpend, closeTo(0.1, 0.000001));
        expect(
          container
              .read(costReservationLedgerProvider)
              .entries(guest)
              .single
              .operationId,
          chat.reservationId,
        );
      });

      test("another hold's unknown cost still refuses the helpers", () async {
        final notifier = await blocking();
        final chat = (await send(notifier))!;
        notifier.reserveGenerationCost(
          identity: guest,
          generationId: 'other-send-generation',
          amount: null,
          provider: ApiProviderType.openRouter,
          modelId: 'chat-model',
        );

        expect(await helper(notifier, chat), isNull);

        notifier.releaseGenerationReservation(
          identity: guest,
          generationId: 'other-send-generation',
        );
        final title = await helper(notifier, chat);
        expect(title, isNotNull);
        // A sibling helper's own unknown is another hold, and still counts.
        expect(await helper(notifier, chat), isNull);
      });

      test("the parent's priced amount still counts", () async {
        final notifier = await blocking(dailyLimit: 1);
        final chat = (await send(notifier))!;
        notifier.reserveGenerationCost(
          identity: guest,
          generationId: chat.reservationId,
          amount: 2,
          provider: ApiProviderType.openRouter,
          modelId: 'chat-model',
        );

        expect(await helper(notifier, chat), isNull);
      });

      test('a settled or released parent exempts nothing', () async {
        final notifier = await blocking();
        final released = (await send(notifier))!;
        released.release();
        // Nothing is held, so the ordinary check admits it.
        final afterRelease = await helper(notifier, released);
        expect(afterRelease, isNotNull);
        afterRelease!.release();

        final chat = (await send(notifier))!;
        await chat.dispatch();
        notifier.promoteGenerationAdmission(
          admission: chat,
          generationId: 'gen-chat',
          amount: null,
          provider: ApiProviderType.openRouter,
          modelId: 'chat-model',
        );

        // The finished send's unknown bill is an ordinary unknown now.
        expect(await helper(notifier, chat), isNull);
      });

      test(
        'another account neither inherits nor lends the exemption',
        () async {
          final notifier = await blocking();
          final chat = (await send(notifier))!;
          final account = LocalDataIdentity.authenticated('budget-account');
          container
              .read(localDataIdentityProvider.notifier)
              .setForTesting(account);
          final switched = container.read(budgetProvider.notifier);
          await switched.updateSettings(
            const BudgetSettings(dailyLimit: 10, blockOnExceed: true),
          );
          await switched.recalculate();

          // The old account's helper is fenced out entirely.
          expect(await helper(switched, chat), isNull);
          switched.reserveGenerationCost(
            identity: account,
            generationId: 'account-generation',
            amount: null,
            provider: ApiProviderType.openRouter,
            modelId: 'chat-model',
          );
          // A foreign parent cannot excuse this account's own unknown.
          expect(await helper(switched, chat, identity: account), isNull);
          expect(
            container.read(costReservationLedgerProvider).entries(guest),
            hasLength(1),
          );
        },
      );

      test('non-blocking budgets admit helpers as before', () async {
        final notifier = await blocking();
        await notifier.updateSettings(
          const BudgetSettings(dailyLimit: 10, blockOnExceed: false),
        );
        final chat = (await send(notifier))!;
        notifier.reserveGenerationCost(
          identity: guest,
          generationId: 'other-send-generation',
          amount: null,
          provider: ApiProviderType.openRouter,
          modelId: 'chat-model',
        );

        expect(await helper(notifier, chat), isNotNull);
        expect(await send(notifier), isNotNull);
      });

      Future<({GenerationAdmissionReservation reservation, bool exemptHold})?>
      closingGrant(BudgetNotifier notifier, String exemptOperation) =>
          notifier.reserveClosingGenerationAdmission(
            identity: guest,
            provider: ApiProviderType.openRouter,
            modelId: 'chat-model',
            exemptOperation: exemptOperation,
          );

      Future<GenerationAdmissionReservation?> closing(
        BudgetNotifier notifier,
        String exemptOperation,
      ) async => (await closingGrant(notifier, exemptOperation))?.reservation;

      /// The call the time limit cut: dispatched, moved to its generation,
      /// and still without a price.
      Future<GenerationAdmissionReservation> cutCall(
        BudgetNotifier notifier,
      ) async {
        final cut = (await send(notifier))!;
        await cut.dispatch();
        notifier.promoteGenerationAdmission(
          admission: cut,
          generationId: 'gen-cut',
          amount: null,
          provider: ApiProviderType.openRouter,
          modelId: 'chat-model',
        );
        return cut;
      }

      test(
        "a closing call sets aside only the cut call's unknown price",
        () async {
          final notifier = await blocking();
          final cut = await cutCall(notifier);
          // The trap: an ordinary admission is refused by the cut call.
          expect(await send(notifier), isNull);
          final grant = await closingGrant(notifier, cut.reservationId);
          expect(grant, isNotNull);
          expect(grant!.exemptHold, isTrue);
          final answer = grant.reservation;
          expect(answer.reservationId, isNot(cut.reservationId));
          // The closing call's own unknown counts for any later attempt.
          await answer.dispatch();
          expect(await closing(notifier, cut.reservationId), isNull);
        },
      );

      test('the closing exemption keeps every other limit', () async {
        final notifier = await blocking();
        final cut = await cutCall(notifier);
        notifier.reserveGenerationCost(
          identity: guest,
          generationId: 'other-send-generation',
          amount: null,
          provider: ApiProviderType.openRouter,
          modelId: 'chat-model',
        );
        expect(await closing(notifier, cut.reservationId), isNull);
        notifier.releaseGenerationReservation(
          identity: guest,
          generationId: 'other-send-generation',
        );
        expect(
          await closing(notifier, 'admission:stale-operation'),
          isNull,
          reason: 'a stale id exempts nothing',
        );
        notifier.reserveGenerationCost(
          identity: LocalDataIdentity.authenticated('other-account'),
          generationId: 'foreign-operation',
          amount: null,
          provider: ApiProviderType.openRouter,
          modelId: 'chat-model',
        );
        expect(
          await closing(notifier, 'foreign-operation'),
          isNull,
          reason: "another account's hold exempts nothing",
        );
        // Priced over the limit, the cut call refuses like any spend.
        notifier.reserveGenerationCost(
          identity: guest,
          generationId: 'gen-cut',
          amount: 20,
          provider: ApiProviderType.openRouter,
          modelId: 'chat-model',
        );
        expect(await closing(notifier, cut.reservationId), isNull);
      });

      test('a cut call already priced is not reported as set aside', () async {
        final notifier = await blocking();
        final cut = await cutCall(notifier);
        // The bill arrived under the limit before the closing admission.
        notifier.reserveGenerationCost(
          identity: guest,
          generationId: 'gen-cut',
          amount: 1,
          provider: ApiProviderType.openRouter,
          modelId: 'chat-model',
        );
        final grant = await closingGrant(notifier, cut.reservationId);
        expect(grant, isNotNull);
        expect(grant!.exemptHold, isFalse);
      });

      test('settled spend over the limit still refuses the closing', () async {
        final notifier = await blocking(dailyLimit: 1);
        final cut = await cutCall(notifier);
        notifier.reserveGenerationCost(
          identity: guest,
          generationId: 'gen-paid',
          amount: 2,
          provider: ApiProviderType.openRouter,
          modelId: 'chat-model',
        );
        notifier.reconcileGenerationCost(
          identity: guest,
          generationId: 'gen-paid',
          exactCost: 2,
          isNewCostEvent: true,
          provider: ApiProviderType.openRouter,
        );
        expect(notifier.dailySpend, greaterThanOrEqualTo(1));
        expect(await closing(notifier, cut.reservationId), isNull);
      });
    });

    test('reservations remain isolated across identity switches', () async {
      isFreeTierMode = true;
      when(() => openRouter.isFreeTier).thenReturn(true);
      const guest = LocalDataIdentity.guest();
      final account = LocalDataIdentity.authenticated('budget-account');
      var notifier = container.read(budgetProvider.notifier);
      await notifier.updateSettings(
        const BudgetSettings(dailyLimit: 1, blockOnExceed: true),
      );
      notifier.reserveGenerationCost(
        identity: guest,
        generationId: 'guest-generation',
        amount: 1,
        provider: ApiProviderType.openRouter,
        modelId: 'model',
      );
      expect(await notifier.shouldBlockSending(), isTrue);

      container.read(localDataIdentityProvider.notifier).setForTesting(account);
      notifier = container.read(budgetProvider.notifier);
      await notifier.updateSettings(
        const BudgetSettings(dailyLimit: 1, blockOnExceed: true),
      );
      expect(notifier.activeReservationCount(), 0);
      expect(await notifier.shouldBlockSending(), isFalse);
      notifier.reserveGenerationCost(
        identity: account,
        generationId: 'account-generation',
        amount: 1,
        provider: ApiProviderType.openRouter,
        modelId: 'model',
      );
      expect(await notifier.shouldBlockSending(), isTrue);

      container.read(localDataIdentityProvider.notifier).setForTesting(guest);
      notifier = container.read(budgetProvider.notifier);
      expect(notifier.activeReservationCount(), 1);
      expect(await notifier.shouldBlockSending(), isTrue);
    });

    test('daily reservation stops applying after UTC rollover', () async {
      isFreeTierMode = true;
      when(() => openRouter.isFreeTier).thenReturn(true);
      final notifier = container.read(budgetProvider.notifier);
      await notifier.updateSettings(
        const BudgetSettings(dailyLimit: 0.5, blockOnExceed: true),
      );
      await notifier.recalculate();
      notifier.reserveGenerationCost(
        identity: const LocalDataIdentity.guest(),
        generationId: 'rollover-generation',
        amount: 0.5,
        provider: ApiProviderType.openRouter,
        modelId: 'model',
      );
      expect(await notifier.shouldBlockSending(), isTrue);

      now = DateTime.utc(2026, 7, 25, 0, 1);

      expect(await notifier.shouldBlockSending(), isFalse);
      expect(notifier.dailyReservedSpend, 0);
      expect(notifier.activeReservationCount(), 1);
    });

    test(
      'stale balance response is discarded across a reservation epoch',
      () async {
        when(() => openRouter.getBalance()).thenAnswer(
          (_) async => const OpenRouterBalance(
            usage: 0,
            usageDaily: 0,
            usageWeekly: 0,
            usageMonthly: 0,
            isFreeTier: false,
          ),
        );
        final notifier = container.read(budgetProvider.notifier);
        await notifier.updateSettings(
          const BudgetSettings(dailyLimit: 1, blockOnExceed: true),
        );
        await notifier.recalculate();

        final staleResponse = Completer<OpenRouterBalance>();
        final staleStarted = Completer<void>();
        final freshStarted = Completer<void>();
        var refreshCalls = 0;
        when(() => openRouter.getBalance()).thenAnswer((_) {
          refreshCalls += 1;
          if (refreshCalls == 1) {
            staleStarted.complete();
            return staleResponse.future;
          }
          if (!freshStarted.isCompleted) freshStarted.complete();
          return Future.value(
            const OpenRouterBalance(
              usage: 0.2,
              usageDaily: 0.2,
              usageWeekly: 0.2,
              usageMonthly: 0.2,
              isFreeTier: false,
            ),
          );
        });
        now = now.add(const Duration(seconds: 61));
        final admission = notifier.shouldBlockSending();
        await staleStarted.future;
        notifier.reserveGenerationCost(
          identity: const LocalDataIdentity.guest(),
          generationId: 'epoch-generation',
          amount: 0.2,
          provider: ApiProviderType.openRouter,
          modelId: 'model',
        );
        staleResponse.complete(
          const OpenRouterBalance(
            usage: 99,
            usageDaily: 99,
            usageWeekly: 99,
            usageMonthly: 99,
            isFreeTier: false,
          ),
        );

        expect(await admission, isFalse);
        expect(notifier.source, BudgetSource.openRouter);
        expect(notifier.dailySpend, 0);

        notifier.reconcileGenerationCost(
          identity: const LocalDataIdentity.guest(),
          generationId: 'epoch-generation',
          exactCost: 0.2,
          isNewCostEvent: true,
          provider: ApiProviderType.openRouter,
        );
        await freshStarted.future;
        await Future<void>.value();

        expect(refreshCalls, 2);
        expect(notifier.dailySpend, 0.2);
      },
    );
  });
}
