// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/errors/exceptions.dart';
import '../../../core/local_data/local_data_identity.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../../../services/logging/log_event.dart';

final Provider<HermesMigrationStore> hermesMigrationStoreProvider =
    Provider<HermesMigrationStore>((ref) {
      final identity = ref.watch(localDataIdentityProvider);
      var active = true;
      ref.onDispose(() => active = false);
      return HermesMigrationStore(
        ref.watch(localDataPreferencesProvider(identity)),
        requireCurrent: () {
          if (!active ||
              !ref.mounted ||
              ref.read(localDataIdentityProvider) != identity ||
              ref.read(localDataPartitionAccessProvider) !=
                  LocalDataPartitionAccess.ready) {
            throw StateError('Migration preference owner retired');
          }
        },
        onChanged: () {
          if (ref.mounted) ref.invalidate(hermesMigrationsProvider);
        },
      );
    });

final hermesMigrationsProvider = FutureProvider<Map<String, String>>(
  (ref) => ref.watch(hermesMigrationStoreProvider).load(),
);

/// Advisory device-local provenance, never transport or identity authority.
/// Only a completed pairing reached through an explicitly chosen Simple row
/// records an association. It is neither synced nor exported in backups.
class HermesMigrationStore {
  HermesMigrationStore(
    this._preferences, {
    required this.requireCurrent,
    this.onChanged,
  });

  static const storageKey = 'hermes_migrations_v1';
  final Future<LocalDataPreferences> _preferences;
  final void Function() requireCurrent;
  final void Function()? onChanged;
  Future<void> _pending = Future.value();

  Map<String, String> _read(LocalDataPreferences preferences) {
    final raw = preferences.getString(storageKey);
    if (raw == null) return {};
    return Map<String, String>.from(jsonDecode(raw) as Map);
  }

  Future<Map<String, String>> load() async {
    final watch = Stopwatch()..start();
    _log(LogEvents.uiHermesMigrationPreferenceStarted, 'read', watch);
    try {
      final preferences = await _preferences;
      requireCurrent();
      final result = _read(preferences);
      _log(LogEvents.uiHermesMigrationPreferenceOk, 'read', watch);
      return result;
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.uiHermesMigrationPreferenceFailed,
        fields: {
          'action': LogValue.token('read'),
          'durationMs': LogValue.elapsed(watch.elapsed),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(
            AppErrorCode.hermesMigrationPreferenceFailed,
          ),
        },
      );
      rethrow;
    }
  }

  /// A failed advisory write cannot undo an already verified pairing. The
  /// explicit source still owns the immediate offer; a later list omits it.
  Future<void> record(String source, String encrypted) {
    final next = _pending.then((_) async {
      final watch = Stopwatch()..start();
      _log(LogEvents.uiHermesMigrationPreferenceStarted, 'write', watch);
      try {
        final preferences = await _preferences;
        requireCurrent();
        final rows = _read(preferences)..[source] = encrypted;
        if (source.isEmpty || encrypted.isEmpty || source == encrypted) {
          throw StateError('Invalid migration association');
        }
        if (!await preferences.setString(storageKey, jsonEncode(rows))) {
          throw StateError('Migration preference write refused');
        }
        requireCurrent();
        _log(LogEvents.uiHermesMigrationPreferenceOk, 'write', watch);
        onChanged?.call();
      } catch (error) {
        AppLogger.instance.event(
          LogEvents.uiHermesMigrationPreferenceFailed,
          fields: {
            'action': LogValue.token('write'),
            'durationMs': LogValue.elapsed(watch.elapsed),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(
              AppErrorCode.hermesMigrationPreferenceFailed,
            ),
          },
        );
      }
    });
    _pending = next;
    return next;
  }

  void _log(LogEvent event, String action, Stopwatch watch) {
    AppLogger.instance.event(
      event,
      fields: {
        'action': LogValue.token(action),
        'durationMs': LogValue.elapsed(watch.elapsed),
      },
    );
  }
}

void recordHermesMigrationRemoval(String action, {required String source}) {
  AppLogger.instance.event(
    LogEvents.uiHermesMigrationRemovalObserved,
    fields: {
      'action': LogValue.token(action),
      'source': LogValue.token(source),
    },
  );
}
