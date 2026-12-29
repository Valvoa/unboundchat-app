// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/models/data/providers/model_capability_overrides_provider.dart';
import 'package:unboundchat/features/models/data/providers/model_settings_provider.dart';
import 'package:unboundchat/features/models/domain/model_capability.dart';
import 'package:unboundchat/features/models/domain/model_settings.dart';
import 'package:unboundchat/services/models/capability_error_classifier.dart';

import '../../../helpers/silent_error_log_capture.dart';

class _Prefs extends Mock implements SharedPreferences {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Prefs prefs;
  late ProviderContainer scope;
  late SilentErrorLogCapture logs;
  setUp(() async {
    prefs = _Prefs();
    when(() => prefs.getString(any())).thenReturn(null);
    when(() => prefs.setString(any(), any())).thenAnswer((_) async => true);
    scope = ProviderContainer(
      overrides: [
        localDataSharedPreferencesProvider.overrideWith(
          (ref, identity) async => prefs,
        ),
      ],
    );
    logs = SilentErrorLogCapture()..install();
    await scope.read(modelSettingsProvider.notifier).waitForResolution();
    await scope
        .read(modelCapabilityOverridesProvider.notifier)
        .waitForResolution();
  });
  tearDown(() {
    scope.dispose();
    logs.clear();
  });

  test(
    'rejected model save leaves state and callback untouched then retries',
    () async {
      final notifier = scope.read(modelSettingsProvider.notifier);
      var changes = 0;
      notifier.onSettingsChanged = () => changes++;
      when(
        () => prefs.setString('model_settings_v1', any()),
      ).thenAnswer((_) async => false);
      await expectLater(
        notifier.updateSettings(
          'openAi:gpt',
          const ModelSettings(maxTokens: 12),
        ),
        throwsStateError,
      );
      expect(notifier.getSettings('openAi:gpt').maxTokens, isNull);
      expect(changes, 0);
      expect(
        logs.lines,
        contains(
          allOf(
            contains('event=model.agent_preferences.failed'),
            contains('step=model_save'),
            contains('errorCode=unknown_storage'),
          ),
        ),
      );
      when(
        () => prefs.setString('model_settings_v1', any()),
      ).thenAnswer((_) async => true);
      await notifier.updateSettings(
        'openAi:gpt',
        const ModelSettings(maxTokens: 12),
      );
      expect(notifier.getSettings('openAi:gpt').maxTokens, 12);
      expect(changes, 1);
    },
  );

  test(
    'save, reset and agent edits serialize snapshots and sync callbacks',
    () async {
      final notifier = scope.read(modelSettingsProvider.notifier);
      final pending = Completer<bool>();
      var writes = 0;
      when(() => prefs.setString('model_settings_v1', any())).thenAnswer((_) {
        writes++;
        return writes == 1 ? pending.future : Future.value(true);
      });
      var changes = 0;
      notifier.onSettingsChanged = () => changes++;
      final save = notifier.updateSettings(
        'openAi:gpt',
        const ModelSettings(maxTokens: 12),
      );
      final reset = notifier.resetToDefaults('openAi:gpt');
      final agent = notifier.updateAgentPreferences(
        'agent',
        toggleFavorite: true,
      );
      await pumpEventQueue();
      expect(writes, 1);
      expect(changes, 0);
      expect(scope.read(modelSettingsProvider), isEmpty);
      pending.complete(true);
      await Future.wait([save, reset, agent]);
      expect(writes, 3);
      expect(changes, 3);
      expect(
        notifier.getSettings('openAi:gpt'),
        ModelSettings.defaultsForModel('gpt'),
      );
      expect(notifier.agentPreferences.favorites, {'agent'});
    },
  );

  test(
    'capability write rejects without publication and diagnoses failure',
    () async {
      final notifier = scope.read(modelCapabilityOverridesProvider.notifier);
      when(
        () => prefs.setString('model_capability_user_overrides_v1', any()),
      ).thenAnswer((_) async => false);
      await expectLater(
        notifier.setUserOverrides('google:gemini', {
          ModelCapability.vision: false,
        }),
        throwsStateError,
      );
      expect(scope.read(modelCapabilityOverridesProvider).user, isEmpty);
      expect(
        logs.lines,
        contains(
          allOf(
            contains('event=model.capability_overrides_save.degraded'),
            contains('errorRuntimeType=StateError'),
            contains('errorCode=unknown_storage'),
          ),
        ),
      );
    },
  );

  test(
    'user and learned writes serialize without overwriting each other',
    () async {
      final notifier = scope.read(modelCapabilityOverridesProvider.notifier);
      final pending = Completer<bool>();
      final stored = <String, String>{};
      when(() => prefs.setString(any(), any())).thenAnswer((call) async {
        final key = call.positionalArguments[0] as String;
        final value = call.positionalArguments[1] as String;
        if (stored.isEmpty) {
          stored[key] = value;
          return pending.future;
        }
        stored[key] = value;
        return true;
      });
      final first = notifier.setUserOverrides('google:a', {
        ModelCapability.vision: false,
      });
      final second = notifier.setUserOverrides('google:b', {
        ModelCapability.files: true,
      });
      final learned = notifier.learnRejection(
        const CapabilityRejection(
          modelKey: 'google:a',
          capability: ModelCapability.audio,
        ),
      );
      await pumpEventQueue();
      expect(stored.length, 1);
      expect(scope.read(modelCapabilityOverridesProvider).user, isEmpty);
      pending.complete(true);
      await Future.wait([first, second, learned]);
      expect(jsonDecode(stored['model_capability_user_overrides_v1']!), {
        'google:a': {'vision': false},
        'google:b': {'files': true},
      });
      expect(
        scope
            .read(modelCapabilityOverridesProvider)
            .isRejected('google:a', ModelCapability.audio),
        isTrue,
      );
    },
  );

  for (final store in ['settings', 'capabilities']) {
    test(
      '$store late completion cannot publish into another partition',
      () async {
        final pending = Completer<bool>();
        when(
          () => prefs.setString(any(), any()),
        ).thenAnswer((_) => pending.future);
        final write = store == 'settings'
            ? scope
                  .read(modelSettingsProvider.notifier)
                  .updateSettings(
                    'openAi:gpt',
                    const ModelSettings(maxTokens: 12),
                  )
            : scope
                  .read(modelCapabilityOverridesProvider.notifier)
                  .setUserOverrides('google:a', {
                    ModelCapability.vision: false,
                  });
        final failure = expectLater(write, throwsStateError);
        await pumpEventQueue();
        scope
            .read(localDataIdentityProvider.notifier)
            .setForTesting(LocalDataIdentity.authenticated('next'));
        await scope.read(modelSettingsProvider.notifier).waitForResolution();
        await scope
            .read(modelCapabilityOverridesProvider.notifier)
            .waitForResolution();
        pending.complete(true);
        await failure;
        expect(scope.read(modelSettingsProvider), isEmpty);
        expect(scope.read(modelCapabilityOverridesProvider).user, isEmpty);
      },
    );
  }
}
