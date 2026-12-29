// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/config/agent_test_config.dart';
import '../../core/config/supabase_providers.dart';
import '../../core/utils/log_ref.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../sync/sync_auth_service.dart';
import 'session_logger.dart';

/// Tracks which Supabase rows the agent-test session created so that
/// `app.cleanupRemoteState` (and `app.stop`) can wipe them deterministically
/// every run.
///
/// Replaces the v1 best-effort acknowledgement that just printed the list
/// of tracked IDs without doing anything with them.
///
/// Two tracking modes coexist:
///
/// 1. **Account-tracked** — when the session created an anon account via
///    `app.createAnonAccount`, the tracker remembers the userId. On flush
///    it calls `SyncAuthService.wipeAllRemoteData()` (the same path the
///    real "delete sync data" UI uses) which deletes attachments →
///    messages → conversations → folders → profile in dependency order.
/// 2. **Per-row legacy** — for sessions that didn't create an account but
///    still produced rows tracked via [trackRow] (kept for forward
///    compat), it iterates the ledger and runs targeted deletes.
///
/// Either mode confirms by re-querying after the delete and reports
/// `verified: true` only if the post-delete count is zero.
class RemoteCleanupTracker {
  RemoteCleanupTracker._() : _testing = false;

  @visibleForTesting
  RemoteCleanupTracker.forTesting(
    String? trackedUserId, {
    SupabaseClient? client,
  }) : _trackedUserId = trackedUserId,
       _testClient = client,
       _testing = true;

  final bool _testing;
  SupabaseClient? _testClient;

  static final RemoteCleanupTracker instance = RemoteCleanupTracker._();

  /// Live SessionLogger to attach cleanup summary results to. Set by
  /// `_agentTestMain` after construction so the previously-singleton
  /// `SessionLogger.instance.setRemoteCleanupSummary` calls have a
  /// concrete target. Null in non-agent-test contexts (this whole
  /// tracker is debug-only and exempt from the provider migration; the
  /// session logger reference is wired in explicitly).
  SessionLogger? _sessionLogger;

  /// Inject the session logger from the agent-test boot path.
  void attachSessionLogger(SessionLogger logger) {
    _sessionLogger = logger;
  }

  /// userId of the anon account created during this session, or null if
  /// no account was created via the harness.
  String? _trackedUserId;

  /// Per-resource ledger. Keys are sync table names ('sync_conversations',
  /// 'sync_messages', 'sync_folders', 'sync_attachments'); values are the
  /// (encrypted-row) IDs the harness saw flow up through `SyncService`
  /// pushes during the session.
  final Map<String, Set<String>> _rowLedger = <String, Set<String>>{};

  /// True if anything has been tracked this session — used by `app.stop`
  /// to decide whether to auto-flush.
  bool get hasAnythingToCleanUp =>
      _trackedUserId != null || _rowLedger.values.any((s) => s.isNotEmpty);

  /// Was [flush] already run this session? Prevents redundant flushes
  /// when both `app.cleanupRemoteState` and `app.stop` would call it.
  bool _flushed = false;
  Future<Map<String, dynamic>>? _inFlight;
  int _revision = 0;
  bool get hasBeenFlushed => _flushed;

  /// Mark the anon account user as the primary cleanup target. Called
  /// from `AccountLifecycleHandler.createAnonAccount` /
  /// `signInWithRecoveryPhrase`.
  void markAccountTracked(String userId) {
    if (!AgentTestConfig.isActive && !_testing) return;
    _trackedUserId = userId;
    _flushed = false;
    _revision++;
    AppLogger.instance.event(
      LogEvents.toolsHarnessTrace,
      fields: {
        'operation': LogValue.token('remote_cleanup'),
        'phase': LogValue.token('account_tracked'),
        'userRef': LogValue.ref(LogRef.uuid(userId)),
      },
    );
  }

  /// Drop the account-tracked marker (e.g. after `deleteAccount` already
  /// wiped, so `app.stop` doesn't try to re-wipe a tombstoned account).
  void clearAccount() {
    _trackedUserId = null;
    _flushed = _rowLedger.values.every((ids) => ids.isEmpty);
    _revision++;
  }

  /// Lightweight ledger entry for legacy code paths that push rows
  /// without going through `createAnonAccount` first. Currently unused;
  /// reserved for future SyncService instrumentation.
  void trackRow({required String resource, required String syncId}) {
    if (!AgentTestConfig.isActive && !_testing) return;
    _rowLedger.putIfAbsent(resource, () => <String>{}).add(syncId);
    _flushed = false;
    _revision++;
  }

  /// Wipe everything this session created and verify the wipe.
  ///
  /// Returns a JSON-friendly summary suitable for embedding in
  /// `manifest.remoteCleanup`.
  Future<Map<String, dynamic>> flush({required SyncAuthService auth}) {
    return _inFlight ??= _flush(auth).whenComplete(() => _inFlight = null);
  }

  Future<Map<String, dynamic>> _flush(SyncAuthService auth) async {
    if (_flushed) {
      return _sessionLogger?.remoteCleanupSummary ??
          {'attempted': false, 'reason': 'already_flushed'};
    }
    final revision = _revision;
    final userId = _trackedUserId;
    if (!hasAnythingToCleanUp) {
      return {'attempted': false, 'reason': 'nothing_tracked'};
    }
    var summary = userId != null
        ? await _flushAccount(auth: auth, userId: userId)
        : await _flushLegacyRows();
    if (revision != _revision) {
      AppLogger.instance.event(
        LogEvents.toolsHarnessDegraded,
        fields: {
          'operation': LogValue.token('remote_cleanup'),
          'phase': LogValue.token('tracking_changed'),
        },
        error: StateError('Cleanup target changed'),
      );
      summary = {...summary, 'verified': false};
    }
    _sessionLogger?.setRemoteCleanupSummary(summary);
    if (summary['succeeded'] == true && summary['verified'] == true) {
      _flushed = true;
      _rowLedger.clear();
      _sessionLogger?.clearTrackedRemoteIds();
    }
    return summary;
  }

