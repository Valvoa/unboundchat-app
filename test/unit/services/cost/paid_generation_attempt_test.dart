// SPDX-License-Identifier: MIT
import 'dart:ui';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/chat/title_generation_service.dart';

import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/utils/hash_utils.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/settings/data/models/budget_settings.dart';
import 'package:unboundchat/features/settings/data/providers/budget_provider.dart';
import 'package:unboundchat/features/settings/data/repositories/cost_event_repository.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/cost/cost_reservation_ledger.dart';
import 'package:unboundchat/services/cost/generation_cost_recorder.dart';
import 'package:unboundchat/services/free_tier/free_tier_providers.dart';
import 'package:unboundchat/services/privacy/ai_transfer_client_admission.dart'
    show
        AiTransferAdmissionException,
        AiTransferAdmissionFailure,
        AiTransferClientAdmission;
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/shared/providers/app_localizations_provider.dart';

import 'package:unboundchat/core/local_data/identity_pinned_reader.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/agent/ocr/agent_ocr_engine.dart';
import 'package:unboundchat/services/agent/runtime/tools/audio/audio_transcription_service.dart';
import 'package:unboundchat/services/helpers/helper_model_notifier.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent_store.dart';
import 'package:unboundchat/services/voice/cloud_tts_service.dart';
import '../../../helpers/voice_wav.dart';

import '../../../helpers/mock_services.dart';
import '../../../helpers/silent_error_log_capture.dart';

const _guest = LocalDataIdentity.guest();
final _now = DateTime.utc(2026, 9, 1, 12);

/// A real ledger over [journal], which is what a restarted process reads.
final class _Journal {
  final journal = <String, String>{};
  final ledger = CostReservationLedger();
  Future<void> Function()? beforeDispatch;
  var _sequence = 0;

  static SecureStorageService storageFor(Map<String, String> journal) {
    final storage = MockSecureStorageService();
    when(() => storage.localDataIdentity).thenReturn(_guest);
    when(() => storage.read(any())).thenAnswer(
      (call) async => journal[call.positionalArguments[0] as String],
    );
    when(() => storage.write(any(), any())).thenAnswer((call) async {
      journal[call.positionalArguments[0] as String] =
          call.positionalArguments[1] as String;
    });
    when(() => storage.delete(any())).thenAnswer((call) async {
      journal.remove(call.positionalArguments[0] as String);
    });
    return storage;
  }

  /// The holds a process started from [saved] would restore.
  static Future<List<GenerationCostReservation>> restore(
    Map<String, String> saved,
  ) async {
    final restarted = CostReservationLedger();
    await restarted.initialize(_guest, storageFor(Map.of(saved)), now: _now);
    return restarted.entries(_guest);
  }

  String nextId() => 'operation-${++_sequence}';
}

/// Mirrors the production admission/promotion/reconciliation contract over a
/// real ledger, without the budget's clock, OpenRouter or recovery timers.
class _LedgerBudget extends BudgetNotifier {
  _LedgerBudget(this.durable);

  final _Journal durable;
  final recorded = <double>[];
  bool deny = false;
  var admitted = 0;

  CostReservationLedger get _ledger => durable.ledger;

  @override
  BudgetSettings build() => BudgetSettings.defaults;

  @override
  BudgetWarning? getBudgetWarning() => null;

  @override
  Future<void> recordCost(double cost) async => recorded.add(cost);

  @override
  Future<GenerationAdmissionReservation?> reserveGenerationAdmission({
    required LocalDataIdentity identity,
    required ApiProviderType provider,
    required String modelId,
  }) async {
    if (deny) return null;
    admitted++;
    final id = durable.nextId();
    _ledger.reserve(
      identity: identity,
      generationId: id,
      amount: null,
      provider: provider,
      modelId: modelId,
      now: _now,
    );
    late final GenerationAdmissionReservation admission;
    admission = GenerationAdmissionReservation(
      identity: identity,
      reservationId: id,
      release: () =>
          _ledger.reconcile(identity: identity, generationId: id, now: _now),
      dispatch: () async {
        await durable.beforeDispatch?.call();
        await _ledger.dispatch(admission);
      },
      persist: () => _ledger.flush(identity),
    );
    return admission;
  }

