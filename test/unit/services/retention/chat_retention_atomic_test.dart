// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/retention/chat_retention_provider.dart';

import '../../../helpers/service_failure_logs.dart';

const _policyKey = 'chat_retention_policy';
String _record(bool enabled, int period, bool exclude) => jsonEncode({
  'version': 1,
  'enabled': enabled,
  'periodIndex': period,
  'excludeBookmarked': exclude,
});

ProviderContainer _container(SharedPreferences prefs) => ProviderContainer(
  overrides: [
    localDataSharedPreferencesProvider(
      const LocalDataIdentity.guest(),
    ).overrideWithValue(Future.value(prefs)),
  ],
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'interrupted save cannot authorize a mixed policy after restart',
    () async {
      final logs = captureServiceFailureLogs();
      final prefs = _InterruptedPreferences();
      final container = _container(prefs);
      final notifier = container.read(chatRetentionSettingsProvider.notifier);
      await notifier.waitForLoad();
      prefs.interrupt = true;
      await expectLater(
        notifier.fromJson({
          'enabled': true,
          'periodIndex': 4,
          'excludeBookmarked': true,
        }),
        throwsStateError,
      );
      container.dispose();
      prefs.interrupt = false;
      final restarted = _container(prefs);
      addTearDown(restarted.dispose);
      final policy = await restarted
          .read(chatRetentionSettingsProvider.notifier)
          .waitForLoad();
      expect(
        policy.settings.enabled &&
            (policy.settings.period != ChatRetentionPeriod.oneYear ||
                !policy.settings.excludeBookmarked),
        isFalse,
        reason:
            'Restart may load only the previous or the complete new choice.',
      );
      await Future<void>.delayed(Duration.zero);
      expectServiceFailureLog(
        logs,
        event: 'storage.policy_mutation.degraded',
        source: 'chat_retention_provider',
      );
    },
  );

  test(
    'complete legacy migration keeps enabled and is read only once',
    () async {
      final prefs = _InterruptedPreferences();
      prefs.values.remove(_policyKey);
      prefs.values['chat_retention_enabled'] = true;
      prefs.values['chat_retention_period'] = 0;
      prefs.values['chat_retention_exclude_bookmarked'] = true;
      final first = _container(prefs);
      final policy = await first
          .read(chatRetentionSettingsProvider.notifier)
          .waitForLoad();
      expect(policy.settings.enabled, isTrue);
      expect(policy.settings.period, ChatRetentionPeriod.twentyFourHours);
      expect(policy.settings.excludeBookmarked, isTrue);
      expect(prefs.values[_policyKey], _record(true, 0, true));
      first.dispose();
      prefs.values['chat_retention_period'] = 4;
      prefs.values['chat_retention_exclude_bookmarked'] = false;
      final second = _container(prefs);
      addTearDown(second.dispose);
      final notifier = second.read(chatRetentionSettingsProvider.notifier);
      await notifier.setEnabled(true);
      final saved = await notifier.waitForLoad();
      expect(saved.settings.enabled, isTrue);
      expect(saved.settings.period, ChatRetentionPeriod.twentyFourHours);
      expect(saved.settings.excludeBookmarked, isTrue);
    },
  );

  for (final enabled in [true, false]) {
    for (final period in ChatRetentionPeriod.values) {
      for (final exclude in [null, true, false]) {
        test(
          'valid legacy $enabled $period $exclude preserves intent',
          () async {
            final logs = captureServiceFailureLogs();
            final prefs = _InterruptedPreferences();
            prefs.values.remove(_policyKey);
            prefs.values['chat_retention_enabled'] = enabled;
            prefs.values['chat_retention_period'] = period.index;
            if (exclude == null) {
              prefs.values.remove('chat_retention_exclude_bookmarked');
            } else {
              prefs.values['chat_retention_exclude_bookmarked'] = exclude;
            }
            final container = _container(prefs);
            addTearDown(container.dispose);
            final policy = await container
                .read(chatRetentionSettingsProvider.notifier)
                .waitForLoad();
            expect(policy.settings.enabled, enabled);
            expect(policy.settings.period, period);
            expect(policy.settings.excludeBookmarked, exclude ?? true);
            expect(
              prefs.values[_policyKey],
              _record(enabled, period.index, exclude ?? true),
            );
            expect(
              logs.where(
                (line) =>
                    line.contains('event=storage.policy_mutation.degraded '),
              ),
              isEmpty,
            );
          },
        );
      }
    }
  }

  for (final invalid in <String, Object?>{
    'chat_retention_enabled': null,
    'chat_retention_period': null,
    'chat_retention_exclude_bookmarked': 'private-failure-content',
  }.entries) {
    test('incomplete or invalid legacy ${invalid.key} disables once', () async {
      await _expectDegradedMigration(invalid.key, invalid.value);
    });
  }
  for (final invalid in [-1, 5, 'private-failure-content', 1.5]) {
    test('invalid legacy period $invalid disables once', () async {
      await _expectDegradedMigration('chat_retention_period', invalid);
    });
  }
  test('invalid legacy enabled disables once', () async {
    await _expectDegradedMigration(
      'chat_retention_enabled',
      'private-failure-content',
    );
  });

  test('fresh preferences use defaults without a degraded migration', () async {
    final logs = captureServiceFailureLogs();
    final prefs = _InterruptedPreferences();
    prefs.values.clear();
    final container = _container(prefs);
    addTearDown(container.dispose);
    final policy = await container
        .read(chatRetentionSettingsProvider.notifier)
        .waitForLoad();
    expect(policy.settings.enabled, isFalse);
    expect(prefs.values[_policyKey], _record(false, 1, true));
    expect(
      logs.where(
        (line) => line.contains('event=storage.policy_mutation.degraded '),
      ),
      isEmpty,
    );
  });

  test('acknowledged complete policy survives restart', () async {
    final prefs = _InterruptedPreferences();
    final first = _container(prefs);
    final notifier = first.read(chatRetentionSettingsProvider.notifier);
    await notifier.fromJson({
      'enabled': true,
      'periodIndex': 4,
      'excludeBookmarked': true,
    });
    first.dispose();
    final second = _container(prefs);
    addTearDown(second.dispose);
    final restored = await second
        .read(chatRetentionSettingsProvider.notifier)
        .waitForLoad();
    expect(restored.settings.enabled, isTrue);
    expect(restored.settings.period, ChatRetentionPeriod.oneYear);
    expect(restored.settings.excludeBookmarked, isTrue);
  });

  for (final failure in ['false_ack', 'readback']) {
    test(
      'save $failure preserves previous complete policy after restart',
      () async {
        final logs = captureServiceFailureLogs();
        final prefs = _InterruptedPreferences();
        final first = _container(prefs);
        final notifier = first.read(chatRetentionSettingsProvider.notifier);
        await notifier.waitForLoad();
        prefs.failure = failure;
        await expectLater(
          notifier.fromJson({
            'enabled': true,
            'periodIndex': 4,
            'excludeBookmarked': true,
          }),
          throwsA(isA<ChatRetentionPolicyUnavailable>()),
        );
        first.dispose();
        prefs.failure = null;
        final second = _container(prefs);
        addTearDown(second.dispose);
        final restored = await second
            .read(chatRetentionSettingsProvider.notifier)
            .waitForLoad();
        expect(restored.settings.enabled, isFalse);
        expect(restored.settings.period, ChatRetentionPeriod.twentyFourHours);
        expect(restored.settings.excludeBookmarked, isFalse);
        await Future<void>.delayed(Duration.zero);
        expectServiceFailureLog(
          logs,
          event: 'storage.policy_mutation.degraded',
          source: 'chat_retention_provider',
        );
      },
    );
  }

  for (final record in [
    '{',
    '{}',
    _record(true, -1, false),
    _record(true, 5, false),
    _record(true, 1, false).replaceFirst('"version":1', '"version":2'),
    _record(true, 1, false).replaceFirst('"enabled":true', '"enabled":1'),
  ]) {
    test(
      'invalid policy refuses cleanup authority and reports failure: $record',
      () async {
        final logs = captureServiceFailureLogs();
        final prefs = _InterruptedPreferences();
        prefs.values[_policyKey] = record;
        prefs.values['chat_retention_enabled'] = true;
        final container = _container(prefs);
        addTearDown(container.dispose);
        final notifier = container.read(chatRetentionSettingsProvider.notifier);
        await expectLater(notifier.waitForLoad(), throwsA(anything));
        expect(notifier.toJson, throwsA(isA<ChatRetentionPolicyUnavailable>()));
        await Future<void>.delayed(Duration.zero);
        expectServiceFailureLog(
          logs,
          event: 'storage.chat_retention.failed',
          source: 'chat_retention_provider',
        );
      },
    );
  }

  for (final failure in ['false_ack', 'reload', 'readback']) {
    test('migration $failure refuses authority and reports failure', () async {
      final logs = captureServiceFailureLogs();
      final prefs = _InterruptedPreferences();
      prefs.values.remove(_policyKey);
      prefs.failure = failure;
      final container = _container(prefs);
      addTearDown(container.dispose);
      final notifier = container.read(chatRetentionSettingsProvider.notifier);
      await expectLater(notifier.waitForLoad(), throwsA(anything));
      expect(notifier.toJson, throwsA(isA<ChatRetentionPolicyUnavailable>()));
      await Future<void>.delayed(Duration.zero);
      expectServiceFailureLog(
        logs,
        event: 'storage.chat_retention.failed',
        source: 'chat_retention_provider',
      );
    });
  }
}

