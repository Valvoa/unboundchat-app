// SPDX-License-Identifier: MIT
import 'dart:ui' show Brightness;

import '../errors/exceptions.dart';
import '../../services/logging/app_logger.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_fields.dart';

/// Portable theme encoding. The version belongs to the key, so a mode never
/// depends on a separately persisted migration marker.
abstract final class ThemePreferenceFormat {
  static Future<void> _pending = Future<void>.value();

  /// Order theme writes and backup preference snapshots around the shared
  /// plugin cache. The caller owns the returned error; later work still runs.
  static Future<T> serialize<T>(Future<T> Function() action) {
    final result = _pending.then((_) => action());
    _pending = result.then<void>(
      (_) {},
      // Only release the queue. The original result still reports the failure
      // to its caller, which owns diagnostics and rollback.
      onError: (Object error, StackTrace stackTrace) {
        AppLogger.instance.event(
          LogEvents.uiAsyncDependencyDegraded,
          fields: {
            'entityKind': LogValue.token('theme_preference_queue'),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
          },
          error: error,
        );
      },
    );
    return result;
  }

  /// Canonical preference and portable-backup format identifier.
  static const key = 'theme_mode_v3';

  /// Earlier enum index, retained unchanged for migration compatibility.
  static const legacyKey = 'theme_mode';

  /// Distinguishes the two historical integer encodings when explicitly saved.
  static const legacyMarker = 'theme_mode_migrated_v2';

  /// Legacy carrier accepted by backup readers before System was introduced.
  static const systemCarrierIndex = 2;

  /// Whether a value is a recognized canonical mode.
  static bool isValid(Object? value) =>
      value == 'light' || value == 'dark' || value == 'system';

  /// Keep System backups readable by old builds while preserving its meaning
  /// for new builds. The carrier keys are never restored to local preferences.
  static Map<String, Object> toBackup(
    String mode,
    Brightness platformBrightness,
  ) {
    if (!isValid(mode)) throw const FormatException('Invalid theme format');
    if (mode != 'system') return {key: mode};
    return {
      key: platformBrightness == Brightness.dark ? 'dark' : 'light',
      legacyKey: systemCarrierIndex,
      legacyMarker: true,
    };
  }

  /// Decode destination preferences, whose legacy marker is locally meaningful.
  static String read(Object? value, Object? legacy, Object? migrated) {
    if (value != null) {
      if (!isValid(value)) throw const FormatException('Invalid theme format');
      return value as String;
    }
    if (legacy == null) return 'dark';
    if (legacy is! int || migrated != null && migrated is! bool) {
      throw const FormatException('Invalid legacy theme format');
    }
    return migrated == true
        ? (legacy <= 0 ? 'light' : 'dark')
        : (legacy == 1 ? 'light' : 'dark');
  }

  /// An unmarked archive index is ambiguous: both enum formats used 0 and 1.
  /// Never infer the archive's format from the destination's migration marker.
  static String? fromBackup(Map<String, dynamic> preferences) {
    final value = preferences[key];
    if (value != null) {
      final mode = read(value, null, null);
      if (preferences[legacyKey] == systemCarrierIndex &&
          preferences[legacyMarker] == true) {
        return 'system';
      }
      return mode;
    }
    if (!preferences.containsKey(legacyKey) ||
        !preferences.containsKey(legacyMarker)) {
      return null;
    }
    return read(null, preferences[legacyKey], preferences[legacyMarker]);
  }
}
