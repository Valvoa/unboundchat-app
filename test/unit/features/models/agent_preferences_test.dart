// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/utils/log_ref.dart';
import 'package:unboundchat/features/models/data/providers/model_settings_provider.dart';
import 'package:unboundchat/features/models/data/providers/recent_agents_provider.dart';
import 'package:unboundchat/features/models/domain/agent_preferences.dart';
import 'package:unboundchat/features/models/presentation/providers/picker_agent_prefs.dart';
import '../../../helpers/silent_error_log_capture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test(
    'encrypted and legacy gateway IDs log as matching opaque refs',
    () async {
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final settings = container.read(modelSettingsProvider.notifier);
      final recents = container.read(recentAgentsProvider.notifier);
      await settings.waitForResolution();
      await recents.waitForLoad();

      for (final id in [
        'gw-byoc-123e4567-e89b-12d3-a456-426614174000',
        'gw-byoc-${'ab' * 16}',
        '123e4567-e89b-12d3-a456-426614174000',
        '11111111-1111-4111-8111-111111111111',
        '{11111111-1111-4111-8111-111111111111}',
        '01ARZ3NDEKTSV4RRFFQ69G5FAV',
        'gw-a',
        'gw-_',
        'gw-agent.prod',
        'gw-${'a' * 117}',
      ]) {
        logs.lines.clear();
        await settings.updateAgentPreferences(id, name: 'private-canary');
        await settings.updateAgentPreferences(id, toggleFavorite: true);
        await recordRecentAgent(recents, id);
        await recordRecentAgent(recents, id, isCurrent: () => false);

        final expectedRef = logRefDigest(id, salt: 'unboundchat-log-ref:v1:');
        expect(expectedRef, matches(RegExp(r'^[0-9a-f]{10}$')));
        final gatewayLines = logs.lines
            .where((line) => line.contains('gatewayId='))
            .toList();
        expect(gatewayLines, hasLength(8));
        expect(gatewayLines, everyElement(contains('gatewayId=$expectedRef')));
        expect(
          gatewayLines,
          contains(contains('event=model.agent_preferences.failed')),
        );
        expect(logs.lines.join(), isNot(contains('malformed')));
        expect(logs.lines.join(), isNot(contains(id)));
        expect(logs.lines.join(), isNot(contains('private-canary')));
      }
    },
  );

  test(
    'favorites and names persist and use the model-settings sync callback',
    () async {
      final device = ProviderContainer();
      addTearDown(device.dispose);
      var settings = device.read(modelSettingsProvider.notifier);
      var changes = 0;
      settings.onSettingsChanged = () => changes++;
      await device
          .read(pickerFavoriteAgentsProvider.notifier)
          .toggle('gateway');
      await settings.updateAgentPreferences('gateway', name: 'private-canary');
      expect(changes, 2);
      device.invalidate(modelSettingsProvider);
      settings = device.read(modelSettingsProvider.notifier);
      await settings.waitForResolution();
      expect(device.read(pickerFavoriteAgentsProvider), {'gateway'});
      final payload = device
          .read(modelSettingsProvider.notifier)
          .exportAllSettings();
      expect(payload['agentPrefs']['v'], 1);
      final second = ProviderContainer(
        overrides: [localDataIdentityProvider.overrideWith(() => _Account())],
      );
      addTearDown(second.dispose);
      final remote = second.read(modelSettingsProvider.notifier);
      await remote.importAllSettings(payload);
      expect(second.read(pickerFavoriteAgentsProvider), {'gateway'});
      expect(remote.agentPreferences.name('gateway'), 'private-canary');
      await remote.updateAgentPreferences('gateway', name: '');
      await remote.updateAgentPreferences('gateway', toggleFavorite: true);
      await settings.importAllSettings(remote.exportAllSettings());
      expect(settings.agentPreferences.name('gateway'), isNull);
      expect(device.read(pickerFavoriteAgentsProvider), isEmpty);
      final persisted = jsonDecode(
        (await SharedPreferences.getInstance()).getString('model_settings_v1')!,
      );
      expect(persisted['agentPrefs']['entries']['gateway']['name'], '');
      await settings.importAllSettings(payload);
      expect(
        settings.agentPreferences.name('gateway'),
        isNull,
        reason: 'A stale pull must not resurrect the old label or star',
      );
    },
  );

  test('entry merge preserves missing gateways and future fields', () {
    const local = AgentPreferences({
      'v': 1,
      'future': true,
      'entries': {
        'home': {'name': 'Local', 'updatedAt': 2},
        'work': {'favorite': true, 'updatedAt': 1},
      },
    });
    final merged = local.merge(
      const AgentPreferences({
        'v': 1,
        'entries': {
          'home': {'name': '', 'updatedAt': 3, 'futureEntry': true},
        },
      }),
    );
    expect(merged.name('home'), isNull);
    expect(merged.favorites, {'work'});
    expect(merged.json['future'], true);
    expect(
      merged.update('home', favorite: true).entries['home']['futureEntry'],
      true,
    );
    expect(merged.merge(const AgentPreferences()).json, merged.json);
  });

  test('load holds mutations until persisted settings are available', () async {
    final load = Completer<SharedPreferences>();
    final container = ProviderContainer(
      overrides: [
        localDataSharedPreferencesProvider.overrideWith(
          (ref, identity) => load.future,
        ),
      ],
    );
    addTearDown(container.dispose);
    final settings = container.read(modelSettingsProvider.notifier);
    final save = settings.updateAgentPreferences('home', name: 'Saved');
    await Future<void>.delayed(Duration.zero);
    expect(settings.isResolved, false);
    load.complete(await SharedPreferences.getInstance());
    await save;
    expect(settings.agentPreferences.name('home'), 'Saved');
  });

  test('rename read failure logs code/type and never the name', () async {
    final logs = SilentErrorLogCapture()..install();
    addTearDown(logs.clear);
    final container = ProviderContainer(
      overrides: [
        localDataSharedPreferencesProvider.overrideWith((ref, identity) async {
          throw StateError('private-canary');
        }),
      ],
    );
    addTearDown(container.dispose);
    await expectLater(
      container
          .read(modelSettingsProvider.notifier)
          .updateAgentPreferences('home', name: 'private-canary'),
      throwsStateError,
    );
    expect(
      logs.lines,
      contains(
        allOf(
          contains('event=model.agent_preferences.failed'),
          contains('step=rename'),
          contains('errorRuntimeType=StateError'),
          contains('errorCode=unknown_storage'),
        ),
      ),
    );
    expect(logs.lines.join(), isNot(contains('private-canary')));
  });

  test(
    'rejected storage writes log failure and preserve the saved label',
    () async {
      final prefs = _Preferences();
      when(() => prefs.getString(any())).thenReturn(null);
      when(() => prefs.setString(any(), any())).thenAnswer((_) async => false);
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);
      final scope = ProviderContainer(
        overrides: [
          localDataSharedPreferencesProvider.overrideWith(
            (ref, identity) async => prefs,
          ),
        ],
      );
      addTearDown(scope.dispose);
      final settings = scope.read(modelSettingsProvider.notifier);
      await expectLater(
        settings.updateAgentPreferences('home', name: 'private-canary'),
        throwsStateError,
      );
      expect(settings.agentPreferences.name('home'), isNull);
      expect(
        logs.lines,
        contains(
          allOf(
            contains('event=model.agent_preferences.failed'),
            contains('step=rename'),
            contains('errorCode=unknown_storage'),
            contains('errorRuntimeType=StateError'),
          ),
        ),
      );
      expect(logs.lines.join(), isNot(contains('private-canary')));
      when(() => prefs.setString(any(), any())).thenAnswer((_) async => true);
      await settings.updateAgentPreferences('home', name: 'Retry');
      expect(settings.agentPreferences.name('home'), 'Retry');
    },
  );

  testWidgets('recent timeout stays unknown and never claims a failed send', (
    tester,
  ) async {
    final load = Completer<SharedPreferences>();
    final logs = SilentErrorLogCapture()..install();
    addTearDown(logs.clear);
    final scope = ProviderContainer(
      overrides: [
        localDataSharedPreferencesProvider.overrideWith(
          (ref, identity) => load.future,
        ),
      ],
    );
    addTearDown(scope.dispose);
    final recents = scope.read(recentAgentsProvider.notifier);
    final recording = recordRecentAgent(recents, 'home');
    await tester.pump(
      InteractionBudgets.storage + const Duration(milliseconds: 1),
    );
    await recording;
    expect(
      logs.lines.join(),
      contains('event=model.agent_preferences.timed_out'),
    );
    expect(
      logs.lines.join(),
      isNot(contains('event=model.agent_preferences.failed')),
    );
    load.complete(await SharedPreferences.getInstance());
    await tester.pump();
    await recents.waitForLoad();
  });

  test(
    'retired send owner cannot record recents or turn a saved send into failure',
    () async {
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);
      final scope = ProviderContainer();
      addTearDown(scope.dispose);
      final recents = scope.read(recentAgentsProvider.notifier);
      await recordRecentAgent(recents, 'home', isCurrent: () => false);
      expect(scope.read(pickerRecentAgentsProvider), isEmpty);
      expect(
        logs.lines,
        contains(
          allOf(
            contains('event=model.agent_preferences.failed'),
            contains('step=recent'),
            contains('errorCode=unknown_storage'),
          ),
        ),
      );
    },
  );

  test(
    'agent MRU shares the model cap, ordering and persisted reload',
    () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final recents = container.read(recentAgentsProvider.notifier);
      for (var i = 0; i < 7; i++) {
        await recordRecentAgent(recents, '$i');
      }
      await recordRecentAgent(recents, '3');
      expect(container.read(pickerRecentAgentsProvider), [
        '3',
        '6',
        '5',
        '4',
        '2',
      ]);
      container.invalidate(recentAgentsProvider);
      await container.read(recentAgentsProvider.notifier).waitForLoad();
      expect(container.read(pickerRecentAgentsProvider), [
        '3',
        '6',
        '5',
        '4',
        '2',
      ]);
    },
  );

  test(
    'recent persistence failures are diagnosed without failing a queued send',
    () async {
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);
      final container = ProviderContainer(
        overrides: [
          localDataSharedPreferencesProvider.overrideWith((
            ref,
            identity,
          ) async {
            throw StateError('private-canary');
          }),
        ],
      );
      addTearDown(container.dispose);
      await recordRecentAgent(
        container.read(recentAgentsProvider.notifier),
        'home',
      );
      expect(
        logs.lines,
        contains(
          allOf(
            contains('event=model.agent_preferences.failed'),
            contains('step=recent'),
            contains('errorCode=unknown_storage'),
            contains('errorRuntimeType=StateError'),
          ),
        ),
      );
      expect(logs.lines.join(), isNot(contains('private-canary')));
    },
  );
}

class _Account extends LocalDataIdentityNotifier {
  @override
  LocalDataIdentity build() => LocalDataIdentity.authenticated('second-device');
}

class _Preferences extends Mock implements SharedPreferences {}
