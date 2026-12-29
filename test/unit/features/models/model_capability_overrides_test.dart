// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/features/models/data/providers/model_capability_overrides_provider.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/models/domain/model_capability.dart';
import 'package:unboundchat/features/self_hosted/data/providers/self_hosted_providers.dart';
import 'package:unboundchat/services/api/gemini_service.dart';
import 'package:unboundchat/services/api/codex_service.dart';
import 'package:unboundchat/services/api/openai_service.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/models/capability_error_classifier.dart';

final class _MockGeminiService extends Mock implements GeminiService {}

final class _MockOpenRouterService extends Mock implements OpenRouterService {}

const _learnedKey = 'model_capability_learned_rejections_v1';
const _userKey = 'model_capability_user_overrides_v1';
const _geminiKey = 'google:gemini-3.8-flash';

final _learnedAt = DateTime.utc(2026, 9, 22, 12);

ProviderContainer _container({
  required CapabilityRejectionReporter reporter,
  DateTime? now,
  List<Override> overrides = const [],
}) {
  final container = ProviderContainer(
    overrides: [
      capabilityRejectionReporterProvider.overrideWithValue(reporter),
      modelCapabilityClockProvider.overrideWithValue(() => now ?? _learnedAt),
      ...overrides,
    ],
  );
  addTearDown(container.dispose);
  return container;
}

