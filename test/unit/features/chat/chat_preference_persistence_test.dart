// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/chat/data/models/model_preset.dart';
import 'package:unboundchat/features/chat/data/providers/model_presets_provider.dart';
import 'package:unboundchat/features/chat/data/providers/web_search_settings_provider.dart';
import 'package:unboundchat/features/chat/domain/web_search_settings.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final account = LocalDataIdentity.authenticated('private-canary-account');
  final original = ModelPreset(
    id: 'preset',
    name: 'private-canary-preset',
    createdAt: DateTime.utc(2026),
  );
  const savedSettings = WebSearchSettings(maxResults: 3);
  final stamp = DateTime.utc(2026, 1, 1).toIso8601String();
  String key(String logical) => localDataPreferenceKey(account, logical);
  late _Preferences prefs;
  late ProviderContainer container;
  late List<String> logs;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    prefs = _Preferences({
      key('model_presets'): ModelPreset.encodeList([original]),
      key('web_search_settings_v1'): jsonEncode(savedSettings.toJson()),
      key('web_search_settings_last_synced_at'): stamp,
      'model_presets': 'guest-value',
      'web_search_settings_v1': 'guest-value',
    });
    container = ProviderContainer(
      overrides: [
        localDataIdentityProvider.overrideWith(() => _Identity(account)),
        localDataSharedPreferencesProvider(
          account,
        ).overrideWithValue(Future.value(prefs)),
      ],
    );
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(() {
    container.dispose();
    AppLogger.instance.clearSessionSink();
  });
  Future<void> load() async {
    container.read(modelPresetsProvider);
    container.read(webSearchSettingsProvider);
    await Future<void>.delayed(Duration.zero);
  }

  void expectFailure() {
    expect(
      logs,
      contains(
        allOf(
          contains('event=sync.preference_edit.failed'),
          contains('errorCode=sync_preference_failed'),
          contains('errorRuntimeType='),
        ),
      ),
    );
    expect(logs.join('\n'), isNot(contains('private-canary')));
  }

  for (final operation in ['add', 'update', 'delete']) {
    test(
      'preset $operation refuses false acknowledgement and preserves state',
      () async {
        await load();
        prefs.refuse = key('model_presets');
        final notifier = container.read(modelPresetsProvider.notifier);
        final saving = switch (operation) {
          'add' => notifier.addPreset(name: 'private-canary-new'),
          'update' => notifier.updatePreset(
            original.copyWith(name: 'private-canary-edit'),
          ),
          _ => notifier.deletePreset(original.id),
        };
        await expectLater(saving, throwsStateError);
        expect(container.read(modelPresetsProvider).single.name, original.name);
        expect(
          ModelPreset.decodeList(
            prefs.values[key('model_presets')]!,
          ).single.name,
          original.name,
        );
        expect(prefs.values['model_presets'], 'guest-value');
        expectFailure();
      },
    );
  }

  test(
    'preset mutations await hydration and serialize acknowledged state',
    () async {
      final notifier = container.read(modelPresetsProvider.notifier);
      await Future.wait([
        notifier.addPreset(name: 'first'),
        notifier.addPreset(name: 'second'),
      ]);
      expect(container.read(modelPresetsProvider).map((p) => p.name), [
        original.name,
        'first',
        'second',
      ]);
      expect(
        ModelPreset.decodeList(
          prefs.values[key('model_presets')]!,
        ).map((p) => p.name),
        [original.name, 'first', 'second'],
      );
    },
  );

  test(
    'pending preset write does not publish an unacknowledged choice',
    () async {
      await load();
      prefs.gate = Completer<bool>();
      final saving = container
          .read(modelPresetsProvider.notifier)
          .deletePreset(original.id);
      await Future<void>.delayed(Duration.zero);
      expect(container.read(modelPresetsProvider), hasLength(1));
      prefs.gate!.complete(true);
      await saving;
      expect(container.read(modelPresetsProvider), isEmpty);
    },
  );

  for (final operation in [
    'settings',
    'max',
    'context',
    'images',
    'citations',
    'engine',
    'reset',
    'import',
  ]) {
    test(
      'web search $operation refuses false acknowledgement without sync',
      () async {
        await load();
        prefs.refuse = key('web_search_settings_v1');
        var callbacks = 0;
        final notifier = container.read(webSearchSettingsProvider.notifier)
          ..onSettingsChanged = () => callbacks++;
        final saving = switch (operation) {
          'settings' => notifier.updateSettings(
            const WebSearchSettings(maxResults: 9),
          ),
          'max' => notifier.updateMaxResults(9),
          'context' => notifier.updateSearchContextSize('high'),
          'images' => notifier.updateShowSearchImages(false),
          'citations' => notifier.updateShowCitations(true),
          'engine' => notifier.updateEngineOverride('exa'),
          'reset' => notifier.resetToDefaults(),
          _ => notifier.importFromJson(
            const WebSearchSettings(maxResults: 9).toJson(),
          ),
        };
        await expectLater(saving, throwsStateError);
        expect(container.read(webSearchSettingsProvider), savedSettings);
        expect(await notifier.getLastSyncedAt(), DateTime.parse(stamp));
        expect(prefs.values['web_search_settings_v1'], 'guest-value');
        expect(callbacks, 0);
        expectFailure();
      },
    );
  }

  test(
    'failed timestamp write reports failure and does not invoke sync',
    () async {
      await load();
      prefs.refuse = key('web_search_settings_last_synced_at');
      var callbacks = 0;
      final notifier = container.read(webSearchSettingsProvider.notifier)
        ..onSettingsChanged = () => callbacks++;
      await expectLater(notifier.updateMaxResults(9), throwsStateError);
      // The settings write succeeded; keep its acknowledged value visible.
      expect(container.read(webSearchSettingsProvider).maxResults, 9);
      expect(await notifier.getLastSyncedAt(), DateTime.parse(stamp));
      expect(callbacks, 0);
      expectFailure();
      logs.clear();
      await expectLater(
        notifier.setLastSyncedAt(DateTime.utc(2027)),
        throwsStateError,
      );
      expect(await notifier.getLastSyncedAt(), DateTime.parse(stamp));
      expectFailure();
    },
  );

  test(
    'queued search updates retain independent settings and notify after persistence',
    () async {
      final notifier = container.read(webSearchSettingsProvider.notifier);
      var callbacks = 0;
      notifier.onSettingsChanged = () {
        callbacks++;
        expect(
          jsonDecode(
            prefs.values[key('web_search_settings_v1')]!,
          )['maxResults'],
          9,
        );
        expect(
          prefs.values[key('web_search_settings_last_synced_at')],
          isNot(stamp),
        );
      };
      await Future.wait([
        notifier.updateMaxResults(9),
        notifier.updateShowCitations(true),
      ]);
      expect(notifier.settings.maxResults, 9);
      expect(notifier.settings.showCitations, true);
      expect(callbacks, 2);
    },
  );

  test(
    'thrown storage failure is logged and a later save still works',
    () async {
      await load();
      prefs.throwWrite = true;
      final notifier = container.read(modelPresetsProvider.notifier);
      await expectLater(notifier.deletePreset(original.id), throwsStateError);
      expectFailure();
      prefs.throwWrite = false;
      await notifier.deletePreset(original.id);
      expect(container.read(modelPresetsProvider), isEmpty);
    },
  );
  test(
    'thrown search write failure is logged without publishing settings',
    () async {
      await load();
      prefs.throwWrite = true;
      final notifier = container.read(webSearchSettingsProvider.notifier);
      await expectLater(notifier.updateMaxResults(9), throwsStateError);
      expect(notifier.settings, savedSettings);
      expectFailure();
      prefs.throwWrite = false;
      await notifier.updateShowCitations(true);
      expect(notifier.settings.maxResults, savedSettings.maxResults);
      expect(notifier.settings.showCitations, true);
    },
  );

  test(
    'import acknowledges persistence without changing timestamp or syncing',
    () async {
      await load();
      var callbacks = 0;
      final notifier = container.read(webSearchSettingsProvider.notifier)
        ..onSettingsChanged = () => callbacks++;
      await notifier.importFromJson(
        const WebSearchSettings(maxResults: 8).toJson(),
      );
      expect(notifier.settings.maxResults, 8);
      expect(
        jsonDecode(prefs.values[key('web_search_settings_v1')]!)['maxResults'],
        8,
      );
      expect(await notifier.getLastSyncedAt(), DateTime.parse(stamp));
      expect(callbacks, 0);
    },
  );
  test('thrown timestamp write reloads cache and logs failure', () async {
    await load();
    prefs.throwKey = key('web_search_settings_last_synced_at');
    final notifier = container.read(webSearchSettingsProvider.notifier);
    await expectLater(
      notifier.setLastSyncedAt(DateTime.utc(2027)),
      throwsStateError,
    );
    expect(await notifier.getLastSyncedAt(), DateTime.parse(stamp));
    expectFailure();
  });

  for (final presets in [true, false]) {
    test(
      'queued ${presets ? "preset" : "search"} write rejects retired account',
      () async {
        await load();
        prefs.gate = Completer<bool>();
        final first = presets
            ? container
                  .read(modelPresetsProvider.notifier)
                  .deletePreset(original.id)
            : container
                  .read(webSearchSettingsProvider.notifier)
                  .updateMaxResults(9);
        final queued = presets
            ? container
                  .read(modelPresetsProvider.notifier)
                  .addPreset(name: 'private-canary-new')
            : container
                  .read(webSearchSettingsProvider.notifier)
                  .updateShowCitations(true);
        final rejected = expectLater(queued, throwsStateError);
        await Future<void>.delayed(Duration.zero);
        (container.read(localDataIdentityProvider.notifier) as _Identity)
            .change(const LocalDataIdentity.guest());
        container.read(modelPresetsProvider);
        container.read(webSearchSettingsProvider);
        prefs.gate!.complete(true);
        await first;
        await rejected;
        expect(container.read(modelPresetsProvider), isEmpty);
        expect(container.read(webSearchSettingsProvider).isDefault, true);
        expect(prefs.values['model_presets'], 'guest-value');
        expect(prefs.values['web_search_settings_v1'], 'guest-value');
        expectFailure();
      },
    );
  }
}

class _Identity extends LocalDataIdentityNotifier {
  _Identity(this.identity);
  final LocalDataIdentity identity;
  @override
  LocalDataIdentity build() => identity;
  void change(LocalDataIdentity next) => state = next;
}

class _Preferences implements SharedPreferences {
  _Preferences(this.values) : _cache = Map.of(values);
  final Map<String, String> values;
  final Map<String, String> _cache;
  String? refuse;
  bool throwWrite = false;
  String? throwKey;
  Completer<bool>? gate;
  @override
  String? getString(String key) => _cache[key];
  @override
  Future<bool> setString(String key, String value) async {
    _cache[key] = value;
    if (throwWrite || key == throwKey) {
      throw StateError('private-canary-storage-error');
    }
    if (key == refuse) return false;
    final acknowledged = await (gate?.future ?? Future.value(true));
    if (acknowledged) values[key] = value;
    return acknowledged;
  }

  @override
  Future<void> reload() async {
    _cache
      ..clear()
      ..addAll(values);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
