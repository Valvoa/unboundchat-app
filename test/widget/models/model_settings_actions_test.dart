// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/database/tables.dart' show MessageRole;
import 'package:unboundchat/services/chat/chat_streaming_service.dart'
    show trimMessagesToLimit;
import 'package:unboundchat/core/widgets/interactive.dart';
import 'package:unboundchat/features/models/data/providers/model_capability_overrides_provider.dart';
import 'package:unboundchat/features/models/data/providers/model_settings_provider.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/models/domain/model_settings.dart';
import 'package:unboundchat/features/models/domain/model_capability.dart';
import 'package:unboundchat/features/models/presentation/widgets/model_settings_sheet.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/api/openai_service.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_request_builder.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/pill_segmented.dart';

import '../../helpers/silent_error_log_capture.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_models.dart';
import '../../helpers/test_data_builders.dart';

class _Prefs extends Mock implements SharedPreferences {}

class _Adapter implements HttpClientAdapter {
  Map<String, dynamic>? body;
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    body = Map<String, dynamic>.from(options.data as Map);
    return ResponseBody.fromString(
      'data: [DONE]\n\n',
      200,
      headers: {
        Headers.contentTypeHeader: ['text/event-stream'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

final _l10n = AppLocalizationsEn();
Finder _action(String label) =>
    find.byWidgetPredicate((w) => w is Interactive && w.semanticLabel == label);
Finder _field(String hint) => find.byWidgetPredicate(
  (w) => w is TextField && w.decoration?.hintText == hint,
);

Future<ProviderContainer> _open(
  WidgetTester tester, {
  UnifiedModel model = testModelGpt4o,
  SharedPreferences? prefs,
  Future<SharedPreferences>? pendingPrefs,
  ModelSettings? initial,
}) async {
  SharedPreferences.setMockInitialValues({
    if (initial != null)
      'model_settings_v1': jsonEncode({model.uniqueKey: initial.toJson()}),
  });
  tester.view.physicalSize = const Size(1600, 6000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final scope = ProviderContainer(
    overrides: [
      if (pendingPrefs != null)
        localDataSharedPreferencesProvider.overrideWith(
          (ref, identity) => pendingPrefs,
        ),
      if (prefs != null)
        localDataSharedPreferencesProvider.overrideWith(
          (ref, identity) async => prefs,
        ),
    ],
  );
  addTearDown(scope.dispose);
  if (pendingPrefs == null) {
    await scope.read(modelSettingsProvider.notifier).waitForResolution();
    await scope
        .read(modelCapabilityOverridesProvider.notifier)
        .waitForResolution();
  }
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: scope,
      child: createTestApp(
        overrides: const [],
        child: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) =>
                      Scaffold(body: ModelSettingsSheet(model: model)),
                ),
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    ),
  );
  // createTestApp has its own scope; obtain the scope actually used by the sheet.
  await tester.tap(find.text('Open'));
  await tester.pumpAndSettle();
  return ProviderScope.containerOf(
    tester.element(find.byType(ModelSettingsSheet)),
  );
}

void main() {
  testWidgets('direct Google hides unsupported thinking effort', (
    tester,
  ) async {
    await _open(
      tester,
      model: const UnifiedModel(
        id: 'gemini-3-flash',
        name: 'Gemini',
        provider: ApiProviderType.google,
        supportsReasoning: true,
      ),
    );
    expect(find.text(_l10n.thinkingEffort), findsNothing);
    expect(find.byType(PillSegmented<String?>), findsNothing);
  });

  for (final resolveBeforeSave in [true, false]) {
    for (final edit in ['unchanged', 'off', 'auto']) {
      testWidgets(
        'delayed capability load preserves unedited overrides: $edit, load before save: $resolveBeforeSave',
        (tester) async {
          final pending = Completer<SharedPreferences>();
          final prefs = _Prefs();
          when(() => prefs.getString(any())).thenAnswer(
            (call) =>
                call.positionalArguments.first ==
                    'model_capability_user_overrides_v1'
                ? jsonEncode({
                    testModelGpt4o.uniqueKey: {
                      'vision': false,
                      'audio': true,
                      'files': false,
                    },
                  })
                : null,
          );
          when(
            () => prefs.setString(any(), any()),
          ).thenAnswer((_) async => true);
          final scope = await _open(tester, pendingPrefs: pending.future);
          expect(
            scope.read(modelCapabilityOverridesProvider.notifier).isResolved,
            isFalse,
          );
          if (edit != 'unchanged') {
            final label = _l10n.modelCapabilityOptionSemantics(
              _l10n.modelCapabilityAudio,
              edit == 'off' ? _l10n.off : _l10n.modelCapabilityAuto,
            );
            await tester.ensureVisible(_action(label));
            await tester.tap(_action(label));
            await tester.pump();
          }
          if (resolveBeforeSave) {
            pending.complete(prefs);
            await tester.pumpAndSettle();
            final visionOff = _action(
              _l10n.modelCapabilityOptionSemantics(
                _l10n.modelCapabilityImages,
                _l10n.off,
              ),
            );
            expect(tester.widget<Interactive>(visionOff).active, isTrue);
          }
          await tester.ensureVisible(_action(_l10n.saveSettings));
          await tester.tap(_action(_l10n.saveSettings));
          if (!resolveBeforeSave) {
            await tester.pump();
            expect(find.byType(ModelSettingsSheet), findsOneWidget);
            pending.complete(prefs);
          }
          await tester.pumpAndSettle();
          expect(find.byType(ModelSettingsSheet), findsNothing);
          final expected = {
            ModelCapability.vision: false,
            ModelCapability.files: false,
            if (edit != 'auto') ModelCapability.audio: edit == 'unchanged',
          };
          expect(
            scope
                .read(modelCapabilityOverridesProvider)
                .userFor(testModelGpt4o.uniqueKey),
            expected,
          );
          final encoded =
              verify(
                    () => prefs.setString(
                      'model_capability_user_overrides_v1',
                      captureAny(),
                    ),
                  ).captured.single
                  as String;
          expect(jsonDecode(encoded), {
            testModelGpt4o.uniqueKey: {
              for (final entry in expected.entries) entry.key.key: entry.value,
            },
          });
        },
      );
    }
  }

  for (final operation in ['save', 'reset']) {
    for (final key in [
      'model_settings_v1',
      'model_capability_user_overrides_v1',
    ]) {
      testWidgets('$operation rejected $key keeps form open with feedback', (
        tester,
      ) async {
        final prefs = _Prefs();
        when(() => prefs.getString(any())).thenAnswer(
          (call) => call.positionalArguments.first == 'model_settings_v1'
              ? jsonEncode({
                  testModelGpt4o.uniqueKey: const ModelSettings(
                    temperature: .4,
                  ).toJson(),
                })
              : null,
        );
        when(
          () => prefs.setString(any(), any()),
        ).thenAnswer((call) async => call.positionalArguments.first != key);
        final scope = await _open(tester, prefs: prefs);
        final logs = SilentErrorLogCapture()..install();
        addTearDown(logs.clear);
        final label = operation == 'save' ? _l10n.saveSettings : _l10n.reset;
        await tester.ensureVisible(_action(label));
        await tester.tap(_action(label));
        await tester.pumpAndSettle();
        expect(find.byType(ModelSettingsSheet), findsOneWidget);
        expect(
          find.text(_l10n.failedToSave(_l10n.unknownError)),
          findsOneWidget,
        );
        expect(
          logs.lines,
          contains(
            allOf(
              contains('errorRuntimeType=StateError'),
              contains('errorCode='),
            ),
          ),
        );
        if (key == 'model_settings_v1') {
          expect(
            scope
                .read(modelSettingsProvider.notifier)
                .getSettings(testModelGpt4o.uniqueKey)
                .temperature,
            .4,
          );
        }
      });
    }
  }

  testWidgets('save waits for durability before closing and publishing', (
    tester,
  ) async {
    final prefs = _Prefs();
    final write = Completer<bool>();
    when(() => prefs.getString(any())).thenReturn(null);
    when(() => prefs.setString(any(), any())).thenAnswer(
      (call) => call.positionalArguments.first == 'model_settings_v1'
          ? write.future
          : Future.value(true),
    );
    final scope = await _open(tester, prefs: prefs);
    await tester.enterText(_field(_l10n.defaultNoLimit), '123');
    await tester.ensureVisible(_action(_l10n.saveSettings));
    await tester.tap(_action(_l10n.saveSettings));
    await tester.pump();
    expect(find.byType(ModelSettingsSheet), findsOneWidget);
    expect(
      scope
          .read(modelSettingsProvider.notifier)
          .getSettings(testModelGpt4o.uniqueKey)
          .maxTokens,
      isNull,
    );
    write.complete(true);
    await tester.pumpAndSettle();
    expect(find.byType(ModelSettingsSheet), findsNothing);
    expect(
      scope
          .read(modelSettingsProvider.notifier)
          .getSettings(testModelGpt4o.uniqueKey)
          .maxTokens,
      123,
    );
  });

  for (final context in ['reset', 'blank', '0']) {
    testWidgets('$context context saves the documented limit', (tester) async {
      final scope = await _open(
        tester,
        initial: const ModelSettings(contextMessageLimit: 7),
      );
      if (context == 'reset') {
        await tester.tap(_action(_l10n.reset));
        await tester.pumpAndSettle();
        expect(tester.widget<TextField>(_field('50')).controller!.text, '50');
      } else {
        await tester.enterText(_field('50'), context == 'blank' ? '' : context);
      }
      await tester.ensureVisible(_action(_l10n.saveSettings));
      await tester.tap(_action(_l10n.saveSettings));
      await tester.pumpAndSettle();
      expect(
        scope
            .read(modelSettingsProvider.notifier)
            .getSettings(testModelGpt4o.uniqueKey)
            .contextMessageLimit,
        context == '0' ? 0 : 50,
      );
      final limit = scope
          .read(modelSettingsProvider.notifier)
          .getSettings(testModelGpt4o.uniqueKey)
          .contextMessageLimit;
      final history = [
        for (var i = 0; i < 60; i++)
          buildTestMessage(
            id: i,
            role: i == 10 ? MessageRole.tool : MessageRole.user,
          ),
      ];
      final trimmed = trimMessagesToLimit(history, limit);
      // The first message inside the 50-entry boundary is an orphan tool
      // result. The real request trimmer must remove it, preserving the chain.
      expect(trimmed.length, context == '0' ? 60 : 49);
      expect(trimmed.first.id, context == '0' ? 0 : 11);
    });
  }

  for (final entry in [
    ('0.0 - 1.0', '2'),
    ('-2.0 - 2.0', '9'),
    ('0.0 - 1.0', '.'),
    ('max', '0'),
  ]) {
    testWidgets(
      'invalid ${entry.$1} ${entry.$2} stays unsaved with field error',
      (tester) async {
        final scope = await _open(
          tester,
          initial: const ModelSettings(topP: .8),
        );
        final logs = SilentErrorLogCapture()..install();
        addTearDown(logs.clear);
        final field = entry.$1 == 'max'
            ? _field(_l10n.defaultNoLimit)
            : _field(entry.$1).first;
        await tester.ensureVisible(field);
        await tester.enterText(field, entry.$2);
        await tester.ensureVisible(_action(_l10n.saveSettings));
        await tester.tap(_action(_l10n.saveSettings));
        await tester.pumpAndSettle();
        expect(find.byType(ModelSettingsSheet), findsOneWidget);
        expect(find.text(_l10n.uiBlockInvalidNumber), findsOneWidget);
        expect(
          scope
              .read(modelSettingsProvider.notifier)
              .getSettings(testModelGpt4o.uniqueKey),
          const ModelSettings(topP: .8),
        );
        expect(logs.lines, contains(contains('phase=validation')));
      },
    );
  }

  testWidgets(
    'documented zero sampling and signed penalty/seed values remain valid',
    (tester) async {
      const settings = ModelSettings(
        maxTokens: 1,
        topP: 0,
        topK: 0,
        minP: 1,
        topA: 0,
        frequencyPenalty: -2,
        presencePenalty: 2,
        repetitionPenalty: 0,
        seed: -123,
      );
      final scope = await _open(tester, initial: settings);
      await tester.ensureVisible(_action(_l10n.saveSettings));
      await tester.tap(_action(_l10n.saveSettings));
      await tester.pumpAndSettle();
      expect(find.byType(ModelSettingsSheet), findsNothing);
      expect(
        scope
            .read(modelSettingsProvider.notifier)
            .getSettings(testModelGpt4o.uniqueKey),
        settings,
      );
    },
  );

  for (final provider in [ApiProviderType.openRouter, ApiProviderType.openAi]) {
    testWidgets('${provider.name} Off and Default reach request construction', (
      tester,
    ) async {
      final model = UnifiedModel(
        id: 'gpt-5.2',
        name: 'GPT',
        provider: provider,
        supportsReasoning: true,
      );
      final scope = await _open(tester, model: model);
      final effort = tester.widget<PillSegmented<String?>>(
        find.byType(PillSegmented<String?>),
      );
      expect(
        effort.segments.singleWhere((s) => s.label == _l10n.defaultLabel).value,
        isNull,
      );
      final off = effort.segments.singleWhere((s) => s.label == _l10n.off);
      expect(off.value, 'none');
      effort.onChanged(off.value);
      await tester.pump();
      await tester.ensureVisible(_action(_l10n.saveSettings));
      await tester.tap(_action(_l10n.saveSettings));
      await tester.pumpAndSettle();
      final saved = scope
          .read(modelSettingsProvider.notifier)
          .getSettings(model.uniqueKey);
      expect(saved.reasoningEffort, 'none');
      if (provider == ApiProviderType.openRouter) {
        expect(
          buildStreamRequest(
            modelId: model.id,
            messages: const [],
            reasoningEffort: saved.reasoningEffort,
          )['reasoning'],
          {'effort': 'none'},
        );
        expect(
          buildStreamRequest(modelId: model.id, messages: const []),
          isNot(contains('reasoning')),
        );
      } else {
        final adapter = _Adapter();
        final service = OpenAIService(
          apiKey: 'test-key',
          dio: Dio()..httpClientAdapter = adapter,
        );
        await tester.runAsync(
          () => service
              .streamMessage(
                modelId: model.id,
                messages: const [],
                reasoningEffort: saved.reasoningEffort,
              )
              .drain<void>(),
        );
        expect(adapter.body!['reasoning_effort'], 'none');
        await tester.runAsync(
          () => service
              .streamMessage(modelId: model.id, messages: const [])
              .drain<void>(),
        );
        expect(adapter.body!, isNot(contains('reasoning_effort')));
      }
    });
  }
}