  /// Parents each nested admission named; the hold itself is ordinary.
  final nestedParents = <GenerationAdmissionReservation>[];

  @override
  Future<GenerationAdmissionReservation?> reserveNestedGenerationAdmission({
    required GenerationAdmissionReservation parent,
    required LocalDataIdentity identity,
    required ApiProviderType provider,
    required String modelId,
  }) async {
    nestedParents.add(parent);
    return reserveGenerationAdmission(
      identity: identity,
      provider: provider,
      modelId: modelId,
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
    if (!admission.isActive) return;
    _ledger.replace(
      identity: admission.identity,
      previousGenerationId: admission.reservationId,
      generationId: generationId,
      amount: amount,
      provider: provider,
      modelId: modelId,
      now: _now,
    );
    admission.transfer();
  }

  @override
  void reserveGenerationCost({
    required LocalDataIdentity identity,
    required String generationId,
    required double? amount,
    required ApiProviderType provider,
    required String modelId,
  }) {
    _ledger.reserve(
      identity: identity,
      generationId: generationId,
      amount: amount,
      provider: provider,
      modelId: modelId,
      now: _now,
    );
  }

  @override
  void reconcileGenerationCost({
    required LocalDataIdentity identity,
    required String generationId,
    required double exactCost,
    required bool isNewCostEvent,
    required ApiProviderType provider,
  }) {
    final held = _ledger.reconcile(
      identity: identity,
      generationId: generationId,
      now: _now,
    );
    if (isNewCostEvent && exactCost > 0 && held.reservation != null) {
      recorded.add(exactCost);
    }
  }
}

class _Identity extends LocalDataIdentityNotifier {
  @override
  LocalDataIdentity build() => _guest;

  void change(LocalDataIdentity identity) => state = identity;
}

class _ConsentPersistence extends Fake
    implements AiTransferConsentPersistence {}

/// Refuses after provider handoff, optionally after a metadata-free response.
class _RefusingProvider extends MockOpenRouterService {
  _RefusingProvider(this.admission, this.respond);
  final AiTransferClientAdmission admission;
  final bool respond;
  int handoffs = 0;
  Future<void> Function()? onHandoff;
  static const refusal = AiTransferAdmissionException(
    AiTransferAdmissionFailure.contextChanged,
  );

  @override
  bool get isFreeTier => false;
  @override
  AiTransferClientAdmission get consentAdmission => admission;

  Stream<StreamingChunk> _stream() async* {
    handoffs++;
    await onHandoff?.call();
    if (respond) yield const StreamingChunk(content: 'partial');
    throw refusal;
  }

