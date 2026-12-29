// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/models/data/providers/model_settings_provider.dart';
import 'package:unboundchat/features/models/domain/model_settings.dart';

import '../../../helpers/silent_error_log_capture.dart';

class _Preferences extends Mock implements SharedPreferences {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  const model = 'openrouter:codestral';
  const custom = ModelSettings(temperature: 0.9, maxTokens: 123);

  test('reset persists an explicit model-specific default record', () async {
    final scope = ProviderContainer();
    addTearDown(scope.dispose);
    var settings = scope.read(modelSettingsProvider.notifier);
    await settings.updateSettings(model, custom);
    var changes = 0;
    settings.onSettingsChanged = () => changes++;
    final logs = SilentErrorLogCapture()..install();
    addTearDown(logs.clear);

    await settings.resetToDefaults(model);
    final defaults = ModelSettings.defaultsForModel('codestral');
    expect(settings.getSettings(model), defaults);
    expect(settings.hasCustomSettings(model), isFalse);
    expect(settings.exportAllSettings()[model], defaults.toJson());
    expect(changes, 1);
    final stored = jsonDecode(
      (await SharedPreferences.getInstance()).getString('model_settings_v1')!,
    );
    expect(stored[model], defaults.toJson());
    expect(
      logs.lines,
      contains(allOf(contains('step=model_reset'), contains('.started'))),
    );
    expect(
      logs.lines,
      contains(allOf(contains('step=model_reset'), contains('.ok'))),
    );

    scope.invalidate(modelSettingsProvider);
    settings = scope.read(modelSettingsProvider.notifier);
    await settings.waitForResolution();
    expect(settings.hasCustomSettings(model), isFalse);
    expect(settings.exportAllSettings()[model], defaults.toJson());
    await settings.updateSettings(model, custom);
    expect(settings.hasCustomSettings(model), isTrue);
    expect(settings.exportAllSettings()[model], custom.toJson());
  });

  test(
    'imported default records clear overrides and retain other edits',
    () async {
      final scope = ProviderContainer();
      addTearDown(scope.dispose);
      final settings = scope.read(modelSettingsProvider.notifier);
      await settings.updateSettings(model, custom);
      await settings.updateSettings('openrouter:other', custom);
      await settings.updateAgentPreferences('local', name: 'Local');
      await settings.importAllSettings({
        model: ModelSettings.defaultsForModel('codestral').toJson(),
        'agentPrefs': {
          'v': 1,
          'entries': {
            'remote': {'favorite': true, 'updatedAt': 1},
          },
        },
      });
      expect(
        settings.getSettings(model),
        ModelSettings.defaultsForModel('codestral'),
      );
      expect(settings.hasCustomSettings(model), isFalse);
      expect(settings.getSettings('openrouter:other'), custom);
      expect(settings.agentPreferences.name('local'), 'Local');
      expect(settings.agentPreferences.favorites, {'remote'});
    },
  );

  test(
    'rejected reset writes are diagnosed and do not signal a change',
    () async {
      final prefs = _Preferences();
      when(() => prefs.getString(any())).thenReturn(null);
      when(() => prefs.setString(any(), any())).thenAnswer((_) async => true);
      final scope = ProviderContainer(
        overrides: [
          localDataSharedPreferencesProvider.overrideWith(
            (ref, identity) async => prefs,
          ),
        ],
      );
      addTearDown(scope.dispose);
      final settings = scope.read(modelSettingsProvider.notifier);
      await settings.updateSettings(model, custom);
      var changes = 0;
      settings.onSettingsChanged = () => changes++;
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);
      when(() => prefs.setString(any(), any())).thenAnswer((_) async => false);

      await expectLater(settings.resetToDefaults(model), throwsStateError);
      expect(changes, 0);
      expect(settings.getSettings(model), custom);
      expect(
        logs.lines,
        contains(
          allOf(
            contains('event=model.agent_preferences.failed'),
            contains('step=model_reset'),
            contains('errorCode=unknown_storage'),
            contains('errorRuntimeType=StateError'),
          ),
        ),
      );
    },
  );
}
