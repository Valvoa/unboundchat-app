// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/agent/data/providers/agent_runtime_settings_provider.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_settings.dart';

class _Identity extends LocalDataIdentityNotifier {
  _Identity(this.initial);
  final LocalDataIdentity initial;
  @override
  LocalDataIdentity build() => initial;
  void change(LocalDataIdentity next) => state = next;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('unreadable settings refuse memory and emit a diagnostic', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final container = ProviderContainer(
      overrides: [
        localDataIdentityProvider.overrideWith(
          () => _Identity(const LocalDataIdentity.guest()),
        ),
        localDataSharedPreferencesProvider(
          const LocalDataIdentity.guest(),
        ).overrideWith((ref) async => throw StateError('private-canary')),
      ],
    );
    addTearDown(container.dispose);
    final notifier = container.read(agentRuntimeSettingsProvider.notifier);
    await notifier.waitForLoad();
    final settings = container.read(agentRuntimeSettingsProvider);
    expect(settings.memoryEnabled, isFalse);
    expect(settings.userProfileEnabled, isFalse);
    expect(settings.backgroundLearningEnabled, isFalse);
    expect(
      logs,
      contains(
        allOf(
          contains('agent.runtime_memory_settings_load.degraded'),
          contains('errorCode=async_read_failed'),
          contains('errorRuntimeType=StateError'),
        ),
      ),
    );
    expect(logs.join('\n'), isNot(contains('private-canary')));
  });

  test('late old-account load cannot authorize a new account', () async {
    SharedPreferences.setMockInitialValues({});
    final oldLoad = Completer<SharedPreferences>();
    final newLoad = Completer<SharedPreferences>();
    final oldIdentity = LocalDataIdentity.authenticated('old');
    final newIdentity = LocalDataIdentity.authenticated('new');
    final container = ProviderContainer(
      overrides: [
        localDataIdentityProvider.overrideWith(() => _Identity(oldIdentity)),
        localDataSharedPreferencesProvider(
          oldIdentity,
        ).overrideWith((ref) => oldLoad.future),
        localDataSharedPreferencesProvider(
          newIdentity,
        ).overrideWith((ref) => newLoad.future),
      ],
    );
    addTearDown(container.dispose);
    final subscription = container.listen(
      agentRuntimeSettingsProvider,
      (_, _) {},
    );
    addTearDown(subscription.close);
    final oldDone = container
        .read(agentRuntimeSettingsProvider.notifier)
        .waitForLoad();
    (container.read(localDataIdentityProvider.notifier) as _Identity).change(
      newIdentity,
    );
    await container.pump();
    final prefs = await SharedPreferences.getInstance();
    oldLoad.complete(prefs);
    await oldDone;
    expect(container.read(agentRuntimeSettingsProvider).memoryEnabled, isFalse);
    await prefs.setString(
      localDataPreferenceKey(
        newIdentity,
        AgentRuntimeSettingsNotifier.storageKey,
      ),
      '{"memoryEnabled":false,"userProfileEnabled":false,"backgroundLearningEnabled":false}',
    );
    newLoad.complete(prefs);
    await container.read(agentRuntimeSettingsProvider.notifier).waitForLoad();
    expect(container.read(agentRuntimeSettingsProvider).memoryEnabled, isFalse);
    expect(
      container.read(agentRuntimeSettingsProvider).userProfileEnabled,
      isFalse,
    );
  });

  test('settings persist only inside the active identity', () async {
    SharedPreferences.setMockInitialValues({});
    final account = LocalDataIdentity.authenticated('first');
    final container = ProviderContainer(
      overrides: [
        localDataIdentityProvider.overrideWith(() => _Identity(account)),
      ],
    );
    addTearDown(container.dispose);
    final subscription = container.listen(
      agentRuntimeSettingsProvider,
      (_, _) {},
    );
    addTearDown(subscription.close);
    var notifier = container.read(agentRuntimeSettingsProvider.notifier);
    await notifier.waitForLoad();
    expect(container.read(agentRuntimeSettingsProvider).memoryEnabled, isTrue);
    await notifier.update(const AgentRuntimeSettings(memoryEnabled: false));
    expect(container.read(agentRuntimeSettingsProvider).memoryEnabled, isFalse);

    (container.read(localDataIdentityProvider.notifier) as _Identity).change(
      const LocalDataIdentity.guest(),
    );
    await container.pump();
    notifier = container.read(agentRuntimeSettingsProvider.notifier);
    await notifier.waitForLoad();
    expect(container.read(agentRuntimeSettingsProvider).memoryEnabled, isTrue);

    (container.read(localDataIdentityProvider.notifier) as _Identity).change(
      account,
    );
    await container.pump();
    notifier = container.read(agentRuntimeSettingsProvider.notifier);
    await notifier.waitForLoad();
    expect(container.read(agentRuntimeSettingsProvider).memoryEnabled, isFalse);
  });
}
