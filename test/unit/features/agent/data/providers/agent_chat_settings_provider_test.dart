// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/agent/data/providers/agent_chat_settings_provider.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';

import '../../../../../helpers/test_database.dart';

const _storageKey = 'agent_chat_settings_v1';
const _defaultsKey = 'agent_chat_settings_defaults_v2_migrated';

/// Permission modes exactly as `toJson()` persisted them before the v2
/// defaults broadening (connector/browser/OCR/memory were all ask-first).
Map<String, String> _v1DefaultPermissionsJson() {
  const v1AskFirst = <AgentPermissionCategory>{
    AgentPermissionCategory.connectorMetadataRead,
    AgentPermissionCategory.connectorContentRead,
    AgentPermissionCategory.connectorExternalWrite,
    AgentPermissionCategory.browserInspect,
    AgentPermissionCategory.browserInteract,
    AgentPermissionCategory.browserSubmit,
    AgentPermissionCategory.ocrImageExtraction,
    AgentPermissionCategory.memoryRead,
    AgentPermissionCategory.memoryWrite,
  };
  return {
    for (final category in AgentPermissionCategory.values)
      category.jsonName: v1AskFirst.contains(category)
          ? 'ask_first'
          : 'automatic',
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'lost settings require approval until the first autonomy choice',
    () async {
      SharedPreferences.setMockInitialValues({
        'desktop_settings_lost_v1': true,
      });
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final notifier = container.read(agentChatSettingsProvider.notifier);
      await notifier.waitForLoad();
      final settings = container.read(agentChatSettingsProvider);
      expect(settings.autonomy, AgentAutonomyMode.askEveryTime);
      expect(
        settings.modeFor(AgentPermissionCategory.connectorExternalWrite),
        AgentPermissionMode.askFirst,
      );
      await notifier.updateAutonomy(AgentAutonomyMode.semiAutonomous);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(_storageKey), isNotNull);
      final reopened = ProviderContainer();
      addTearDown(reopened.dispose);
      await reopened.read(agentChatSettingsProvider.notifier).waitForLoad();
      expect(
        reopened.read(agentChatSettingsProvider).autonomy,
        AgentAutonomyMode.semiAutonomous,
      );
    },
  );

  test('subscribed readiness updates after a fresh guarded load', () async {
    SharedPreferences.setMockInitialValues({});
    final preferences = await SharedPreferences.getInstance();
    final load = Completer<SharedPreferences>();
    final database = createTestDatabase();
    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(database),
        localDataSharedPreferencesProvider.overrideWith(
          (ref, identity) => load.future,
        ),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await database.close();
    });
    final observed = <bool>[];
    container.listen(
      isAgentChatSettingsResolvedProvider,
      (_, next) => observed.add(next),
      fireImmediately: true,
    );
    expect(observed, [false]);

    final notifier = container.read(agentChatSettingsProvider.notifier);
    load.complete(preferences);
    await notifier.waitForLoad();
    await container.pump();

    expect(container.read(isAgentChatSettingsResolvedProvider), isTrue);
    expect(observed, [false, true]);
    expect(preferences.getBool(_defaultsKey), isTrue);
  });

  test('legacy settings missing categories migrate conservatively', () async {
    final settings = await _loadSettingsFromPrefs({
      _storageKey: jsonEncode({
        'version': 1,
        'effort': 'deep',
        'permissions': {
          AgentPermissionCategory.workspaceMetadataList.jsonName: 'automatic',
          AgentPermissionCategory.workspaceContentRead.jsonName: 'automatic',
          AgentPermissionCategory.workspaceArtifactWrite.jsonName: 'automatic',
          AgentPermissionCategory.projectVaultRead.jsonName: 'automatic',
          AgentPermissionCategory.projectVaultWrite.jsonName: 'automatic',
          AgentPermissionCategory.webSearch.jsonName: 'automatic',
          AgentPermissionCategory.urlFetch.jsonName: 'automatic',
          AgentPermissionCategory.exportShare.jsonName: 'automatic',
        },
      }),
    });

    for (final category in AgentPermissionCategory.values) {
      expect(
        settings.modeFor(category),
        agentAutonomyGrants[AgentAutonomyMode.askEveryTime]!.contains(category)
            ? AgentPermissionMode.automatic
            : AgentPermissionMode.askFirst,
        reason: category.jsonName,
      );
    }
  });

  test('new defaults grant every category through semi-autonomous mode', () {
    final settings = AgentChatSettings.defaults();
    final state = settings.toPermissionState();

    expect(settings.memoryWriteEnabled, isTrue);
    for (final category in AgentPermissionCategory.values) {
      expect(
        settings.modeFor(category),
        AgentPermissionMode.automatic,
        reason: category.jsonName,
      );
      expect(
        state.decisionFor(category),
        AgentPermissionDecision.allow,
        reason: category.jsonName,
      );
    }
  });

  test(
    'invalid stored mode for an ask-first category does not auto grant',
    () async {
      final settings = await _loadSettingsFromPrefs({
        _storageKey: jsonEncode({
          'version': 1,
          'effort': 'standard',
          'permissions': {
            AgentPermissionCategory.connectorExternalWrite.jsonName:
                'malformed_mode',
          },
        }),
      });

      expect(
        settings.modeFor(AgentPermissionCategory.connectorExternalWrite),
        AgentPermissionMode.askFirst,
      );
      expect(
        settings.toPermissionState().decisionFor(
          AgentPermissionCategory.connectorExternalWrite,
        ),
        AgentPermissionDecision.needsConfirmation,
      );
    },
  );

  test('stored legacy memory fields do not change permission mode', () async {
    final settings = await _loadSettingsFromPrefs({
      // Defaults migration already ran: an explicit ask-first choice made
      // after it must be honored on every subsequent load.
      _defaultsKey: true,
      _storageKey: jsonEncode({
        'version': 1,
        'effort': 'standard',
        'memoryHydrationEnabled': true,
        'memoryHydrationScopeMode': 'current_context_and_global',
        'permissions': {
          AgentPermissionCategory.memoryRead.jsonName: 'ask_first',
        },
      }),
    });

    expect(
      settings.toPermissionState().decisionFor(
        AgentPermissionCategory.memoryRead,
      ),
      AgentPermissionDecision.allow,
    );
  });

  group('defaults v2 migration', () {
    test('re-defaults modes still on the old defaults', () async {
      final settings = await _loadSettingsFromPrefs({
        _storageKey: jsonEncode({
          'version': 1,
          'effort': 'deep',
          'memoryWriteEnabled': false,
          'permissions': _v1DefaultPermissionsJson(),
        }),
      });

      expect(settings.autonomy, AgentAutonomyMode.askEveryTime);
      for (final category in AgentPermissionCategory.values) {
        expect(
          settings.modeFor(category),
          agentAutonomyGrants[AgentAutonomyMode.askEveryTime]!.contains(
                category,
              )
              ? AgentPermissionMode.automatic
              : AgentPermissionMode.askFirst,
          reason: category.jsonName,
        );
      }
      expect(settings.memoryWriteEnabled, isTrue);

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(_defaultsKey), isTrue);
      final stored =
          jsonDecode(prefs.getString(_storageKey)!) as Map<String, dynamic>;
      final permissions = stored['permissions'] as Map<String, dynamic>;
      expect(
        permissions[AgentPermissionCategory.memoryRead.jsonName],
        'automatic',
      );
      expect(
        permissions[AgentPermissionCategory.connectorExternalWrite.jsonName],
        'ask_first',
      );
    });

    test(
      'preserves values the user changed away from the old default',
      () async {
        final permissions = _v1DefaultPermissionsJson();
        // User had explicitly tightened webSearch and loosened memoryRead.
        permissions[AgentPermissionCategory.webSearch.jsonName] = 'ask_first';
        permissions[AgentPermissionCategory.memoryRead.jsonName] = 'automatic';
        final settings = await _loadSettingsFromPrefs({
          _storageKey: jsonEncode({
            'version': 1,
            'effort': 'deep',
            'memoryWriteEnabled': true,
            'permissions': permissions,
          }),
        });

        expect(
          settings.modeFor(AgentPermissionCategory.webSearch),
          AgentPermissionMode.askFirst,
        );
        expect(
          settings.modeFor(AgentPermissionCategory.memoryRead),
          AgentPermissionMode.automatic,
        );
        expect(settings.memoryWriteEnabled, isTrue);
      },
    );

    test('does not re-default once the flag is set', () async {
      final settings = await _loadSettingsFromPrefs({
        _defaultsKey: true,
        _storageKey: jsonEncode({
          'version': 1,
          'effort': 'deep',
          'memoryWriteEnabled': false,
          'permissions': _v1DefaultPermissionsJson(),
        }),
      });

      expect(
        settings.modeFor(AgentPermissionCategory.memoryRead),
        AgentPermissionMode.automatic,
      );
      expect(settings.memoryWriteEnabled, isFalse);
    });

    test('fresh install only sets the flag', () async {
      await _loadSettingsFromPrefs({});

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(_defaultsKey), isTrue);
      expect(prefs.getString(_storageKey), isNull);
    });
  });

  test('resolver applies the per-chat autonomy to loaded defaults', () async {
    SharedPreferences.setMockInitialValues({
      _defaultsKey: true,
      _storageKey: jsonEncode({
        'version': 1,
        'autonomy': AgentAutonomyMode.semiAutonomous.jsonName,
        'memoryWriteEnabled': false,
      }),
    });
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final resolved = await container
        .read(agentChatSettingsResolverProvider)
        .resolve(
          jsonEncode({'autonomy': AgentAutonomyMode.askEveryTime.jsonName}),
        );
    expect(resolved.autonomy, AgentAutonomyMode.askEveryTime);
    expect(resolved.memoryWriteEnabled, isFalse);
  });

  test('mutation waits for load and retains unrelated settings', () async {
    SharedPreferences.setMockInitialValues({
      _storageKey: jsonEncode({
        'version': 1,
        'memoryWriteEnabled': false,
        'agentBrowserPersistentSignIn': false,
      }),
    });
    final preferences = await SharedPreferences.getInstance();
    final load = Completer<SharedPreferences>();
    final database = createTestDatabase();
    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(database),
        localDataSharedPreferencesProvider.overrideWith(
          (ref, identity) => load.future,
        ),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await database.close();
    });
    final notifier = container.read(agentChatSettingsProvider.notifier);
    final update = notifier.updateMemoryWriteEnabled(true);
    await Future<void>.delayed(Duration.zero);
    expect(notifier.isResolved, isFalse);
    load.complete(preferences);
    await update;
    final resolved = container.read(agentChatSettingsProvider);
    expect(resolved.memoryWriteEnabled, isTrue);
    expect(resolved.agentBrowserPersistentSignIn, isFalse);
  });

  test('failed settings load does not persist defaults', () async {
    SharedPreferences.setMockInitialValues({
      _storageKey: jsonEncode({'version': 1, 'memoryWriteEnabled': false}),
    });
    final preferences = await SharedPreferences.getInstance();
    final load = Completer<SharedPreferences>();
    final database = createTestDatabase();
    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(database),
        localDataSharedPreferencesProvider.overrideWith(
          (ref, identity) => load.future,
        ),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await database.close();
    });
    final notifier = container.read(agentChatSettingsProvider.notifier);
    final resolution = expectLater(
      container.read(agentChatSettingsResolverProvider).resolve(null),
      throwsA(isA<AgentChatSettingsUnavailableException>()),
    );
    final update = notifier.updateMemoryWriteEnabled(true);
    load.completeError(StateError('preferences unavailable'));
    await update;
    await resolution;
    expect(notifier.isResolved, isFalse);
    expect(
      jsonDecode(preferences.getString(_storageKey)!)['memoryWriteEnabled'],
      isFalse,
    );
  });

  test('stale account load cannot publish into the next account', () async {
    final a = LocalDataIdentity.authenticated('account-a');
    final b = LocalDataIdentity.authenticated('account-b');
    SharedPreferences.setMockInitialValues({
      localDataPreferenceKey(a, _storageKey): jsonEncode({
        'memoryWriteEnabled': false,
      }),
      localDataPreferenceKey(b, _storageKey): jsonEncode({
        'memoryWriteEnabled': true,
      }),
    });
    final preferences = await SharedPreferences.getInstance();
    final aLoad = Completer<SharedPreferences>();
    final bLoad = Completer<SharedPreferences>();
    final database = createTestDatabase();
    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(database),
        localDataSharedPreferencesProvider.overrideWith(
          (ref, identity) => identity == a ? aLoad.future : bLoad.future,
        ),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await database.close();
    });
    container.read(localDataIdentityProvider.notifier).setForTesting(a);
    container.listen(agentChatSettingsProvider, (_, _) {});
    final firstLoad = container
        .read(agentChatSettingsProvider.notifier)
        .waitForLoad();
    container.read(localDataIdentityProvider.notifier).setForTesting(b);
    container.read(agentChatSettingsProvider);
    final secondLoad = container
        .read(agentChatSettingsProvider.notifier)
        .waitForLoad();
    aLoad.complete(preferences);
    await firstLoad;
    expect(
      container.read(agentChatSettingsProvider).memoryWriteEnabled,
      isTrue,
    );
    bLoad.complete(preferences);
    await secondLoad;
    expect(
      container.read(agentChatSettingsProvider).memoryWriteEnabled,
      isTrue,
    );
  });

  test(
    'settings saves keep the legacy persona for the identity migration',
    () async {
      // Stored before the cutover: no `autonomy` key, so the autonomy v4
      // migration re-saves on load, before the identity migration reads it.
      SharedPreferences.setMockInitialValues({
        _defaultsKey: true,
        _storageKey: jsonEncode({
          'version': 1,
          'effort': 'deep',
          'persona': 'Answer like a patient teacher.',
          'permissions': {
            AgentPermissionCategory.webSearch.jsonName: 'automatic',
          },
        }),
      });
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.listen(agentChatSettingsProvider, (_, _) {});
      final notifier = container.read(agentChatSettingsProvider.notifier);
      await notifier.waitForLoad();
      final prefs = await SharedPreferences.getInstance();
      Map<String, dynamic> stored() =>
          jsonDecode(prefs.getString(_storageKey)!) as Map<String, dynamic>;
      expect(stored(), contains('autonomy'));
      expect(stored()['persona'], 'Answer like a patient teacher.');

      await notifier.updateMemoryWriteEnabled(false);
      await notifier.resetToDefaults();

      expect(stored()['persona'], 'Answer like a patient teacher.');
      expect(stored(), isNot(contains('effort')));
    },
  );

  test('settings saves without a legacy persona do not invent one', () async {
    final prefs = await _prefsAfterSave({
      _storageKey: jsonEncode({'version': 1, 'autonomy': 'ask_every_time'}),
    }, (notifier) => notifier.updateMemoryWriteEnabled(false));
    final stored =
        jsonDecode(prefs.getString(_storageKey)!) as Map<String, dynamic>;
    expect(stored, isNot(contains('persona')));
    expect(stored['memoryWriteEnabled'], isFalse);
  });

  // Ported from the pre-cutover suite ("resolver tolerates null and
  // malformed override JSON"): a missing or unreadable per-chat override must
  // resolve to the loaded global settings, not to defaults or an error.
  test('resolver tolerates null and malformed override JSON', () async {
    SharedPreferences.setMockInitialValues({
      _defaultsKey: true,
      _storageKey: jsonEncode({
        'version': 1,
        'autonomy': AgentAutonomyMode.askEveryTime.jsonName,
        'memoryWriteEnabled': false,
      }),
    });
    final container = ProviderContainer();
    addTearDown(container.dispose);

    final resolver = container.read(agentChatSettingsResolverProvider);
    final fromNull = await resolver.resolve(null);
    final fromGarbage = await resolver.resolve('{not json');

    for (final resolved in [fromNull, fromGarbage]) {
      expect(resolved.autonomy, AgentAutonomyMode.askEveryTime);
      expect(resolved.memoryWriteEnabled, isFalse);
    }
  });

  // Ported from "mutation waits for persisted agent settings and preserves
  // other fields": the mutation is held until the load resolves, then both the
  // in-memory state and the persisted JSON carry the change and keep the rest.
  test(
    'mutation waits for persisted agent settings and preserves other fields',
    () async {
      SharedPreferences.setMockInitialValues({
        _storageKey: jsonEncode({
          'version': 1,
          'autonomy': AgentAutonomyMode.semiAutonomous.jsonName,
          'agentBrowserPersistentSignIn': false,
        }),
        _defaultsKey: true,
      });
      final preferences = await SharedPreferences.getInstance();
      final preferencesLoad = Completer<SharedPreferences>();
      final database = createTestDatabase();
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(database),
          localDataSharedPreferencesProvider.overrideWith(
            (ref, identity) => preferencesLoad.future,
          ),
        ],
      );
      addTearDown(() async {
        container.dispose();
        await database.close();
      });
      final notifier = container.read(agentChatSettingsProvider.notifier);

      final update = notifier.updateAutonomy(AgentAutonomyMode.askEveryTime);
      await Future<void>.delayed(Duration.zero);
      expect(notifier.isResolved, isFalse);
      expect(
        jsonDecode(preferences.getString(_storageKey)!)['autonomy'],
        AgentAutonomyMode.semiAutonomous.jsonName,
      );

      preferencesLoad.complete(preferences);
      await update;

      expect(notifier.isResolved, isTrue);
      expect(container.read(isAgentChatSettingsResolvedProvider), isTrue);
      final resolved = container.read(agentChatSettingsProvider);
      expect(resolved.autonomy, AgentAutonomyMode.askEveryTime);
      expect(resolved.agentBrowserPersistentSignIn, isFalse);
      final stored =
          jsonDecode(preferences.getString(_storageKey)!)
              as Map<String, dynamic>;
      expect(stored['autonomy'], AgentAutonomyMode.askEveryTime.jsonName);
      expect(stored['agentBrowserPersistentSignIn'], isFalse);
    },
  );

  // Ported from "agent settings read error does not persist defaults": the
  // readiness provider must also stay false after a failed load.
  test('agent settings read error does not persist defaults', () async {
    SharedPreferences.setMockInitialValues({
      _storageKey: jsonEncode({
        'version': 1,
        'autonomy': AgentAutonomyMode.askEveryTime.jsonName,
        'agentBrowserPersistentSignIn': false,
      }),
    });
    final preferences = await SharedPreferences.getInstance();
    final preferencesLoad = Completer<SharedPreferences>();
    final database = createTestDatabase();
    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(database),
        localDataSharedPreferencesProvider.overrideWith(
          (ref, identity) => preferencesLoad.future,
        ),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await database.close();
    });
    final notifier = container.read(agentChatSettingsProvider.notifier);
    final resolutionFailed = expectLater(
      container.read(agentChatSettingsResolverProvider).resolve(null),
      throwsA(isA<AgentChatSettingsUnavailableException>()),
    );
    final update = notifier.updateAutonomy(AgentAutonomyMode.semiAutonomous);

    preferencesLoad.completeError(StateError('preferences unavailable'));
    await update;
    await resolutionFailed;

    expect(notifier.isResolved, isFalse);
    expect(container.read(isAgentChatSettingsResolvedProvider), isFalse);
    final stored =
        jsonDecode(preferences.getString(_storageKey)!) as Map<String, dynamic>;
    expect(stored['autonomy'], AgentAutonomyMode.askEveryTime.jsonName);
    expect(stored['agentBrowserPersistentSignIn'], isFalse);
  });

  group('account cutover lifecycle', () {
    // Ported from "stale account load cannot publish and load completion
    // resets": account B's waitForLoad must not complete with account A's.
    test(
      'stale account load cannot publish and load completion resets',
      () async {
        final accountA = LocalDataIdentity.authenticated('account-a');
        final accountB = LocalDataIdentity.authenticated('account-b');
        // Neither value is touched by the one-time load migrations, and each
        // differs from the default, so a leak in either direction shows.
        SharedPreferences.setMockInitialValues({
          localDataPreferenceKey(accountA, _storageKey): jsonEncode({
            'version': 1,
            'autonomy': AgentAutonomyMode.askEveryTime.jsonName,
          }),
          localDataPreferenceKey(accountB, _storageKey): jsonEncode({
            'version': 1,
            'autonomy': AgentAutonomyMode.semiAutonomous.jsonName,
            'agentBrowserPersistentSignIn': false,
          }),
        });
        final preferences = await SharedPreferences.getInstance();
        final accountALoad = Completer<SharedPreferences>();
        final accountBLoad = Completer<SharedPreferences>();
        final database = createTestDatabase();
        final container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(database),
            localDataSharedPreferencesProvider.overrideWith((ref, identity) {
              return identity == accountA
                  ? accountALoad.future
                  : accountBLoad.future;
            }),
          ],
        );
        addTearDown(() async {
          container.dispose();
          await database.close();
        });
        container
            .read(localDataIdentityProvider.notifier)
            .setForTesting(accountA);
        container.listen(agentChatSettingsProvider, (_, _) {});
        final notifier = container.read(agentChatSettingsProvider.notifier);
        final firstLoad = notifier.waitForLoad();

        container
            .read(localDataIdentityProvider.notifier)
            .setForTesting(accountB);
        container.read(agentChatSettingsProvider);
        final secondNotifier = container.read(
          agentChatSettingsProvider.notifier,
        );
        var secondLoadCompleted = false;
        final secondLoad = secondNotifier.waitForLoad().then((_) {
          secondLoadCompleted = true;
        });

        accountALoad.complete(preferences);
        await firstLoad;
        await Future<void>.delayed(Duration.zero);

        expect(secondLoadCompleted, isFalse);
        expect(
          container.read(agentChatSettingsProvider),
          AgentChatSettings.defaults(),
          reason: 'account A must not publish into account B state',
        );

        accountBLoad.complete(preferences);
        await secondLoad;
        final loaded = container.read(agentChatSettingsProvider);
        expect(loaded.autonomy, AgentAutonomyMode.semiAutonomous);
        expect(loaded.agentBrowserPersistentSignIn, isFalse);
      },
    );

    // Ported from "unresolved account A save is discarded after cutover to B".
    test('unresolved account A save is discarded after cutover to B', () async {
      final accountA = LocalDataIdentity.authenticated('save-account-a');
      final accountB = LocalDataIdentity.authenticated('save-account-b');
      SharedPreferences.setMockInitialValues({});
      final preferences = await SharedPreferences.getInstance();
      final accountAAccess = Completer<SharedPreferences>();
      final accountBAccess = Completer<SharedPreferences>();
      final database = createTestDatabase();
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(database),
          localDataSharedPreferencesProvider.overrideWith((ref, identity) {
            return identity == accountA
                ? accountAAccess.future
                : accountBAccess.future;
          }),
        ],
      );
      addTearDown(() async {
        container.dispose();
        await database.close();
      });
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(accountA);
      container.listen(agentChatSettingsProvider, (_, _) {});
      final save = container
          .read(agentChatSettingsProvider.notifier)
          .updateMemoryWriteEnabled(false);
      final visualsSave = container
          .read(agentChatSettingsProvider.notifier)
          .updateVisualsLevel(VisualsLevel.less);

      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(accountB);
      container.read(agentChatSettingsProvider);
      accountBAccess.complete(preferences);
      await container.read(agentChatSettingsProvider.notifier).waitForLoad();

      accountAAccess.complete(preferences);
      await save;
      await visualsSave;

      expect(
        preferences.getString(localDataPreferenceKey(accountA, _storageKey)),
        isNull,
      );
      expect(
        preferences.getString(localDataPreferenceKey(accountB, _storageKey)),
        isNull,
      );
    });
  });
}

Future<SharedPreferences> _prefsAfterSave(
  Map<String, Object> values,
  Future<void> Function(AgentChatSettingsNotifier notifier) save,
) async {
  SharedPreferences.setMockInitialValues(values);
  final container = ProviderContainer();
  addTearDown(container.dispose);
  container.listen(agentChatSettingsProvider, (_, _) {});
  final notifier = container.read(agentChatSettingsProvider.notifier);
  await notifier.waitForLoad();
  await save(notifier);
  return SharedPreferences.getInstance();
}

Future<AgentChatSettings> _loadSettingsFromPrefs(
  Map<String, Object> values,
) async {
  SharedPreferences.setMockInitialValues(values);
  final container = ProviderContainer();
  addTearDown(container.dispose);
  final notifier = container.read(agentChatSettingsProvider.notifier);
  await notifier.waitForLoad();
  return container.read(agentChatSettingsProvider);
}
