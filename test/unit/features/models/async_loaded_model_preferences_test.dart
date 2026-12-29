// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/models/data/providers/model_settings_provider.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/models/domain/model_settings.dart';
import 'package:unboundchat/features/models/presentation/screens/model_selection_screen.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const storedModelKey = 'openrouter:stored-model';
  const newModelKey = 'openrouter:new-model';
  const storedFavorite = 'openrouter:favorite-a';
  const newFavorite = 'openrouter:favorite-b';
  const storedRecent = 'openrouter:recent-a';
  const newRecent = 'openrouter:recent-b';

  Map<String, Object> initialPreferences() => {
    'model_settings_v1': jsonEncode({
      storedModelKey: const ModelSettings(temperature: 0.25).toJson(),
    }),
    'favorite_models_v2': [storedFavorite],
    'recent_model_keys': [storedRecent],
  };

  test(
    'mutations hold for load and merge with persisted model preferences',
    () async {
      SharedPreferences.setMockInitialValues(initialPreferences());
      final preferences = await SharedPreferences.getInstance();
      final preferencesLoad = Completer<SharedPreferences>();
      final container = ProviderContainer(
        overrides: [
          localDataSharedPreferencesProvider.overrideWith(
            (ref, identity) => preferencesLoad.future,
          ),
        ],
      );
      addTearDown(container.dispose);
      final modelSettings = container.read(modelSettingsProvider.notifier);
      final favorites = container.read(favoriteModelsProvider.notifier);
      final recents = container.read(recentModelsProvider.notifier);

      final writes = [
        modelSettings.updateSettings(
          newModelKey,
          const ModelSettings(temperature: 0.75),
        ),
        favorites.toggle(newFavorite),
        recents.addRecentModel(newRecent),
      ];
      await Future<void>.delayed(Duration.zero);

      expect(modelSettings.isResolved, isFalse);
      expect(favorites.isResolved, isFalse);
      expect(recents.isLoaded, isFalse);
      expect(
        jsonDecode(preferences.getString('model_settings_v1')!),
        contains(storedModelKey),
      );
      expect(preferences.getStringList('favorite_models_v2'), [storedFavorite]);
      expect(preferences.getStringList('recent_model_keys'), [storedRecent]);

      preferencesLoad.complete(preferences);
      await Future.wait(writes);

      expect(modelSettings.isResolved, isTrue);
      expect(favorites.isResolved, isTrue);
      expect(recents.isLoaded, isTrue);
      expect(container.read(isModelSettingsResolvedProvider), isTrue);
      expect(container.read(isFavoriteModelsResolvedProvider), isTrue);
      expect(container.read(isRecentModelsResolvedProvider), isTrue);
      final resolvedSettings = container.read(modelSettingsProvider);
      expect(resolvedSettings[storedModelKey]!.temperature, 0.25);
      expect(resolvedSettings[newModelKey]!.temperature, 0.75);
      expect(container.read(favoriteModelsProvider), {
        storedFavorite,
        newFavorite,
      });
      expect(container.read(recentModelsProvider), [newRecent, storedRecent]);

      final storedSettings =
          jsonDecode(preferences.getString('model_settings_v1')!)
              as Map<String, dynamic>;
      expect(storedSettings.keys, containsAll([storedModelKey, newModelKey]));
      expect(preferences.getStringList('favorite_models_v2')!.toSet(), {
        storedFavorite,
        newFavorite,
      });
      expect(preferences.getStringList('recent_model_keys'), [
        newRecent,
        storedRecent,
      ]);
    },
  );

  test('read error leaves startup defaults non-persistable', () async {
    SharedPreferences.setMockInitialValues(initialPreferences());
    final preferences = await SharedPreferences.getInstance();
    final preferencesLoad = Completer<SharedPreferences>();
    final container = ProviderContainer(
      overrides: [
        localDataSharedPreferencesProvider.overrideWith(
          (ref, identity) => preferencesLoad.future,
        ),
      ],
    );
    addTearDown(container.dispose);
    final modelSettings = container.read(modelSettingsProvider.notifier);
    final favorites = container.read(favoriteModelsProvider.notifier);
    final recents = container.read(recentModelsProvider.notifier);
    final writes = [
      expectLater(
        modelSettings.updateSettings(
          newModelKey,
          const ModelSettings(temperature: 0.75),
        ),
        throwsStateError,
      ),
      favorites.toggle(newFavorite),
      recents.addRecentModel(newRecent),
    ];

    preferencesLoad.completeError(StateError('preferences unavailable'));
    await Future.wait(writes);

    expect(modelSettings.isResolved, isFalse);
    expect(favorites.isResolved, isFalse);
    expect(recents.isLoaded, isFalse);
    final storedSettings =
        jsonDecode(preferences.getString('model_settings_v1')!)
            as Map<String, dynamic>;
    expect(storedSettings.keys, [storedModelKey]);
    expect(preferences.getStringList('favorite_models_v2'), [storedFavorite]);
    expect(preferences.getStringList('recent_model_keys'), [storedRecent]);
  });
}