  Future<Map<String, dynamic>> _flushAccount({
    required SyncAuthService auth,
    required String userId,
  }) async {
    AppLogger.instance.event(
      LogEvents.toolsHarnessTrace,
      fields: {
        'operation': LogValue.token('remote_cleanup'),
        'phase': LogValue.token('account_flush'),
        'userRef': LogValue.ref(LogRef.uuid(userId)),
      },
    );

    final wipe = await auth.wipeAllRemoteData(expectedUserId: userId);
    final deletedCounts = <String, int>{
      'conversations': wipe.conversationsDeleted,
      'messages': wipe.messagesDeleted,
      'attachments': wipe.attachmentsDeleted,
      if (wipe.success) 'profile': 1,
    };

    final verified = wipe.success && auth.userId == userId
        ? await _verifyAccountWipe(userId) && auth.userId == userId
        : false;
    final summary = <String, dynamic>{
      'attempted': true,
      'mode': 'account',
      'succeeded': wipe.success,
      'deletedCounts': deletedCounts,
      'verified': verified,
      if (wipe.error != null) 'error': wipe.error,
    };

    AppLogger.instance.event(
      verified ? LogEvents.toolsHarnessOk : LogEvents.toolsHarnessDegraded,
      fields: {
        'operation': LogValue.token('remote_cleanup'),
        'phase': LogValue.token('account_flush_complete'),
        'succeeded': LogValue.flag(wipe.success),
        'verified': LogValue.flag(verified),
      },
    );
    return summary;
  }

  Future<bool> _verifyAccountWipe(String userId) async {
    try {
      final client = _testClient ?? backendClient();
      // Sample one residual row from each resource. Any non-empty result
      // means the wipe was incomplete.
      Future<bool> hasRows(String table) async {
        try {
          final result = await client
              .from(table)
              .select('id')
              .eq('user_id', userId)
              .limit(1);
          return (result as List).isNotEmpty;
        } catch (e) {
          AppLogger.instance.event(
            LogEvents.toolsHarnessDegraded,
            fields: {
              'operation': LogValue.token('remote_cleanup_verify'),
              'tableName': LogValue.token(table),
            },
            error: e,
            localErrorDetail: true,
          );
          // Treat unknown query failures as "unverified" rather than
          // claim success we can't prove.
          return true;
        }
      }

      final residual = await Future.wait([
        hasRows('sync_conversations'),
        hasRows('sync_messages'),
        hasRows('sync_attachments'),
        hasRows('sync_folders'),
      ]);
      if (residual.any((r) => r)) return false;

      // Profile must be marked deleted (the existing wipe path sets
      // is_deleted=true). If the row is missing entirely that's also fine.
      try {
        final profile = await client
            .from('user_sync_profiles')
            .select('is_deleted')
            .eq('id', userId)
            .maybeSingle();
        if (profile == null) return true;
        return profile['is_deleted'] == true;
      } catch (e) {
        AppLogger.instance.event(
          LogEvents.toolsHarnessDegraded,
          fields: {
            'operation': LogValue.token('remote_cleanup_verify'),
            'phase': LogValue.token('profile'),
          },
          error: e,
        );
        return false;
      }
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.toolsHarnessDegraded,
        fields: {
          'operation': LogValue.token('remote_cleanup_verify'),
          'phase': LogValue.token('account'),
        },
        error: e,
      );
      return false;
    }
  }

  Future<Map<String, dynamic>> _flushLegacyRows() async {
    final client = _testClient ?? backendClient();
    final deletedCounts = <String, int>{};
    var anyFailed = false;

    final entries = _rowLedger.entries
        .map((e) => MapEntry(e.key, e.value.toList()))
        .toList();
    for (final entry in entries) {
      final table = entry.key;
      final ids = entry.value;
      if (ids.isEmpty) continue;
      try {
        final result = await client
            .from(table)
            .delete()
            .inFilter('id', ids)
            .select('id');
        deletedCounts[table] = (result as List).length;
        final remaining = await client
            .from(table)
            .select('id')
            .inFilter('id', ids)
            .limit(1);
        if ((remaining as List).isNotEmpty) anyFailed = true;
      } catch (e) {
        anyFailed = true;
        AppLogger.instance.event(
          LogEvents.toolsHarnessDegraded,
          fields: {
            'operation': LogValue.token('remote_cleanup_legacy'),
            'tableName': LogValue.token(table),
          },
          error: e,
          localErrorDetail: true,
        );
      }
    }

    final summary = <String, dynamic>{
      'attempted': true,
      'mode': 'legacy_rows',
      'succeeded': !anyFailed,
      'deletedCounts': deletedCounts,
      'verified': !anyFailed,
    };
    AppLogger.instance.event(
      anyFailed ? LogEvents.toolsHarnessDegraded : LogEvents.toolsHarnessOk,
      fields: {
        'operation': LogValue.token('remote_cleanup_legacy'),
        'verified': LogValue.flag(!anyFailed),
      },
      error: anyFailed ? StateError('Remote cleanup unconfirmed') : null,
    );
    return summary;
  }

  /// Reset the tracker between sessions (called from `_agentTestMain`
  /// next run if the singleton is reused).
  void reset() {
    _trackedUserId = null;
    _rowLedger.clear();
    _flushed = false;
    _revision++;
  }
}