  Future<Never> _completion(Invocation invocation) async {
    handoffs++;
    await onHandoff?.call();
    if (respond) {
      (invocation.namedArguments[#onGeneration] as OpenRouterGenerationCallback)
          .call(null, null);
    }
    throw refusal;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #streamMessage) return _stream();
    if (invocation.memberName == #generateSpeech ||
        invocation.memberName == #sendSingleMessage) {
      return _completion(invocation);
    }
    return super.noSuchMethod(invocation);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    registerFallbackValue(ApiProvider.openRouter);
  });

  late AppDatabase db;
  late _Journal durable;
  late MockOpenRouterService service;
  late MockSecureStorageService storage;
  late ProviderContainer container;
  late _LedgerBudget budget;
  late GenerationCostRecorder recorder;

  setUp(() async {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    durable = _Journal();
    await durable.ledger.initialize(
      _guest,
      _Journal.storageFor(durable.journal),
      now: _now,
    );
    service = MockOpenRouterService();
    when(() => service.isFreeTier).thenReturn(false);
    storage = MockSecureStorageService();
    when(() => storage.getApiKey(any())).thenAnswer((_) async => 'key');
    container = ProviderContainer(
      overrides: [
        localDataIdentityProvider.overrideWith(_Identity.new),
        asyncOpenRouterServiceProvider.overrideWith((_) async => service),
        secureStorageProvider.overrideWithValue(storage),
        isFreeTierModeProvider.overrideWith((_) async => false),
        costEventRepositoryProvider.overrideWith(
          (_) => CostEventRepository(db),
        ),
        costReservationLedgerProvider.overrideWithValue(durable.ledger),
        allModelsProvider.overrideWithValue(const [
          UnifiedModel(
            id: 'helper-model',
            name: 'Helper',
            provider: ApiProviderType.openRouter,
            supportsAudio: true,
            supportsImageGeneration: true,
          ),
        ]),
        appLocalizationsProvider.overrideWithValue(
          lookupAppLocalizations(const Locale('en')),
        ),
        budgetProvider.overrideWith(() => _LedgerBudget(durable)),
        // Settlement polls without waiting on the real clock.
        generationCostRecorderProvider.overrideWith(
          (ref) => GenerationCostRecorder(ref, pollDelay: (_) async {}),
        ),
      ],
    );
    budget = container.read(budgetProvider.notifier) as _LedgerBudget;
    recorder = container.read(generationCostRecorderProvider);
  });

  tearDown(() async {
    container.dispose();
    await db.close();
  });

  void switchAccount() =>
      (container.read(localDataIdentityProvider.notifier) as _Identity).change(
        LocalDataIdentity.authenticated('account-b'),
      );

  Future<int> costEvents() async =>
      (await db.select(db.costEvents).get()).length;

  for (final started in [false, true]) {
    test(
      'single title consent refusal retains only a started stream ($started)',
      () async {
        const refusal = AiTransferAdmissionException(
          AiTransferAdmissionFailure.permissionRequired,
        );
        Stream<StreamingChunk> open() async* {
          if (started) yield const StreamingChunk(content: 'partial');
          throw refusal;
        }

        await expectLater(
          recorder.runPaid<void>(
            provider: ApiProviderType.openAi,
            modelId: 'helper-model',
            request: (attempt) => attempt.consumeSingleStream(open, (_) {}),
          ),
          throwsA(same(refusal)),
        );
        expect(
          await _Journal.restore(durable.journal),
          started ? hasLength(1) : isEmpty,
        );
      },
    );
  }

  for (final proof in [true, false]) {
    test('OpenRouter title needs provider refusal proof: $proof', () async {
      SharedPreferences.setMockInitialValues({
        'helper_chat_naming_model_key': 'openRouter:helper-model',
      });
      when(
        () => service.streamMessage(
          modelId: any(named: 'modelId'),
          messages: any(named: 'messages'),
          maxTokens: 100,
          cancelToken: any(named: 'cancelToken'),
          transferPurpose: AiTransferPurpose.title,
          transferOperation: any(named: 'transferOperation'),
          requestIsCurrent: any(named: 'requestIsCurrent'),
          freeTierPurpose: any(named: 'freeTierPurpose'),
          zdrEnabled: false,
        ),
      ).thenAnswer(
        (_) => Stream.error(
          OpenRouterException(
            'refused',
            statusCode: 429,
            rejectedBeforeOutput: proof,
          ),
        ),
      );
      await container
          .read(titleGenerationServiceProvider)
          .generateTitleAndEmoji('private');
      expect(budget.admitted, 1);
      expect(
        await _Journal.restore(durable.journal),
        proof ? isEmpty : hasLength(1),
      );
    });
  }

  test(
    'stale production title callback releases its persisted budget hold',
    () async {
      SharedPreferences.setMockInitialValues({
        'helper_chat_naming_enabled': true,
        'helper_chat_naming_model_key': 'openRouter:helper-model',
      });
      var current = true;
      durable.beforeDispatch = () async {
        current = false;
      };
      await expectLater(
        container
            .read(titleGenerationServiceProvider)
            .generateTitleAndEmoji(
              'Test title',
              requestIsCurrent: () => current,
            ),
        throwsA(isA<AiTransferAdmissionException>()),
      );
      expect(budget.admitted, 1);
      expect(durable.ledger.entries(_guest), isEmpty);
      expect(await _Journal.restore(durable.journal), isEmpty);
      expect(durable.ledger.totals(_guest, _now).unpricedDaily, isFalse);
      expect(await costEvents(), 0);
      verifyNever(
        () => service.streamMessage(
          modelId: any(named: 'modelId'),
          messages: any(named: 'messages'),
        ),
      );
    },
  );

  for (final caller in [
    'cloud speech',
    'image',
    'agent speech',
    'OCR',
    'UI annotation',
    'transcription',
  ]) {
    for (final boundary in [
      'before handoff',
      'after handoff',
      'after response',
    ]) {
      test(
        '$caller refusal $boundary preserves durable budget truth',
        () async {
          SharedPreferences.setMockInitialValues({
            'helper_playback_enabled': true,
            'helper_playback_model_key': 'openRouter:helper-model',
            'helper_transcription_enabled': true,
            'helper_transcription_model_key': 'openRouter:helper-model',
          });
          final logs = SilentErrorLogCapture()..install();
          addTearDown(logs.clear);
          var current = true;
          CloudTtsGeneration? speechOwner;
          final consent = AiTransferConsentService(
            identity: _guest,
            store: AiTransferConsentStore(_ConsentPersistence()),
            identityIsCurrent: () => true,
          )..configure('test');
          final operation = consent.beginOperation();
          final provider = _RefusingProvider(
            AiTransferClientAdmission(
              service: consent,
              authorityIsCurrent: () async => true,
            ),
            boundary == 'after response',
          );
          provider.onHandoff = () async {
            final saved = (await _Journal.restore(durable.journal)).single;
            expect(saved.dispatched, isTrue);
            expect(saved.isUnpriced, isTrue);
          };
          service = provider;
          if (boundary == 'before handoff') {
            durable.beforeDispatch = () async {
              current = false;
              consent.invalidatePendingReviews();
              speechOwner?.cancel();
            };
          }
          await container
              .read(helperModelSettingsProvider.notifier)
              .waitForLoad();
          Future<void> invoke() async {
            if (caller == 'cloud speech') {
              speechOwner = container
                  .read(cloudTtsServiceProvider)
                  .beginGeneration();
              expect(
                await container
                    .read(cloudTtsServiceProvider)
                    .generateAudio('Synthetic speech', generation: speechOwner),
                isNull,
              );
            } else if (caller == 'transcription') {
              await AudioTranscriptionService(
                container.read(identityPinnedReaderProvider(_guest)),
              ).transcribeAudio(
                voiceWav(),
                'wav',
                transferOperation: operation,
                ownerIsCurrent: () => current,
              );
            } else if (caller == 'OCR' || caller == 'UI annotation') {
              final engine = OpenRouterAgentOcrEngine(
                provider,
                costRecorder: recorder,
              );
              const source = AgentOcrSource(
                bytes: [1],
                mimeType: 'image/png',
                fileName: 'synthetic.png',
                kind: AgentOcrSourceKind.image,
              );
              if (caller == 'OCR') {
                await engine.extractText(
                  modelId: 'helper-model',
                  source: source,
                  transferOperation: operation,
                  requestIsCurrent: () => current,
                  maxTextChars: 100,
                  maxTables: 0,
                  maxTableRows: 0,
                  maxCharts: 0,
                  maxChartSeries: 0,
                  maxChartPoints: 0,
                );
              } else {
                await engine.annotateUiScreenshot(
                  modelId: 'helper-model',
                  source: source,
                  transferOperation: operation,
                  requestIsCurrent: () => current,
                  maxElements: 1,
                  maxIssues: 1,
                );
              }
            } else {
              final run = await AgentRunRepository(
                db,
              ).createRun(query: 'Synthetic', title: 'Synthetic');
              final workspace = AgentWorkspaceRepository(db);
              final call = AgentCapabilityCall(
                run: run,
                name: caller,
                arguments: {
                  'prompt': 'Synthetic image',
                  'text': 'Synthetic speech',
                },
                executionScope: null,
                modelId: 'helper-model',
                transferOperation: operation,
                requestIsCurrent: () => current,
                requireRequestCurrent: () {
                  if (!current) throw _RefusingProvider.refusal;
                },
              );
              if (caller == 'image') {
                await AgentGenerateImageCapability(
                  workspace,
                  provider,
                  recorder,
                  container.read(allModelsProvider),
                ).execute(call);
              } else {
                await AgentTextToSpeechCapability(
                  workspace,
                  provider,
                  recorder,
                  'openRouter:helper-model',
                ).execute(call);
              }
            }
          }

          if (caller == 'cloud speech') {
            await invoke();
            expect(
              logs.lines.join('\n'),
              contains('event=ui.cloud_speech_generate.blocked'),
            );
          } else {
            await expectLater(
              invoke(),
              throwsA(isA<AiTransferAdmissionException>()),
            );
          }
          expect(budget.admitted, 1);
          expect(provider.handoffs, boundary == 'before handoff' ? 0 : 1);
          final restored = await _Journal.restore(durable.journal);
          if (boundary == 'before handoff') {
            expect(durable.ledger.entries(_guest), isEmpty);
            expect(restored, isEmpty);
            expect(durable.ledger.totals(_guest, _now).unpricedDaily, isFalse);
          } else {
            expect(restored.single.dispatched, isTrue);
            expect(restored.single.isUnpriced, isTrue);
            expect(durable.ledger.totals(_guest, _now).unpricedDaily, isTrue);
          }
          expect(await costEvents(), 0);
        },
      );
    }
  }

  test(
    'pre-handoff refusal after hold persistence releases durable liability',
    () async {
      var current = true;
      var sent = false;
      durable.beforeDispatch = () async {
        current = false;
      };
      await expectLater(
        recorder.runPaid<void>(
          modelId: 'helper-model',
          service: service,
          request: (attempt) async {
            attempt.checkBeforeDispatch(() {
              if (!current) {
                throw const AiTransferAdmissionException(
                  AiTransferAdmissionFailure.contextChanged,
                );
              }
            });
            sent = true;
          },
        ),
        throwsA(isA<AiTransferAdmissionException>()),
      );
      expect(sent, isFalse);
      expect(durable.ledger.entries(_guest), isEmpty);
      expect(await _Journal.restore(durable.journal), isEmpty);
      expect(durable.ledger.totals(_guest, _now).unpricedDaily, isFalse);
      expect(await costEvents(), 0);
    },
  );

  test('the hold is saved as dispatched before the provider call', () async {
    List<GenerationCostReservation>? atHandoff;

    await recorder.runPaid<void>(
      modelId: 'helper-model',
      service: service,
      request: (attempt) async {
        atHandoff = await _Journal.restore(durable.journal);
        attempt.capture(
          'gen-helper',
          const TokenUsage(
            promptTokens: 3,
            completionTokens: 2,
            totalTokens: 5,
            cost: 0.002,
          ),
        );
      },
    );

    final saved = atHandoff!.single;
    expect(saved.operationId, 'operation-1');
    expect(saved.dispatched, isTrue);
    expect(saved.isUnpriced, isTrue);
    expect(durable.ledger.entries(_guest), isEmpty);
    expect(budget.recorded, [0.002]);
    expect(await costEvents(), 1);

    // A duplicate settlement of the same generation changes nothing.
    await recorder.recordOpenRouter(
      modelId: 'helper-model',
      metadata: const GenerationCostMetadata(
        generationId: 'gen-helper',
        usage: TokenUsage(
          promptTokens: 3,
          completionTokens: 2,
          totalTokens: 5,
          cost: 0.002,
        ),
      ),
      service: service,
    );
    expect(budget.recorded, [0.002]);
    expect(await costEvents(), 1);
    expect(durable.ledger.entries(_guest), isEmpty);
  });

  for (final provider in [
    ApiProviderType.openRouter,
    ApiProviderType.openAi,
    ApiProviderType.google,
  ]) {
    test('$provider retains the dispatch key after replacement', () async {
      var key = 'dispatch-key';
      when(() => storage.getApiKey(any())).thenAnswer((_) async => key);

      await recorder.runPaid<void>(
        provider: provider,
        modelId: 'helper-model',
        service: service,
        request: (attempt) async {
          key = 'replacement-key';
          attempt.capture(
            'gen-key-rotation',
            const TokenUsage(
              promptTokens: 3,
              completionTokens: 2,
              totalTokens: 5,
              cost: 0.002,
            ),
          );
        },
      );

      final event = (await db.select(db.costEvents).get()).single;
      expect(
        event.apiKeyHash,
        provider == ApiProviderType.openRouter
            ? hashApiKey('dispatch-key')
            : hashApiKeyForCostBucket(
                bucket: 'direct_${provider.name}',
                apiKey: 'dispatch-key',
              ),
      );
      verify(() => storage.getApiKey(any())).called(1);
      expect(budget.recorded, [0.002]);
    });
  }

  for (final initialKey in ['dispatch-key', null]) {
    test(
      'delayed settlement retains initial attribution: $initialKey',
      () async {
        var key = initialKey;
        when(() => storage.getApiKey(any())).thenAnswer((_) async => key);
        when(() => service.getGenerationInfo('gen-delayed-key')).thenAnswer((
          _,
        ) async {
          key = 'replacement-key';
          return const GenerationInfo(
            id: 'gen-delayed-key',
            totalCost: 0.004,
            model: 'helper-model',
          );
        });

        await recorder.runPaid<void>(
          modelId: 'helper-model',
          service: service,
          request: (attempt) async => attempt.capture('gen-delayed-key', null),
        );

        final event = (await db.select(db.costEvents).get()).single;
        expect(
          event.apiKeyHash,
          initialKey == null ? 'unknown' : hashApiKey(initialKey),
        );
        verify(() => storage.getApiKey(any())).called(1);
        expect(budget.recorded, [0.004]);
      },
    );
  }

  test('a crash after handoff restores a hold restart can settle', () async {
    when(() => service.getGenerationInfo('gen-crash')).thenAnswer(
      (_) async => const GenerationInfo(
        id: 'gen-crash',
        totalCost: 0,
        costPresent: false,
        model: 'helper-model',
      ),
    );

    await expectLater(
      recorder.runPaid<void>(
        modelId: 'helper-model',
        service: service,
        request: (attempt) async {
          attempt.capture('gen-crash', null);
          throw StateError('stream broke');
        },
      ),
      throwsStateError,
    );

    final restored = (await _Journal.restore(durable.journal)).single;
    expect(restored.operationId, 'operation-1');
    expect(restored.generationId, 'gen-crash');
    // The provider never reported a cost: unknown, never zero.
    expect(restored.isUnpriced, isTrue);
    expect(await costEvents(), 0);
  });

  test('a reply with neither ID nor cost keeps an unknown hold', () async {
    await recorder.runPaid<void>(
      modelId: 'helper-model',
      service: service,
      request: (_) async {},
    );

    final held = durable.ledger.entries(_guest).single;
    expect(held.isUnpriced, isTrue);
    expect(held.dispatched, isTrue);
    expect(
      durable.ledger.totals(_guest, _now).unpricedDaily,
      isTrue,
      reason: 'an unknown bill must keep blocking, not count as zero',
    );
    expect(await costEvents(), 0);
  });

  test('a late zero settles the hold for a known-free model', () async {
    when(() => service.getGenerationInfo('gen-zero')).thenAnswer(
      (_) async => GenerationInfo.fromJson({
        'id': 'gen-zero',
        'total_cost': 0,
        'model': 'helper-model:free',
      }),
    );

    await recorder.runPaid<void>(
      modelId: 'helper-model:free',
      service: service,
      request: (attempt) async => attempt.capture('gen-zero', null),
    );

    expect(durable.ledger.entries(_guest), isEmpty);
    expect(budget.recorded, isEmpty);
    expect(await costEvents(), 1);
  });

  // `/generation` reports a provisional zero for paid generations before the
  // bill settles; recording it would deduplicate the real bill away.
  test('a late paid-model zero stays provisional and keeps its hold', () async {
    when(() => service.getGenerationInfo('gen-paid-zero')).thenAnswer(
      (_) async => GenerationInfo.fromJson({
        'id': 'gen-paid-zero',
        'total_cost': 0,
        'model': 'helper-model',
      }),
    );

    await recorder.runPaid<void>(
      modelId: 'helper-model',
      service: service,
      request: (attempt) async => attempt.capture('gen-paid-zero', null),
    );

    expect(durable.ledger.entries(_guest).single.isUnpriced, isTrue);
    expect(budget.recorded, isEmpty);
    expect(await costEvents(), 0);
  });

  test('a streamed zero without an endpoint bill retains its hold', () async {
    when(
      () => service.getGenerationInfo('gen-stream-zero'),
    ).thenAnswer((_) async => null);
    await recorder.runPaid<void>(
      modelId: 'helper-model',
      service: service,
      request: (attempt) async => attempt.capture(
        'gen-stream-zero',
        const TokenUsage(
          promptTokens: 3,
          completionTokens: 2,
          totalTokens: 5,
          cost: 0,
        ),
      ),
    );

    expect(durable.ledger.entries(_guest).single.isUnpriced, isTrue);
    expect(budget.recorded, isEmpty);
    expect(await costEvents(), 0);
  });

  test('a late positive bill settles the hold at its real cost', () async {
    when(() => service.getGenerationInfo('gen-late')).thenAnswer(
      (_) async => const GenerationInfo(
        id: 'gen-late',
        totalCost: 0.004,
        model: 'helper-model',
      ),
    );

    await recorder.runPaid<void>(
      modelId: 'helper-model',
      service: service,
      request: (attempt) async => attempt.capture('gen-late', null),
    );

    expect(durable.ledger.entries(_guest), isEmpty);
    expect(budget.recorded, [0.004]);
  });

  for (final responseObserved in [false, true]) {
    test(
      'a late consent refusal keeps its hold (response: $responseObserved)',
      () async {
        final logs = SilentErrorLogCapture()..install();
        addTearDown(logs.clear);
        await expectLater(
          recorder.runPaid<void>(
            modelId: 'helper-model',
            service: service,
            request: (attempt) async {
              // A provider can answer before it emits billing metadata, then a
              // later admission check can refuse a retry or continuation.
              if (responseObserved) attempt.capture(null, null);
              throw const AiTransferAdmissionException(
                AiTransferAdmissionFailure.contextChanged,
              );
            },
          ),
          throwsA(isA<AiTransferAdmissionException>()),
        );

        final held = (await _Journal.restore(durable.journal)).single;
        expect(
          logs.lines,
          contains(
            allOf(
              contains('event=analytics.cost_recording.blocked'),
              contains('reason=generation_id_unavailable'),
              contains('errorCode=ai_transfer_context_changed'),
            ),
          ),
        );
        expect(held.dispatched, isTrue);
        expect(held.isUnpriced, isTrue);
        expect(durable.ledger.totals(_guest, _now).unpricedDaily, isTrue);
        expect(budget.recorded, isEmpty);
        expect(await costEvents(), 0);
      },
    );
  }

  test('a consent refusal before sending releases the saved hold', () async {
    const refusal = AiTransferAdmissionException(
      AiTransferAdmissionFailure.permissionRequired,
    );
    await expectLater(
      recorder.runPaid<void>(
        modelId: 'helper-model',
        service: service,
        request: (attempt) async {
          attempt.recordPreDispatchRefusal(refusal);
          throw refusal;
        },
      ),
      throwsA(isA<AiTransferAdmissionException>()),
    );

    expect(durable.ledger.entries(_guest), isEmpty);
    expect(await _Journal.restore(durable.journal), isEmpty);
  });

  for (final proofFirst in [false, true]) {
    test(
      'a response invalidates refusal proof (proof first: $proofFirst)',
      () async {
        const refusal = AiTransferAdmissionException(
          AiTransferAdmissionFailure.contextChanged,
        );
        await expectLater(
          recorder.runPaid<void>(
            modelId: 'helper-model',
            service: service,
            request: (attempt) async {
              if (proofFirst) attempt.recordPreDispatchRefusal(refusal);
              attempt.capture(null, null);
              if (!proofFirst) attempt.recordPreDispatchRefusal(refusal);
              throw refusal;
            },
          ),
          throwsA(same(refusal)),
        );
        expect(
          (await _Journal.restore(durable.journal)).single.isUnpriced,
          isTrue,
        );
      },
    );
  }

  test('a denied admission sends nothing', () async {
    budget.deny = true;
    var sent = false;

    await expectLater(
      recorder.runPaid<void>(
        modelId: 'helper-model',
        service: service,
        request: (_) async => sent = true,
      ),
      throwsA(isA<BudgetExceededException>()),
    );

    expect(sent, isFalse);
    expect(durable.ledger.entries(_guest), isEmpty);
  });

  test('an account switch before handoff sends nothing and fences', () async {
    durable.beforeDispatch = () async => switchAccount();
    var sent = false;

    await expectLater(
      recorder.runPaid<void>(
        modelId: 'helper-model',
        service: service,
        request: (_) async => sent = true,
      ),
      throwsStateError,
    );

    expect(sent, isFalse);
    // The old account's saved hold is neither released nor rewritten.
    expect(durable.ledger.entries(_guest).single.dispatched, isTrue);
    expect(
      (await _Journal.restore(durable.journal)).single.generationId,
      'operation-1',
    );
  });

  test('an account switch after handoff leaves settlement fenced', () async {
    await recorder.runPaid<void>(
      modelId: 'helper-model',
      service: service,
      request: (attempt) async {
        attempt.capture(
          'gen-switched',
          const TokenUsage(
            promptTokens: 1,
            completionTokens: 1,
            totalTokens: 2,
            cost: 0.001,
          ),
        );
        switchAccount();
      },
    );

    expect(await costEvents(), 0);
    expect(budget.recorded, isEmpty);
    final held = (await _Journal.restore(durable.journal)).single;
    expect(held.operationId, 'operation-1');
    expect(held.dispatched, isTrue);
  });

  group('a helper nested in a send', () {
    late GenerationAdmissionReservation chat;

    setUp(() async {
      chat = (await budget.reserveGenerationAdmission(
        identity: _guest,
        provider: ApiProviderType.openRouter,
        modelId: 'chat-model',
      ))!;
      await chat.dispatch();
    });

    test('keeps its own saved hold and settles once', () async {
      List<GenerationCostReservation>? atHandoff;

      await recorder.runPaid<void>(
        modelId: 'helper-model',
        service: service,
        parent: chat,
        request: (attempt) async {
          atHandoff = await _Journal.restore(durable.journal);
          attempt.capture(
            'gen-nested',
            const TokenUsage(
              promptTokens: 3,
              completionTokens: 2,
              totalTokens: 5,
              cost: 0.002,
            ),
          );
        },
      );

      expect(budget.nestedParents.single, same(chat));
      // Saved beside the send's hold before handoff, never merged into it.
      expect(atHandoff!.map((row) => row.operationId), [
        'operation-1',
        'operation-2',
      ]);
      expect(atHandoff!.every((row) => row.dispatched), isTrue);
      await recorder.recordOpenRouter(
        modelId: 'helper-model',
        metadata: const GenerationCostMetadata(
          generationId: 'gen-nested',
          usage: TokenUsage(
            promptTokens: 3,
            completionTokens: 2,
            totalTokens: 5,
            cost: 0.002,
          ),
        ),
        service: service,
      );
      expect(budget.recorded, [0.002]);
      expect(await costEvents(), 1);
      // The send's own hold is untouched by its helper's settlement.
      final remaining = durable.ledger.entries(_guest).single;
      expect(remaining.operationId, 'operation-1');
      expect(chat.isActive, isTrue);
    });

    test('crashing after handoff stays pending across restart', () async {
      // Voice transcription shape: audio sent, stream breaks before any ID.
      await expectLater(
        recorder.runPaid<void>(
          modelId: 'transcription-model',
          service: service,
          parent: chat,
          request: (attempt) async {
            attempt.capture(null, null);
            throw StateError('transcription stream broke');
          },
        ),
        throwsStateError,
      );

      final restored = await _Journal.restore(durable.journal);
      final helper = restored.singleWhere(
        (row) => row.operationId == 'operation-2',
      );
      expect(helper.dispatched, isTrue);
      expect(helper.isUnpriced, isTrue, reason: 'unknown, never zero');
      expect(helper.modelId, 'transcription-model');
      expect(
        restored.map((row) => row.operationId),
        containsAll(['operation-1', 'operation-2']),
      );
      expect(await costEvents(), 0);
    });

    test('an account switch before handoff sends nothing', () async {
      durable.beforeDispatch = () async => switchAccount();
      var sent = false;

      await expectLater(
        recorder.runPaid<void>(
          modelId: 'helper-model',
          service: service,
          parent: chat,
          request: (_) async => sent = true,
        ),
        throwsStateError,
      );

      expect(sent, isFalse);
      expect(budget.nestedParents.single, same(chat));
    });
  });

  test('free helper calls skip admission and record after reply', () async {
    await recorder.runPaid<void>(
      modelId: 'helper-model',
      service: service,
      free: true,
      request: (attempt) async => attempt.capture(
        'gen-free',
        const TokenUsage(
          promptTokens: 1,
          completionTokens: 1,
          totalTokens: 2,
          cost: 0.001,
        ),
      ),
    );

    expect(budget.admitted, 0);
    expect(durable.ledger.entries(_guest), isEmpty);
    expect(budget.recorded, [0.001]);
  });
}
