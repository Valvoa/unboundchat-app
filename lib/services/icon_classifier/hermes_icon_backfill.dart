// SPDX-License-Identifier: MIT
part of 'hermes_title_icons.dart';

const _backfillMarker = 'hermes_icon_backfill_v1';
const _backfillBatchSize = 25;

extension on HermesTitleIcons {
  Future<void> _runBackfill(bool Function()? callerIsCurrent) async {
    bool ownerCurrent() => _isCurrent() && (callerIsCurrent?.call() ?? true);
    final watch = Stopwatch()..start();
    var candidates = 0;
    var assigned = 0;
    var skippedManual = 0;
    var skipped = 0;
    var failed = 0;
    Map<String, LogValue> counts() => {
      'candidates': LogValue.count(candidates),
      'assigned': LogValue.count(assigned),
      'skippedManual': LogValue.count(skippedManual),
      'skipped': LogValue.count(skipped),
      'failed': LogValue.count(failed),
      'elapsedMs': LogValue.elapsed(watch.elapsed),
    };
    bool current() {
      if (ownerCurrent()) return true;
      AppLogger.instance.event(
        LogEvents.modelIconClassifierBackfillCancelled,
        fields: counts(),
      );
      return false;
    }

    try {
      if (!current()) return;
      final version = await _classifier.modelVersion;
      if (!current()) return;
      final marker = await (_db.select(
        _db.syncState,
      )..where((t) => t.entityType.equals(_backfillMarker))).getSingleOrNull();
      if (!current()) return;
      if (version != null && marker?.lastSyncCursor == version) return;

      final table = _db.conversations;
      Expression<bool> missing() =>
          table.kind.equalsValue(ConversationKind.hermesRelay) &
          table.isDeleted.equals(false) &
          (table.emoji.isNull() | table.emoji.equals(''));
      final count = table.id.count();
      final maximum = table.id.max();
      final bounds =
          await (_db.selectOnly(table)
                ..addColumns([count, maximum])
                ..where(missing()))
              .getSingle();
      if (!current()) return;
      candidates = bounds.read(count)!;
      final highWater = bounds.read(maximum) ?? 0;
      AppLogger.instance.event(
        LogEvents.modelIconClassifierBackfillStarted,
        fields: counts(),
      );
      if (version == null) {
        failed = candidates;
        throw StateError('Icon model unavailable');
      }

      // A captured high watermark bounds this launch even as new chats arrive.
      // Keyset pages never hydrate the owner's complete conversation history.
      var cursor = 0;
      while (cursor < highWater) {
        if (!current()) return;
        final batch =
            await (_db.select(table)
                  ..where(
                    (t) =>
                        missing() &
                        t.id.isBiggerThanValue(cursor) &
                        t.id.isSmallerOrEqualValue(highWater),
                  )
                  ..orderBy([(t) => OrderingTerm.asc(t.id)])
                  ..limit(_backfillBatchSize))
                .get();
        if (!current()) return;
        if (batch.isEmpty) break;
        for (final row in batch) {
          if (!current()) return;
          final outcome = await _schedule(
            row.id,
            row.title,
            onlyIfMissing: true,
            callerIsCurrent: callerIsCurrent,
          );
          if (!current()) return;
          switch (outcome) {
            case _IconAssignmentOutcome.assigned:
              assigned++;
            case _IconAssignmentOutcome.skippedManual:
              skippedManual++;
            case _IconAssignmentOutcome.cancelled:
              skipped++;
            case _IconAssignmentOutcome.failed:
              failed++;
          }
        }
        cursor = batch.last.id;
        AppLogger.instance.event(
          LogEvents.modelIconClassifierBackfillProgress,
          fields: {...counts(), 'batchCount': LogValue.count(batch.length)},
        );
        // Let foreground work run between small, sequential batches.
        await Future<void>.delayed(Duration.zero);
      }
      if (!current()) return;
      // Failed attempts remain eligible on the next activation. Never certify
      // an incomplete pass, or let a retired owner publish a completion receipt.
      if (failed != 0) throw StateError('Icon assignments failed');
      await _db.transaction(() async {
        if (!ownerCurrent()) return;
        await _db
            .into(_db.syncState)
            .insert(
              SyncStateCompanion.insert(
                entityType: _backfillMarker,
                lastSyncCursor: Value(version),
                syncEnabled: const Value(false),
              ),
              onConflict: DoUpdate(
                (_) => SyncStateCompanion(lastSyncCursor: Value(version)),
                target: [_db.syncState.entityType],
              ),
            );
        if (!ownerCurrent()) throw StateError('Icon owner retired');
      });
      if (!current()) return;
      AppLogger.instance.event(
        LogEvents.modelIconClassifierBackfillOk,
        fields: counts(),
      );
    } catch (error) {
      final isCurrent = ownerCurrent();
      AppLogger.instance.event(
        !isCurrent
            ? LogEvents.modelIconClassifierBackfillCancelled
            : error is TimeoutException
            ? LogEvents.modelIconClassifierBackfillTimedOut
            : LogEvents.modelIconClassifierBackfillFailed,
        fields: {
          ...counts(),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(
            isCurrent
                ? AppErrorCode.asyncReadFailed
                : AppErrorCode.localDataWorkAdmissionBlocked,
          ),
        },
      );
    }
  }
}
