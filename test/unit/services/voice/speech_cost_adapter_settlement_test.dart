// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/cost/generation_cost_lookup.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/settings/data/models/budget_settings.dart';
import 'package:unboundchat/features/settings/data/providers/budget_provider.dart';
import 'package:unboundchat/features/settings/data/repositories/cost_event_repository.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/cost/generation_cost_recorder.dart';
import 'package:unboundchat/services/free_tier/free_tier_providers.dart';
import 'package:unboundchat/services/helpers/helper_model_notifier.dart';
import 'package:unboundchat/services/privacy/privacy_settings_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/voice/cloud_tts_service.dart';

import '../../../helpers/mock_services.dart';
import '../../../helpers/test_database.dart';

class _Budget extends BudgetNotifier {
  final holds = <String, double?>{};
  final costs = <double>[];
  int admissions = 0;
  int dispatches = 0;
  @override
  BudgetSettings build() => BudgetSettings.defaults;
  @override
  Future<GenerationAdmissionReservation?> reserveGenerationAdmission({
    required LocalDataIdentity identity,
    required ApiProviderType provider,
    required String modelId,
  }) async {
    final id = 'synthetic-speech-admission-${++admissions}';
    holds[id] = null;
    return GenerationAdmissionReservation(
      identity: identity,
      reservationId: id,
      release: () => holds.remove(id),
      dispatch: () async {
        dispatches++;
      },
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
    expect(admission.isDispatched, isTrue);
    expect(admission.transfer(), isTrue);
    holds.remove(admission.reservationId);
    holds[generationId] = amount;
  }

  @override
  void reserveGenerationCost({
    required LocalDataIdentity identity,
    required String generationId,
    required double? amount,
    required ApiProviderType provider,
    required String modelId,
  }) => holds[generationId] = amount;
  @override
  void reconcileGenerationCost({
    required LocalDataIdentity identity,
    required String generationId,
    required double exactCost,
    required bool isNewCostEvent,
    required ApiProviderType provider,
  }) {
    holds.remove(generationId);
    if (isNewCostEvent) {
      costs.add(exactCost);
    }
  }
}

/// Observes the real parser's callback after the paid recorder receives it.
/// No generation metadata is injected and every request argument reaches super.
class _ObservedSpeechService extends OpenRouterService {
  _ObservedSpeechService(Dio dio) : super(apiKey: 'synthetic', dio: dio);
  final receivedGeneration = Completer<void>();

  @override
  Future<Uint8List?> generateSpeech({
    AiTransferPurpose? transferPurpose,
    AiTransferConsentOperation? transferOperation,
    bool Function()? requestIsCurrent,
    required String text,
    required String modelId,
    String voice = 'alloy',
    bool zdrEnabled = false,
    void Function(int receivedPcmBytes)? onProgress,
    OpenRouterGenerationCallback? onGeneration,
    void Function()? onRefused,
    CancelToken? cancelToken,
  }) => super.generateSpeech(
    transferPurpose: transferPurpose,
    transferOperation: transferOperation,
    requestIsCurrent: requestIsCurrent,
    text: text,
    modelId: modelId,
    voice: voice,
    zdrEnabled: zdrEnabled,
    onProgress: onProgress,
    onGeneration: (generationId, usage) {
      onGeneration?.call(generationId, usage);
      if (generationId == 'synthetic-speech-generation' &&
          !receivedGeneration.isCompleted) {
        receivedGeneration.complete();
      }
    },
    onRefused: onRefused,
    cancelToken: cancelToken,
  );
}

class _SpeechAdapter implements HttpClientAdapter {
  _SpeechAdapter(this.ending, {required this.knownCost});
  final String ending;
  final bool knownCost;
  final headerQueued = Completer<void>();
  final releaseEnding = Completer<void>();
  final streamJoined = Completer<void>();
  final pollIds = <String>[];
  int speechRequests = 0;
  bool cancelled = false;

