// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart';

import '../../core/async/bounded.dart';
import '../../core/database/database.dart';
import '../../core/database/tables.dart';
import '../../core/errors/exceptions.dart';
import '../../core/utils/log_ref.dart';
import 'conversation_icon_classifier.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../../features/chat/domain/conversation_icon_choice.dart';

part 'hermes_icon_backfill.dart';

enum _IconAssignmentOutcome { assigned, skippedManual, cancelled, failed }

/// Background title-to-icon writes owned by one Hermes repository lifetime.
/// Rechecks both the saved title and manual ownership after the lazy load.
final class HermesTitleIcons {
  HermesTitleIcons(this._db, this._classifier, this._workZone, this._isCurrent);
  final AppDatabase _db;
  final ConversationIconClassifier _classifier;
  final Zone _workZone;
  final bool Function() _isCurrent;
  final _pending = <Future<_IconAssignmentOutcome>>{};
  final _epochs = <int, int>{};
  var _nextEpoch = 0;
  Future<void>? _backfill;

  /// Leave the transaction zone before doing any asynchronous model work.
  /// A rolled-back title cannot pass the committed-row check below.
  void schedule(int id, String title) => unawaited(_schedule(id, title));

  Future<_IconAssignmentOutcome> _schedule(
    int id,
    String title, {
    bool onlyIfMissing = false,
    bool Function()? callerIsCurrent,
  }) {
    final epoch = ++_nextEpoch;
    _epochs[id] = epoch;
    return _workZone.run(() {
      final work = Future<_IconAssignmentOutcome>.microtask(
        () => _update(
          id,
          title,
          epoch,
          onlyIfMissing: onlyIfMissing,
          callerIsCurrent: callerIsCurrent,
        ),
      );
      _pending.add(work);
      runDetachedAction(
        event: LogEvents.modelIconClassifierPersistTimedOut,
        fields: {
          'conversationId': LogValue.ref(LogRef.rowId(id)),
          'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
        },
        action: () async {
          try {
            await work;
          } finally {
            _pending.remove(work);
            if (_epochs[id] == epoch) _epochs.remove(id);
          }
        },
      );
      return work;
    });
  }

  /// Runs once for this owner, with a durable receipt for subsequent owners.
  Future<void> backfill({bool Function()? callerIsCurrent}) =>
      _backfill ??= _workZone.run<Future<void>>(
        () => Future<void>.microtask(() => _runBackfill(callerIsCurrent)),
      );

  Future<void> settle() async {
    await _backfill;
    while (_pending.isNotEmpty) {
      await Future.wait(List.of(_pending));
    }
  }

  Future<Conversation?> _read(int id) => (_db.select(
    _db.conversations,
  )..where((t) => t.id.equals(id))).getSingleOrNull();

  Future<_IconAssignmentOutcome> _update(
    int id,
    String title,
    int epoch, {
    required bool onlyIfMissing,
    bool Function()? callerIsCurrent,
  }) async {
    bool current() => _isCurrent() && (callerIsCurrent?.call() ?? true);
    final watch = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.modelIconClassifierPersistStarted,
      fields: {'conversationId': LogValue.ref(LogRef.rowId(id))},
    );
    void cancelled() => AppLogger.instance.event(
      LogEvents.modelIconClassifierPersistCancelled,
      fields: {
        'conversationId': LogValue.ref(LogRef.rowId(id)),
        'elapsedMs': LogValue.elapsed(watch.elapsed),
      },
    );
    try {
      if (!current() || _epochs[id] != epoch) {
        cancelled();
        return _IconAssignmentOutcome.cancelled;
      }
      final before = await _read(id);
      if (!current() ||
          before == null ||
          before.isDeleted ||
          before.title != title ||
          before.kind != ConversationKind.hermesRelay) {
        cancelled();
        return _IconAssignmentOutcome.cancelled;
      }
      if (onlyIfMissing && before.emoji?.isNotEmpty == true) {
        return _IconAssignmentOutcome.skippedManual;
      }
      final icon = await _classifier.choose(title, source: IconSource.hermes);
      final saved = await _db.transaction(() async {
        if (!current() || _epochs[id] != epoch) {
          return (saved: false, manual: false);
        }
        final row = await _read(id);
        if (!current() ||
            _epochs[id] != epoch ||
            row == null ||
            row.isDeleted ||
            row.title != title ||
            row.kind != ConversationKind.hermesRelay ||
            row.createdAt != before.createdAt) {
          return (saved: false, manual: false);
        }
        final manual = ConversationIconChoice.isManual(row.emoji);
        if (onlyIfMissing && row.emoji?.isNotEmpty == true) {
          return (saved: true, manual: true);
        }
        final choice = ConversationIconChoice.applyAutomatic(row.emoji, icon);
        if (row.emoji != choice) {
          await (_db.update(_db.conversations)..where((t) => t.id.equals(id)))
              .write(ConversationsCompanion(emoji: Value(choice)));
          // Account departure can occur while SQLite is executing the write.
          // Throw inside the transaction so its old-owner update rolls back.
          if (!current()) throw StateError('Icon owner retired');
        }
        return (saved: true, manual: manual);
      });
      if (!saved.saved) {
        cancelled();
        return _IconAssignmentOutcome.cancelled;
      }
      AppLogger.instance.event(
        LogEvents.modelIconClassifierPersistOk,
        fields: {
          'manual': LogValue.flag(saved.manual),
          'conversationId': LogValue.ref(LogRef.rowId(id)),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
      );
      return onlyIfMissing && saved.manual
          ? _IconAssignmentOutcome.skippedManual
          : _IconAssignmentOutcome.assigned;
    } catch (error) {
      final ownerCurrent = current();
      AppLogger.instance.event(
        ownerCurrent
            ? LogEvents.modelIconClassifierPersistFailed
            : LogEvents.modelIconClassifierPersistCancelled,
        fields: {
          'conversationId': LogValue.ref(LogRef.rowId(id)),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(
            ownerCurrent
                ? AppErrorCode.asyncReadFailed
                : AppErrorCode.localDataWorkAdmissionBlocked,
          ),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
      );
      return ownerCurrent
          ? _IconAssignmentOutcome.failed
          : _IconAssignmentOutcome.cancelled;
    }
  }
}
