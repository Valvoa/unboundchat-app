// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/database/database_provider.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../core/local_data/local_data_partition_controller.dart';

import '../../features/chat/presentation/providers/chat_providers.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../sync/sync_health_monitor.dart';
import '../sync/sync_providers.dart';
import 'chat_retention_provider.dart';
import 'restored_chats_hold.dart';

/// Executes scheduled cleanup of inactive conversations.
///
/// Reads policy from [chatRetentionSettingsProvider] (enabled flag,
/// retention period, bookmark-exclusion toggle) and asks the
/// conversation repository to delete conversations older than the
/// cutoff. Returns the deletion count so callers can surface it.
///
/// A no-op when retention is disabled — callers can invoke
/// [executeCleanup] freely without guarding. Soft-deletes via the
/// repository so deletions propagate through sync rather than vanishing
/// locally.
class ChatRetentionService {
  final Ref _ref;
  final DateTime Function() _now;
  Future<int>? _cleanup;

  ChatRetentionService(this._ref, {DateTime Function() now = DateTime.now})
    : _now = now;

  /// Execute cleanup based on current retention settings
  /// Returns the number of conversations deleted
  Future<int> executeCleanup() => _joinCleanup(null);

  Future<int> _joinCleanup(ChatRetentionPolicySnapshot? checked) {
    final existing = _cleanup;
    if (existing != null) return existing;
    late final Future<int> pending;
    pending = _executeCleanup(checked).whenComplete(() {
      if (identical(_cleanup, pending)) _cleanup = null;
    });
    _cleanup = pending;
    return pending;
  }

  /// Runs the automatic cleanup of an app start.
  ///
  /// The delete propagates through sync, so a device signed in to Cloud Sync
  /// first waits for a sync that succeeds after this call: its local rows may
  /// be stale, and an earlier success may belong to a previous account. It
  /// deletes nothing when no sync succeeds (offline, locked) or the account
  /// changes first. Chats restored from a backup first wait a full period, see
  /// [RestoredChatsHold]. [executeCleanup] stays immediate for the user's own
  /// action.
  Future<int> executeStartupCleanup() async {
    if (!_ref.mounted) throw const ChatRetentionPolicyUnavailable();
    final policy = await _ref
        .read(chatRetentionSettingsProvider.notifier)
        .waitForLoad();
    if (!_ref.mounted) throw const ChatRetentionPolicyUnavailable();
    if (policy.settings.enabled &&
        _ref.read(isSyncAuthenticatedProvider) &&
        !await _syncSucceeds(policy.identity)) {
      return 0;
    }
    // Reloads the policy: the awaited pull can replace the synced setting. The
    // cleanup then runs under this same policy or not at all, so a rule that
    // arrives after the check cannot skip the wait.
    final checked = await _ref
        .read(chatRetentionSettingsProvider.notifier)
        .waitForLoad();
    if (!_ref.mounted) throw const ChatRetentionPolicyUnavailable();
    if (await _restoredChatsWait(checked)) return 0;
    return _joinCleanup(checked);
  }