Future<void> _expectDegradedMigration(String key, Object? value) async {
  final logs = captureServiceFailureLogs();
  final prefs = _InterruptedPreferences();
  prefs.values.remove(_policyKey);
  prefs.values['chat_retention_enabled'] = true;
  if (value == null) {
    prefs.values.remove(key);
  } else {
    prefs.values[key] = value;
  }
  final first = _container(prefs);
  addTearDown(first.dispose);
  final policy = await first
      .read(chatRetentionSettingsProvider.notifier)
      .waitForLoad();
  expect(policy.settings.enabled, isFalse);
  final persisted = jsonDecode(prefs.values[_policyKey]! as String) as Map;
  expect(persisted['enabled'], isFalse);
  final second = _container(prefs);
  addTearDown(second.dispose);
  final restored = await second
      .read(chatRetentionSettingsProvider.notifier)
      .waitForLoad();
  expect(restored.settings.enabled, isFalse);
  final degraded = logs.where(
    (line) => line.contains('event=storage.policy_mutation.degraded '),
  );
  expect(degraded, hasLength(1));
  expect(degraded.single, contains('phase=migration'));
  expect(
    degraded.single,
    contains('reason=legacy_retention_incomplete_or_invalid'),
  );
  expect(logs.join('\n'), isNot(contains('private-failure-content')));
}

class _InterruptedPreferences implements SharedPreferences {
  final values = <String, Object>{
    _policyKey: _record(false, 0, false),
    'chat_retention_enabled': false,
    'chat_retention_period': 0,
    'chat_retention_exclude_bookmarked': false,
  };
  String? failure;
  bool interrupt = false;
  int writes = 0;
  @override
  Object? get(String key) => values[key];
  @override
  bool? getBool(String key) => values[key] as bool?;
  @override
  int? getInt(String key) => values[key] as int?;
  @override
  String? getString(String key) => values[key] as String?;
  Future<bool> _set(String key, Object value) async {
    if (interrupt && ++writes == 2) {
      throw StateError('synthetic interrupted save');
    }
    if (failure == 'false_ack') return false;
    if (failure != 'readback') values[key] = value;
    return true;
  }

  @override
  Future<bool> setBool(String key, bool value) => _set(key, value);
  @override
  Future<bool> setInt(String key, int value) => _set(key, value);
  @override
  Future<bool> setString(String key, String value) => _set(key, value);
  @override
  Future<void> reload() async {
    if (interrupt || failure == 'reload') {
      throw StateError('synthetic interrupted readback');
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
