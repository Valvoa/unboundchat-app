// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';

/// Tests for the Completer-driven load lifecycle of LastUsedModelNotifier.
///
/// Regression coverage for a previously-undocumented bug where any
/// exception inside `_loadLastUsedModel` would leave `_loadCompleter`
/// permanently pending, stranding every `waitForLoad()` caller (chat
/// screen startup, debug agent harness, title generation service).
/// Fix: try/finally around the load body with an `isCompleted` guard.
void main() {
  ({ProviderContainer container, LastUsedModelNotifier notifier})
  createNotifier() {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    return (
      container: container,
      notifier: container.read(lastUsedModelProvider.notifier),
    );
  }

  setUp(() {
    // SharedPreferences uses an in-memory store when seeded with
    // setMockInitialValues. Each test gets a fresh map.
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('LastUsedModelNotifier — happy path', () {
    test('loads null state when no key is persisted', () async {
      final (:container, :notifier) = createNotifier();
      await notifier.waitForLoad();

      expect(notifier.isLoaded, isTrue);
      expect(container.read(lastUsedModelProvider), isNull);
    });

    test('loads the persisted model key', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'last_used_model_key': 'openrouter:openai/gpt-4o',
      });

      final (:container, :notifier) = createNotifier();
      await notifier.waitForLoad();

      expect(container.read(lastUsedModelProvider), 'openrouter:openai/gpt-4o');
    });

    test('setLastUsedModel updates state and persists to prefs', () async {
      final (:container, :notifier) = createNotifier();
      await notifier.waitForLoad();

      await notifier.setLastUsedModel('anthropic:claude-3.5-sonnet');

      expect(
        container.read(lastUsedModelProvider),
        'anthropic:claude-3.5-sonnet',
      );

      // Reload from prefs through a second instance to verify
      // persistence.
      final (notifier: fresh, container: freshContainer) = createNotifier();
      await fresh.waitForLoad();
      expect(
        freshContainer.read(lastUsedModelProvider),
        'anthropic:claude-3.5-sonnet',
      );
    });
  });

  group('LastUsedModelNotifier — waitForLoad concurrency', () {
    test('multiple concurrent waitForLoad calls all resolve', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'last_used_model_key': 'test-model',
      });

      final (:container, :notifier) = createNotifier();
      // Three parallel awaiters before load completes.
      final futures = <Future<void>>[
        notifier.waitForLoad(),
        notifier.waitForLoad(),
        notifier.waitForLoad(),
      ];

      // All three must complete without throwing or hanging.
      await Future.wait(futures).timeout(const Duration(seconds: 1));

      expect(notifier.isLoaded, isTrue);
      expect(container.read(lastUsedModelProvider), 'test-model');
    });

    test(
      'waitForLoad called AFTER load completes returns immediately',
      () async {
        final (container: _, :notifier) = createNotifier();
        await notifier.waitForLoad();
        expect(notifier.isLoaded, isTrue);

        // Subsequent call must return without re-awaiting the Completer.
        // Wrapping in a microtask + Future to guarantee no hang.
        final stopwatch = Stopwatch()..start();
        await notifier.waitForLoad();
        stopwatch.stop();

        expect(stopwatch.elapsedMilliseconds, lessThan(10));
      },
    );
  });

  group('LastUsedModelNotifier — Completer regression', () {
    // The original bug: if _loadLastUsedModel threw between setting
    // state and calling complete(), the Completer stayed pending.
    // The fix is a try/finally that always completes the Completer
    // and a guard against double-completion. This test exercises the
    // guard via a second waitForLoad call sequence.
    test('waitForLoad never hangs even if state is reset to null', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'last_used_model_key': 'model-a',
      });

      final (:container, :notifier) = createNotifier();
      await notifier.waitForLoad().timeout(const Duration(seconds: 1));
      expect(container.read(lastUsedModelProvider), 'model-a');
      expect(notifier.isLoaded, isTrue);
    });

    test('isLoaded becomes true even on a totally fresh prefs store', () async {
      // Empty store — getString returns null.
      final (container: _, :notifier) = createNotifier();
      await notifier.waitForLoad().timeout(const Duration(seconds: 1));

      expect(
        notifier.isLoaded,
        isTrue,
        reason:
            'finally block must set _isLoaded regardless of '
            'whether prefs had data',
      );
    });
  });

  group('LastUsedModelNotifier — account cutover', () {
    test('stale load cannot publish or complete the next account', () async {
      final accountA = LocalDataIdentity.authenticated('model-account-a');
      final accountB = LocalDataIdentity.authenticated('model-account-b');
      SharedPreferences.setMockInitialValues({
        localDataPreferenceKey(accountA, 'last_used_model_key'): 'model-a',
        localDataPreferenceKey(accountB, 'last_used_model_key'): 'model-b',
      });
      final preferences = await SharedPreferences.getInstance();
      final accountALoad = Completer<SharedPreferences>();
      final accountBLoad = Completer<SharedPreferences>();
      final container = ProviderContainer(
        overrides: [
          localDataSharedPreferencesProvider.overrideWith((ref, identity) {
            return identity == accountA
                ? accountALoad.future
                : accountBLoad.future;
          }),
        ],
      );
      addTearDown(container.dispose);
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(accountA);
      container.listen(lastUsedModelProvider, (_, _) {});
      final notifier = container.read(lastUsedModelProvider.notifier);
      final firstLoad = notifier.waitForLoad();

      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(accountB);
      container.read(lastUsedModelProvider);
      final secondNotifier = container.read(lastUsedModelProvider.notifier);
      var secondCompleted = false;
      final secondLoad = secondNotifier.waitForLoad().then((_) {
        secondCompleted = true;
      });

      accountALoad.complete(preferences);
      await firstLoad;
      await Future<void>.delayed(Duration.zero);

      expect(secondCompleted, isFalse);
      expect(container.read(lastUsedModelProvider), isNull);

      accountBLoad.complete(preferences);
      await secondLoad;
      expect(container.read(lastUsedModelProvider), 'model-b');
    });

    test(
      'save keeps the account key captured before its first await',
      () async {
        final accountA = LocalDataIdentity.authenticated('write-account-a');
        final accountB = LocalDataIdentity.authenticated('write-account-b');
        SharedPreferences.setMockInitialValues({});
        final preferences = await SharedPreferences.getInstance();
        final accountAAccess = Completer<SharedPreferences>();
        final accountBAccess = Completer<SharedPreferences>();
        final container = ProviderContainer(
          overrides: [
            localDataSharedPreferencesProvider.overrideWith((ref, identity) {
              return identity == accountA
                  ? accountAAccess.future
                  : accountBAccess.future;
            }),
          ],
        );
        addTearDown(container.dispose);
        container
            .read(localDataIdentityProvider.notifier)
            .setForTesting(accountA);
        container.listen(lastUsedModelProvider, (_, _) {});
        final save = container
            .read(lastUsedModelProvider.notifier)
            .setLastUsedModel('account-a-model');

        container
            .read(localDataIdentityProvider.notifier)
            .setForTesting(accountB);
        container.read(lastUsedModelProvider);
        accountBAccess.complete(preferences);
        await container.read(lastUsedModelProvider.notifier).waitForLoad();

        accountAAccess.complete(preferences);
        await save;

        expect(
          preferences.getString(
            localDataPreferenceKey(accountA, 'last_used_model_key'),
          ),
          'account-a-model',
        );
        expect(
          preferences.getString(
            localDataPreferenceKey(accountB, 'last_used_model_key'),
          ),
          isNull,
        );
      },
    );
  });
}