  /// Whether restored chats still wait under the rule of [policy].
  Future<bool> _restoredChatsWait(ChatRetentionPolicySnapshot policy) async {
    if (!policy.settings.enabled) return false;
    try {
      final wait = await RestoredChatsHold.isActive(
        _ref.read(databaseProvider),
        policy.settings.period.duration,
        _now(),
        requireCurrent: policy.requireCurrent,
      );
      if (wait) {
        AppLogger.instance.event(
          LogEvents.storageChatRetentionTrace,
          fields: {'reason': LogValue.token('restored_chats_wait')},
        );
      }
      return wait;
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.storageChatRetentionFailed,
        fields: {
          'phase': LogValue.token('restored_chats_wait'),
          'errorRuntimeType': LogValue.errorType(error),
        },
      );
      rethrow;
    }
  }

  /// Whether a sync succeeds while [identity] is still the active account.
  Future<bool> _syncSucceeds(LocalDataIdentity identity) async {
    final monitor = _ref.read(syncHealthMonitorProvider);
    final earlier = monitor.getSnapshot().lastSuccessfulSync;
    AppLogger.instance.event(
      LogEvents.storageChatRetentionTrace,
      fields: {'reason': LogValue.token('awaiting_sync')},
    );
    final outcome = Completer<bool>();
    void end(bool synced) {
      if (!outcome.isCompleted) outcome.complete(synced);
    }

    // The stream closes when the provider container is disposed.
    final health = monitor.healthStream.listen((snapshot) {
      final success = snapshot.lastSuccessfulSync;
      if (success != null && success != earlier) end(true);
    }, onDone: () => end(false));
    final account = _ref.listen(localDataIdentityProvider, (_, active) {
      if (active != identity) end(false);
    });
    try {
      return await outcome.future;
    } finally {
      account.close();
      await health.cancel();
    }
  }

  Future<int> _executeCleanup(ChatRetentionPolicySnapshot? checked) async {
    if (!_ref.mounted) throw const ChatRetentionPolicyUnavailable();
    final notifier = _ref.read(chatRetentionSettingsProvider.notifier);
    final policy = checked ?? await notifier.waitForLoad();
    policy.requireCurrent();
    if (!_ref.mounted) throw const ChatRetentionPolicyUnavailable();
    final settings = policy.settings;
    if (!settings.enabled) {
      AppLogger.instance.event(
        LogEvents.storageChatRetentionTrace,
        fields: {'reason': LogValue.token('disabled')},
      );
      return 0;
    }
    final repository = _ref.read(conversationRepositoryProvider);
    final admission = _ref.read(localDataWorkAdmissionBarrierProvider);
    final settled = Completer<void>();
    final lease = admission.acquire(policy.identity);
    late final void Function() remove;
    try {
      remove = admission.addCloseHook(() => settled.future);
    } finally {
      lease.release();
    }
    try {
      policy.requireCurrent();
      AppLogger.instance.event(
        LogEvents.storageChatRetentionStarted,
        fields: {
          'period': LogValue.name(settings.period),
          'excludeBookmarked': LogValue.flag(settings.excludeBookmarked),
        },
      );
      final deletedCount = await repository.deleteInactiveConversations(
        olderThan: settings.cutoffDate,
        excludeBookmarked: settings.excludeBookmarked,
        cleanupIsCurrent: () => policy.isCurrent,
      );
      if (deletedCount > 0) {
        await notifier.recordCleanup(policy, DateTime.now());
        policy.requireCurrent();
        if (!_ref.mounted) throw const ChatRetentionPolicyUnavailable();
        _ref.invalidate(conversationsProvider);
        AppLogger.instance.event(
          LogEvents.storageChatRetentionOk,
          fields: {'deletedCount': LogValue.count(deletedCount)},
        );
      } else {
        AppLogger.instance.event(
          LogEvents.storageChatRetentionTrace,
          fields: {'reason': LogValue.token('nothing_to_delete')},
        );
      }
      return deletedCount;
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.storageChatRetentionFailed,
        fields: {
          'phase': LogValue.token('cleanup'),
          'errorRuntimeType': LogValue.errorType(error),
        },
      );
      rethrow;
    } finally {
      // Account replacement joins actual SQL and byte effects; the registration
      // lease was released before those waits. Failed callers retain their error.
      settled.complete();
      remove();
    }
  }

  /// Count how many conversations would be deleted with current settings
  Future<int> countPendingCleanup() async {
    if (!_ref.mounted) throw const ChatRetentionPolicyUnavailable();
    final policy = await _ref
        .read(chatRetentionSettingsProvider.notifier)
        .waitForLoad();
    policy.requireCurrent();
    if (!_ref.mounted) throw const ChatRetentionPolicyUnavailable();
    final settings = policy.settings;

    if (!settings.enabled) {
      return 0;
    }

    try {
      final repository = _ref.read(conversationRepositoryProvider);
      final count = await repository.countInactiveConversations(
        olderThan: settings.cutoffDate,
        excludeBookmarked: settings.excludeBookmarked,
      );
      policy.requireCurrent();
      return count;
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.storageChatRetentionCountFailed,
        fields: {'scope': LogValue.token('pending')},
        error: e,
        localErrorDetail: true,
      );
      rethrow;
    }
  }

  /// Count empty conversations for a specific period (for preview)
  Future<int> countForPeriod(
    ChatRetentionPeriod period,
    bool excludeBookmarked,
  ) async {
    try {
      final repository = _ref.read(conversationRepositoryProvider);
      final cutoffDate = DateTime.now().subtract(period.duration);
      return await repository.countInactiveConversations(
        olderThan: cutoffDate,
        excludeBookmarked: excludeBookmarked,
      );
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.storageChatRetentionCountFailed,
        fields: {'scope': LogValue.token('period')},
        error: e,
        localErrorDetail: true,
      );
      return 0;
    }
  }
}

/// Provider for chat retention service
final chatRetentionServiceProvider = Provider<ChatRetentionService>((ref) {
  return ChatRetentionService(ref);
});
