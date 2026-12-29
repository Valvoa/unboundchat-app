// SPDX-License-Identifier: MIT
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../bounded_postgrest.dart';

/// Account-scoped decryption attempt counting and lockout policy.
final class DecryptionLockout {
  DecryptionLockout({
    required SupabaseClient supabase,
    required String? Function() currentUserId,
    required void Function() requireOwnedAuthenticatedPartition,
    required Future<T> Function<T>(
      Future<T> Function() operation, {
      required String operationName,
      Duration? within,
    })
    boundedAuthWrite,
    required Duration Function() writeBudget,
  }) : _supabase = supabase,
       _currentUserId = currentUserId,
       _requireOwnedAuthenticatedPartition = requireOwnedAuthenticatedPartition,
       _boundedAuthWrite = boundedAuthWrite,
       _writeBudget = writeBudget;

  final SupabaseClient _supabase;
  final String? Function() _currentUserId;
  final void Function() _requireOwnedAuthenticatedPartition;
  final Future<T> Function<T>(
    Future<T> Function() operation, {
    required String operationName,
    Duration? within,
  })
  _boundedAuthWrite;
  final Duration Function() _writeBudget;

  /// Maximum allowed failed decryption attempts before lockout
  static const int maxDecryptionAttempts = 10;

  /// Get the current number of failed decryption attempts
  Future<int> getFailedDecryptionAttempts() async {
    final userId = _currentUserId();
    if (userId == null) return 0;
    _requireOwnedAuthenticatedPartition();

    try {
      final result = await _supabase
          .from('user_sync_profiles')
          .select('failed_decryption_attempts')
          .eq('id', userId)
          .maybeSingle();

      if (result == null) return 0;
      return (result['failed_decryption_attempts'] as int?) ?? 0;
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.syncDecryptionAttemptDegraded,
        fields: {'stage': LogValue.token('count_read')},
        error: e,
      );
      return 0;
    }
  }

  /// Increment failed decryption attempts counter.
  /// Returns the server-clamped count.
  Future<int> incrementFailedDecryptionAttempts() async {
    final userId = _currentUserId();
    if (userId == null) return 0;
    _requireOwnedAuthenticatedPartition();

    try {
      final result = await _boundedAuthWrite(
        () => _supabase.rpc('increment_own_failed_decryption_attempts'),
        operationName: 'increment_failed_decryption_attempts',
        // Lockout feedback is interactive; preserve the prior five-second cap.
        within: _writeBudget(),
      );
      final newCount = result is int
          ? result
          : result is num
          ? result.toInt()
          : await getFailedDecryptionAttempts();

      AppLogger.instance.event(
        LogEvents.syncDecryptionAttemptObserved,
        fields: {
          'attempt': LogValue.count(newCount),
          'maxAttempts': LogValue.count(maxDecryptionAttempts),
        },
      );

      return newCount;
    } on BoundedRemoteTimeout {
      // The non-idempotent increment may already have committed. A manual
      // fallback could consume another attempt, so surface the unknown result.
      rethrow;
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.syncDecryptionAttemptDegraded,
        fields: {'stage': LogValue.token('increment_fallback')},
        error: e,
      );

      try {
        final current = await getFailedDecryptionAttempts();
        final newCount = (current + 1).clamp(0, maxDecryptionAttempts).toInt();

        await _supabase
            .from('user_sync_profiles')
            .update({'failed_decryption_attempts': newCount})
            .eq('id', userId);

        return newCount;
      } catch (fallbackError) {
        AppLogger.instance.event(
          LogEvents.syncDecryptionAttemptFailed,
          fields: {'stage': LogValue.token('increment_fallback')},
          error: fallbackError,
          localErrorDetail: true,
        );
        return 0;
      }
    }
  }

  /// Reset failed decryption attempts counter (call after successful decryption)
  Future<void> resetFailedDecryptionAttempts() async {
    final userId = _currentUserId();
    if (userId == null) return;
    _requireOwnedAuthenticatedPartition();

    try {
      await _boundedAuthWrite(
        () => _supabase.rpc('reset_own_failed_decryption_attempts'),
        operationName: 'reset_failed_decryption_attempts',
        // Successful unlock should acknowledge promptly; keep the old cap.
        within: _writeBudget(),
      );

      AppLogger.instance.event(
        LogEvents.syncDecryptionAttemptOk,
        fields: {'stage': LogValue.token('reset')},
      );
    } on BoundedRemoteTimeout {
      // The reset may already have committed. Do not issue a compensating
      // profile write based only on a lost acknowledgement.
      rethrow;
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.syncDecryptionAttemptDegraded,
        fields: {'stage': LogValue.token('reset_fallback')},
        error: e,
      );
      try {
        await _supabase
            .from('user_sync_profiles')
            .update({'failed_decryption_attempts': 0})
            .eq('id', userId);
      } catch (fallbackError) {
        AppLogger.instance.event(
          LogEvents.syncDecryptionAttemptDegraded,
          fields: {'stage': LogValue.token('reset_fallback_failed')},
          error: fallbackError,
        );
      }
    }
  }

  /// Check if user is locked out from decryption attempts
  Future<bool> isLockedOut() async {
    final attempts = await getFailedDecryptionAttempts();
    return attempts >= maxDecryptionAttempts;
  }
}