Future<ModelCapabilityOverrides> _resolvedOverrides(
  ProviderContainer container,
) async {
  container.listen(modelCapabilityOverridesProvider, (_, _) {});
  await container
      .read(modelCapabilityOverridesProvider.notifier)
      .waitForResolution();
  return container.read(modelCapabilityOverridesProvider);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late CapabilityRejectionReporter reporter;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    reporter = CapabilityRejectionReporter();
  });

  tearDown(() => reporter.close());

  group('learned rejections', () {
    test('a reported rejection is learned and persisted', () async {
      final container = _container(reporter: reporter);
      await _resolvedOverrides(container);

      reporter.report(
        const CapabilityRejection(
          modelKey: _geminiKey,
          capability: ModelCapability.audio,
        ),
      );
      await pumpEventQueue();

      final overrides = container.read(modelCapabilityOverridesProvider);
      expect(overrides.isRejected(_geminiKey, ModelCapability.audio), isTrue);
      expect(overrides.isRejected(_geminiKey, ModelCapability.vision), isFalse);

      final prefs = await SharedPreferences.getInstance();
      expect(jsonDecode(prefs.getString(_learnedKey)!), {
        _geminiKey: {'audio': _learnedAt.toIso8601String()},
      });

      // A fresh session restores it.
      final restored = await _resolvedOverrides(
        _container(reporter: CapabilityRejectionReporter()),
      );
      expect(restored.isRejected(_geminiKey, ModelCapability.audio), isTrue);
    });

    test('a learned rejection expires so the input is retried', () async {
      SharedPreferences.setMockInitialValues({
        _learnedKey: jsonEncode({
          _geminiKey: {'audio': _learnedAt.toIso8601String()},
        }),
      });

      final fresh = await _resolvedOverrides(
        _container(
          reporter: reporter,
          now: _learnedAt.add(const Duration(days: 29)),
        ),
      );
      expect(fresh.isRejected(_geminiKey, ModelCapability.audio), isTrue);

      final expired = await _resolvedOverrides(
        _container(
          reporter: CapabilityRejectionReporter(),
          now: _learnedAt.add(const Duration(days: 31)),
        ),
      );
      expect(expired.isRejected(_geminiKey, ModelCapability.audio), isFalse);
    });

    test('malformed persisted data degrades to no overrides', () async {
      SharedPreferences.setMockInitialValues({
        _learnedKey: '{not json',
        _userKey: jsonEncode({
          _geminiKey: {'vision': 'yes', 'unknown': true, 'files': false},
        }),
      });
      final overrides = await _resolvedOverrides(
        _container(reporter: reporter),
      );
      expect(overrides.learnedRejections, isEmpty);
      expect(overrides.userFor(_geminiKey), {ModelCapability.files: false});
    });
  });

  group('user overrides', () {
    test('are persisted and cleared back to Auto', () async {
      final container = _container(reporter: reporter);
      await _resolvedOverrides(container);
      final notifier = container.read(
        modelCapabilityOverridesProvider.notifier,
      );

      await notifier.setUserOverrides(_geminiKey, {
        ModelCapability.vision: false,
        ModelCapability.audio: true,
      });
      final prefs = await SharedPreferences.getInstance();
      expect(jsonDecode(prefs.getString(_userKey)!), {
        _geminiKey: {'vision': false, 'audio': true},
      });

      await notifier.setUserOverrides(_geminiKey, const {});
      expect(container.read(modelCapabilityOverridesProvider).user, isEmpty);
      expect(jsonDecode(prefs.getString(_userKey)!), isEmpty);
    });
  });

  group('model catalog', () {
    test('fetched Gemini models follow learned and user overrides', () async {
      final gemini = _MockGeminiService();
      when(gemini.getModels).thenAnswer(
        (_) async => const [
          GeminiModel(id: 'gemini-3.8-flash', name: 'Gemini 3.8 Flash'),
        ],
      );
      final openRouter = _MockOpenRouterService();
      when(openRouter.getModelsWithZdrInfo).thenAnswer(
        (_) async => const [
          OpenRouterModel(
            id: 'google/gemini-3.8-flash',
            name: 'Gemini 3.8 Flash',
            capabilities: ['vision', 'text'],
            supportsAudio: true,
            supportsFiles: true,
            supportsTools: true,
          ),
        ],
      );
      final container = _container(
        reporter: reporter,
        overrides: [
          asyncOpenRouterServiceProvider.overrideWith((_) async => openRouter),
          asyncOpenAIServiceProvider.overrideWith(
            (_) async => null as OpenAIService?,
          ),
          asyncGeminiServiceProvider.overrideWith((_) async => gemini),
          asyncCodexServiceProvider.overrideWith(
            (_) async => null as CodexService?,
          ),
          enabledSelfHostedEndpointsProvider.overrideWith((_) => const []),
        ],
      );
      await _resolvedOverrides(container);
      container.listen(modelsNotifierProvider, (_, _) {});
      await container
          .read(modelsNotifierProvider.notifier)
          .fetchModels(forceRefresh: true);

      UnifiedModel direct() => container
          .read(modelsNotifierProvider)
          .models
          .singleWhere((model) => model.uniqueKey == _geminiKey);

      expect(direct().supportsAudio, isTrue);
      expect(direct().supportsFiles, isTrue);
      expect(
        direct().capabilities!.decisionFor(ModelCapability.audio)!.source,
        CapabilitySource.openRouterCatalog,
      );
      expect(
        container
            .read(openRouterCatalogIndexProvider)
            .crossReference(ApiProviderType.google, 'gemini-3.8-flash')
            ?.id,
        'google/gemini-3.8-flash',
      );

      reporter.report(
        const CapabilityRejection(
          modelKey: _geminiKey,
          capability: ModelCapability.audio,
        ),
      );
      await pumpEventQueue();

      expect(direct().supportsAudio, isFalse);
      expect(direct().supportsFiles, isTrue);
      expect(
        direct().capabilities!.decisionFor(ModelCapability.audio)!.source,
        CapabilitySource.learnedRejection,
      );

      await container
          .read(modelCapabilityOverridesProvider.notifier)
          .setUserOverrides(_geminiKey, {ModelCapability.audio: true});

      expect(direct().supportsAudio, isTrue);
      expect(
        direct().capabilities!.decisionFor(ModelCapability.audio)!.source,
        CapabilitySource.userOverride,
      );
    });
  });
}