  Stream<Uint8List> _speech() async* {
    try {
      yield Uint8List.fromList(
        utf8.encode(
          'data: {"id":"synthetic-speech-generation","choices":[]}\n\n',
        ),
      );
      // Dio may buffer this frame before the speech parser receives it.
      // Only the real parser callback can authorize fixture cancellation.
      headerQueued.complete();
      await releaseEnding.future;
      if (ending == 'throw') {
        throw StateError('Synthetic stream transport failure');
      }
      if (ending == 'error') {
        yield Uint8List.fromList(
          utf8.encode(
            'data: {"error":{"message":"Synthetic streamed refusal"}}\n\n',
          ),
        );
      } else {
        yield Uint8List.fromList(
          utf8.encode(
            'data: {"choices":[{"delta":{"audio":{"data":"AQI="}}}]}\n\ndata: [DONE]\n\n',
          ),
        );
      }
    } finally {
      streamJoined.complete();
    }
  }

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (options.path == '/generation') {
      pollIds.add(options.queryParameters['id'] as String);
      return ResponseBody.fromString(
        jsonEncode(
          knownCost
              ? {
                  'data': {
                    'id': 'synthetic-speech-generation',
                    'model': 'synthetic-speech-model',
                    'total_cost': 0.0125,
                    'tokens_prompt': 12,
                    'tokens_completion': 8,
                  },
                }
              : {'error': 'Synthetic not indexed'},
        ),
        knownCost ? 200 : 404,
        headers: {
          Headers.contentTypeHeader: ['application/json'],
        },
      );
    }
    expect(options.path, '/chat/completions');
    expect(options.method, 'POST');
    speechRequests++;
    unawaited(
      cancelFuture?.then<void>((_) {
        cancelled = true;
      }),
    );
    return ResponseBody(
      _speech(),
      200,
      headers: {
        Headers.contentTypeHeader: ['text/event-stream'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => registerFallbackValue(ApiProvider.openRouter));
  for (final ending in const ['throw', 'error', 'cancel']) {
    for (final knownCost in const [true, false]) {
      test(
        'actual speech $ending after generation ID ${knownCost ? 'polls and settles original bill' : 'retains original unknown liability'}',
        () async {
          SharedPreferences.setMockInitialValues({
            'helper_playback_enabled': true,
            'helper_playback_model_key': 'openRouter:synthetic-speech-model',
          });
          final db = createTestDatabase();
          final adapter = _SpeechAdapter(ending, knownCost: knownCost);
          final router = _ObservedSpeechService(
            Dio()..httpClientAdapter = adapter,
          );
          final storage = MockSecureStorageService();
          when(
            () => storage.getApiKey(any()),
          ).thenAnswer((_) async => 'synthetic');
          final container = ProviderContainer(
            overrides: [
              databaseProvider.overrideWithValue(db),
              secureStorageProvider.overrideWithValue(storage),
              costEventRepositoryProvider.overrideWith(
                (_) => CostEventRepository(db),
              ),
              isFreeTierModeProvider.overrideWith((_) async => false),
              budgetProvider.overrideWith(_Budget.new),
              asyncOpenRouterServiceProvider.overrideWith((_) async => router),
              generationCostRecorderProvider.overrideWith(
                (ref) => GenerationCostRecorder(ref, pollDelay: (_) async {}),
              ),
              zdrEnabledProvider.overrideWithValue(false),
            ],
          );
          final budget = container.read(budgetProvider.notifier) as _Budget;
          await container
              .read(helperModelSettingsProvider.notifier)
              .waitForLoad();
          final speech = container.read(cloudTtsServiceProvider);
          final owner = speech.beginGeneration();
          final audio = speech.generateAudio(
            'Synthetic fixture phrase',
            generation: owner,
          );
          try {
            await router.receivedGeneration.future;
            expect(adapter.headerQueued.isCompleted, isTrue);
            expect(budget.admissions, 1);
            expect(budget.dispatches, 1);
            expect(adapter.pollIds, isEmpty);
            if (ending == 'cancel') {
              owner.cancel();
            }
            adapter.releaseEnding.complete();
            expect(await audio, isNull);
            await owner.completed;
            await adapter.streamJoined.future;
            expect(adapter.speechRequests, 1);
            expect(
              adapter.pollIds,
              // Unknown bills poll once per shared lookup delay.
              List.filled(
                knownCost ? 1 : GenerationCostLookup.retryDelays.length,
                'synthetic-speech-generation',
              ),
            );
            final events = await db.select(db.costEvents).get();
            if (knownCost) {
              expect(events, hasLength(1));
              expect(events.single.generationId, 'synthetic-speech-generation');
              expect(events.single.cost, 0.0125);
              expect(events.single.promptTokens, 12);
              expect(events.single.completionTokens, 8);
              expect(budget.costs, [0.0125]);
              expect(budget.holds, isEmpty);
            } else {
              expect(events, isEmpty);
              expect(budget.costs, isEmpty);
              expect(budget.holds, {'synthetic-speech-generation': null});
            }
            if (ending == 'cancel') {
              expect(adapter.cancelled, isTrue);
            }
          } finally {
            if (!adapter.releaseEnding.isCompleted) {
              adapter.releaseEnding.complete();
            }
            owner.cancel();
            await audio;
            await owner.completed;
            container.dispose();
            await db.close();
          }
        },
      );
    }
  }
}
