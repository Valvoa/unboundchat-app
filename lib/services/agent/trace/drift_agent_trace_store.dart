// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:drift/native.dart' show SqliteException;

import '../../../core/database/database.dart'
    show AppDatabase, AgentTraceRecordsCompanion;
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import 'agent_trace.dart';
import 'agent_trace_sanitizer.dart';
import 'drift_agent_trace_retention.dart';

/// A bounded, nonblocking writer for private, account-local run traces.
final class DriftAgentTraceStore implements AgentTraceWriter {
  /// Returns the sole writer for [db]. Optional limits/clock support small,
  /// deterministic quota and retention tests without multi-megabyte fixtures.
  factory DriftAgentTraceStore(
    AppDatabase db, {
    int maxRunBytes = 4 * 1024 * 1024,
    int maxTotalBytes = 64 * 1024 * 1024,
    DateTime Function()? clock,
  }) => db.connectionResource(
    () => DriftAgentTraceStore._(
      db,
      maxRunBytes,
      maxTotalBytes,
      clock ?? DateTime.now,
    ),
  );

  DriftAgentTraceStore._(
    this._db,
    this._maxRunBytes,
    this._maxTotalBytes,
    this._clock,
  ) {
    _db.addBeforeCloseHook(dispose);
    _db.addPrivateTraceCleanupHook(_forget);
    // Age pruning runs with the first flush and then on any flush a day or
    // more after the last sweep. Nothing touches the database at construction
    // and there is no app-lifetime timer: the app may never run an agent turn.
  }

  final AppDatabase _db;
  final int _maxRunBytes;
  final int _maxTotalBytes;
  final DateTime Function() _clock;
  final _runs = <String, _RunTrace>{};
  Timer? _timer;
  Future<void> _tail = Future.value();
  DateTime? _lastPrune;
  bool _disposed = false;
  bool _flushRequested = false;
  int _consecutiveFailures = 0;
  bool _flushFailed = false;
  bool _schedulePending = false;
  static const _failureLimit = 5;

  /// Number of records lost to write or serialization failures this lifetime.
  int _failedRecordCount = 0;

  /// Records lost to storage or serialization failures since this writer opened.
  int get failedRecordCount => _failedRecordCount;

  @override
  AgentRunTrace open({
    required String runId,
    String? sessionId,
    String? conversationId,
    String? parentRunId,
  }) {
    if (_disposed) return const NoopAgentRunTrace();
    // Reopening the same identity continues its sequence, including any
    // queued tail whose close has not settled yet.
    _runs[runId]?._closed = false;
    return _runs.putIfAbsent(
      runId,
      () => _RunTrace(
        this,
        runId,
        sessionId,
        conversationId ?? _runs[parentRunId]?.conversationId,
        parentRunId,
      ),
    );
  }

  @override
  AgentRunTrace lookup(String runId) {
    final run = _runs[runId];
    return run?.enabled == true ? run! : const NoopAgentRunTrace();
  }

  @override
  Future<void> close(String runId) async {
    _runs[runId]?._closed = true;
    await flush();
  }

  /// Stops timers and settles the buffer before the database can close.
  Future<void> dispose() async {
    _disposed = true;
    _timer?.cancel();
    for (final run in _runs.values) {
      run._closed = true;
    }
    // Closing the database must not start housekeeping: only queued records
    // are worth a write on the way out.
    if (_runs.values.every((run) => run._pending.isEmpty)) return _tail;
    await _enqueueFlush();
  }

  void _forget(String? conversationId, Set<String> runIds) {
    final doomed = _runs.values
        .where(
          (run) =>
              conversationId == null ||
              run.conversationId == conversationId ||
              runIds.contains(run.runId) ||
              runIds.contains(run.parentRunId),
        )
        .map((run) => run.runId)
        .toSet();
    var previousSize = -1;
    while (previousSize != doomed.length) {
      previousSize = doomed.length;
      doomed.addAll(
        _runs.values
            .where((run) => doomed.contains(run.parentRunId))
            .map((run) => run.runId),
      );
    }
    for (final id in doomed) {
      final run = _runs.remove(id)!;
      run._forgotten = true;
      run._pending.clear();
    }
  }

  bool _makeQueueRoom(int incomingBytes) {
    if (incomingBytes > _maxTotalBytes) return false;
    var total = _runs.values.fold(0, (n, run) => n + run._queuedBytes);
    while (total + incomingBytes > _maxTotalBytes) {
      _RunTrace? owner;
      var index = -1;
      for (final run in _runs.values) {
        final candidate = run._pending.indexWhere(
          (record) => !_important(record.kind.name, record.status?.name),
        );
        if (candidate >= 0) {
          owner = run;
          index = candidate;
          break;
        }
      }
      owner ??= _runs.values.firstWhere((run) => run._pending.isNotEmpty);
      total -= owner._dropQueuedAt(index < 0 ? 0 : index);
    }
    return true;
  }

  void _schedule() {
    if (_disposed) return;
    _schedulePending = true;
    if (_consecutiveFailures >= _failureLimit) return;
    _timer ??= Timer(
      Duration(milliseconds: 500 * (1 << _consecutiveFailures)),
      () {
        _timer = null;
        unawaited(flush());
      },
    );
    if (_consecutiveFailures == 0 &&
        !_flushRequested &&
        _runs.values.fold(0, (n, run) => n + run._pending.length) >= 50) {
      _flushRequested = true;
      _timer?.cancel();
      _timer = null;
      unawaited(flush());
    }
  }

  @override
  Future<void> flush() {
    // Provider disposal can arrive after the database's before-close hook.
    // Joining the owned tail must never restart housekeeping on a closed DB.
    if (_disposed) return _tail;
    return _enqueueFlush();
  }

  Future<void> _enqueueFlush() {
    _timer?.cancel();
    _timer = null;
    // Serialization also covers startup/daily pruning and close. No detached
    // write may escape this tail and race native close or another flush.
    return _tail = _tail.then((_) => _flush());
  }

  Future<void> _flush() async {
    _flushRequested = false;
    _flushFailed = false;
    _schedulePending = false;
    var stage = 'resolve_conversations';
    try {
      final now = _clock().toUtc();
      await _resolveConversations();
      final checkAge =
          _lastPrune == null ||
          now.difference(_lastPrune!) >= const Duration(days: 1);
      final retention = AgentTraceRetention(_db, maxBytes: _maxTotalBytes);
      if (checkAge) {
        stage = 'age_prune';
        await _db.transaction(
          () => retention.prune(openRuns: _openIds, now: now, checkAge: true),
        );
      }
      stage = 'flush_runs';
      for (final run in List.of(_runs.values)) {
        if (run._forgotten) continue;
        await _flushRun(run);
      }
      stage = 'quota_prune';
      // Quota eviction also runs between daily age sweeps.
      await _db.transaction(
        () => retention.prune(openRuns: _openIds, now: now, checkAge: false),
      );
      if (checkAge) {
        stage = 'retained_runs';
        final retained = await _db
            .customSelect('SELECT DISTINCT run_id FROM agent_trace_records')
            .get();
        _lastPrune = now;
        final retainedIds = retained
            .map((row) => row.read<String>('run_id'))
            .toSet();
        _runs.removeWhere(
          (id, run) =>
              run._closed &&
              !retainedIds.contains(id) &&
              run._pending.isEmpty &&
              run._writeDrops == 0 &&
              !run._gapDirty,
        );
      }
      // log-hygiene: ignore _reportFlushFailure reports agent.runtime_session_write.failed.
    } catch (error) {
      _reportFlushFailure('trace_maintenance', error, stage: stage);
    }
    if (_flushFailed) {
      _consecutiveFailures++;
      // Producers may have scheduled while native storage was pending. Replace
      // that timer too, so neither new records nor the batch threshold bypass
      // the backoff or suspension.
      _timer?.cancel();
      _timer = null;
      _schedule();
    } else {
      _consecutiveFailures = 0;
      // Recording during a recovery flush may have encountered suspension.
      // Its tail still needs the normal timer once storage has recovered.
      if (_schedulePending) _schedule();
    }
  }

  void _reportFlushFailure(
    String phase,
    Object error, {
    int count = 0,
    String? stage,
  }) {
    _flushFailed = true;
    _logFailure(
      phase,
      error,
      count: count,
      stage: _consecutiveFailures + 1 >= _failureLimit
          ? 'retry_suspended'
          : stage ?? 'retry_backoff',
    );
  }

  Future<void> _resolveConversations() async {
    // Resolve inherited identity before quota/age eviction can remove its
    // persisted parent. A restart must not make surviving children chatless.
    for (final run in List.of(_runs.values)) {
      if (run._forgotten ||
          run.conversationId != null ||
          run.parentRunId == null) {
        continue;
      }
      var ancestorId = run.parentRunId;
      final visited = <String>{};
      while (ancestorId != null && visited.add(ancestorId)) {
        final ancestor = _runs[ancestorId];
        if (ancestor == null) break;
        if (ancestor.conversationId != null) {
          run.conversationId = ancestor.conversationId;
          break;
        }
        ancestorId = ancestor.parentRunId;
      }
      if (run.conversationId != null || run._parentLookedUp) continue;
      final parent = await _db
          .customSelect(
            'WITH RECURSIVE lineage(run_id) AS ('
            'SELECT ? UNION SELECT trace.parent_run_id FROM agent_trace_records trace '
            'JOIN lineage ON trace.run_id = lineage.run_id '
            'WHERE trace.parent_run_id IS NOT NULL) '
            'SELECT conversation_id FROM agent_trace_records '
            'WHERE run_id IN (SELECT run_id FROM lineage) '
            'AND conversation_id IS NOT NULL LIMIT 1',
            variables: [Variable(ancestorId ?? run.parentRunId!)],
          )
          .getSingleOrNull();
      run._parentLookedUp = true;
      run.conversationId = parent?.read<String>('conversation_id');
    }
  }

  Set<String> get _openIds => _runs.values
      .where((run) => !run._closed && !run._forgotten)
      .map((run) => run.runId)
      .toSet();

  Future<void> _flushRun(_RunTrace run) async {
    final pending = List.of(run._pending);
    run._pending.clear();
    run._queuedBytes = 0;
    if (pending.isEmpty && run._writeDrops == 0 && !run._gapDirty) return;
    var deferred = false;
    var acknowledgedWriteDrops = 0;
    var acknowledgedCapDrops = 0;
    var evictedRecords = 0;
    var storedBytes = run._storedBytes;
    try {
      await _db.transaction(() async {
        if (!run._loaded) {
          final previous = await _db
              .customSelect(
                'SELECT COALESCE(MAX(seq), 0) AS seq, '
                'COALESCE(SUM(bytes), 0) AS size FROM agent_trace_records '
                'WHERE run_id = ?',
                variables: [Variable(run.runId)],
              )
              .getSingle();
          run._offset = previous.read<int>('seq');
          run._storedBytes = previous.read<int>('size');
          run._loaded = true;
        }
        if (run._forgotten) return;
        // Only other pinned runs constrain this run's allowance. Closed runs
        // are pruned after replacement/cap eviction, using actual net growth.
        final pinnedOthers = _openIds.difference({run.runId});
        final pinned = await _db
            .customSelect(
              'SELECT COALESCE(SUM(bytes), 0) AS size FROM agent_trace_records '
              'WHERE run_id IN (${List.filled(pinnedOthers.length, '?').join(',')})',
              variables: pinnedOthers.map(Variable.new).toList(),
            )
            .getSingle();
        final allowance = (_maxTotalBytes - pinned.read<int>('size')).clamp(
          0,
          _maxRunBytes,
        );
        if (allowance < 1024) {
          deferred = true;
          return;
        }
        // A pending write must not recreate the trace of a deleted chat.
        if (run.conversationId case final id?) {
          final chat = await _db
              .customSelect(
                'SELECT id FROM conversations WHERE CAST(id AS TEXT) = ? '
                'AND is_deleted = 0',
                variables: [Variable(id)],
              )
              .getSingleOrNull();
          if (chat == null) {
            run._forgotten = true;
            return;
          }
        }
        await _db.batch(
          (batch) => batch.insertAllOnConflictUpdate(
            _db.agentTraceRecords,
            pending.map((item) => _rowFor(run, item)),
          ),
        );
        acknowledgedWriteDrops = run._writeDrops;
        if (acknowledgedWriteDrops > 0) {
          run._writeGapSeq ??= ++run._seq;
          await _insert(
            run,
            run._gap(
              run._writeGapSeq!,
              run._writeTotal + acknowledgedWriteDrops,
              'write_failed',
            ),
          );
        }
        final capped = await _enforceRunCap(run, allowance);
        acknowledgedCapDrops = capped.acknowledged;
        evictedRecords = capped.evicted;
        storedBytes = capped.bytes;
        await AgentTraceRetention(_db, maxBytes: _maxTotalBytes).prune(
          openRuns: {..._openIds, run.runId},
          now: _clock().toUtc(),
          checkAge: false,
        );
      });
      if (deferred) {
        run._capDrops += pending.length;
        run._gapDirty = true;
      } else {
        // Only acknowledge what this transaction actually wrote. Producers
        // may add drops while the commit is still awaiting native storage.
        run._writeTotal += acknowledgedWriteDrops;
        run._writeDrops -= acknowledgedWriteDrops;
        run._capDrops += evictedRecords;
        run._storedBytes = storedBytes;
        run._gapDirty = run._capDrops > acknowledgedCapDrops;
      }
      // log-hygiene: ignore _reportFlushFailure reports agent.runtime_session_write.failed.
    } catch (error) {
      // Rollback means none of the snapshot was kept. Count actual records,
      // rather than requeueing their possibly large payloads indefinitely.
      run._writeDrops += pending.length;
      _failedRecordCount += pending.length;
      _reportFlushFailure('trace_flush', error, count: pending.length);
    }
  }

  Future<void> _insert(_RunTrace run, AgentTraceRecord record) => _db
      .into(_db.agentTraceRecords)
      .insertOnConflictUpdate(_rowFor(run, record));

  AgentTraceRecordsCompanion _rowFor(_RunTrace run, AgentTraceRecord record) {
    final stored = AgentTraceRecord.fromJson({
      ...record.toJson(),
      'seq': record.seq + run._offset,
      'conversationId': ?run.conversationId,
    });
    final json = jsonEncode(stored.toJson());
    return AgentTraceRecordsCompanion.insert(
      runId: stored.runId,
      seq: stored.seq,
      at: stored.at,
      elapsedMs: stored.elapsedMs,
      kind: stored.kind.name,
      status: Value(stored.status?.name),
      name: Value(stored.name),
      callId: Value(stored.callId),
      faultCode: Value(stored.faultCode),
      conversationId: Value(stored.conversationId),
      sessionId: Value(stored.sessionId),
      parentRunId: Value(stored.parentRunId),
      bytes: utf8.encode(json).length,
      json: json,
    );
  }

  Future<({int acknowledged, int evicted, int bytes})> _enforceRunCap(
    _RunTrace run,
    int limit,
  ) async {
    // Eviction never needs payload JSON; keep historical detail in SQLite.
    final rows = await _db
        .customSelect(
          'SELECT seq, bytes, kind, status FROM agent_trace_records '
          'WHERE run_id = ? ORDER BY seq',
          variables: [Variable(run.runId)],
        )
        .get();
    var total = rows.fold(0, (sum, row) => sum + row.read<int>('bytes'));
    var evicted = 0;
    // Reserve room for the single cumulative cap gap before evicting detail.
    final allowance = limit - 512;
    final candidates = [
      ...rows.where(
        (row) => !_important(
          row.read<String>('kind'),
          row.readNullable<String>('status'),
        ),
      ),
      ...rows.where(
        (row) =>
            _important(
              row.read<String>('kind'),
              row.readNullable<String>('status'),
            ) &&
            row.read<String>('kind') != 'gap',
      ),
    ];
    for (final row in candidates) {
      if (total <= allowance) break;
      await (_db.delete(_db.agentTraceRecords)..where(
            (item) =>
                item.runId.equals(run.runId) &
                item.seq.equals(row.read<int>('seq')),
          ))
          .go();
      total -= row.read<int>('bytes');
      evicted++;
    }
    final acknowledged = run._capDrops + evicted;
    if (acknowledged > 0) {
      run._capGapSeq ??= ++run._seq;
      await _insert(run, run._gap(run._capGapSeq!, acknowledged, 'size_cap'));
    }
    final stored = await _db
        .customSelect(
          'SELECT COALESCE(SUM(bytes), 0) AS size FROM agent_trace_records '
          'WHERE run_id = ?',
          variables: [Variable(run.runId)],
        )
        .getSingle();
    return (
      acknowledged: acknowledged,
      evicted: evicted,
      bytes: stored.read<int>('size'),
    );
  }

  static bool _important(String kind, String? status) =>
      kind == 'runStarted' ||
      kind == 'runEnded' ||
      kind == 'budget' ||
      kind == 'delivery' ||
      kind == 'gap' ||
      (status != null && status != 'ok');

  static void _logFailure(
    String phase,
    Object error, {
    int count = 0,
    String? stage,
  }) {
    AppLogger.instance.event(
      LogEvents.agentRuntimeSessionWriteFailed,
      fields: traceWriteFailureFields(
        error,
        phase: phase,
        recordCount: count,
        stage: stage,
        sqliteResultCode: error is SqliteException ? error.resultCode : null,
        sqliteExtendedResultCode: error is SqliteException
            ? error.extendedResultCode
            : null,
      ),
    );
  }
}

final class _RunTrace implements AgentRunTrace {
  _RunTrace(
    this._store,
    this.runId,
    this.sessionId,
    this.conversationId,
    this.parentRunId,
  );

  final DriftAgentTraceStore _store;
  @override
  final String runId;
  final String? sessionId;
  String? conversationId;
  final String? parentRunId;
  final _watch = Stopwatch()..start();
  final _pending = <AgentTraceRecord>[];
  bool _closed = false;
  bool _forgotten = false;
  bool _loaded = false;
  bool _parentLookedUp = false;
  bool _gapDirty = false;
  int _seq = 0;
  int _offset = 0;
  int _storedBytes = 0;
  int _queuedBytes = 0;
  int _capDrops = 0;
  int _writeDrops = 0;
  int _writeTotal = 0;
  int? _capGapSeq;
  int? _writeGapSeq;

  @override
  bool get enabled => !_closed && !_forgotten && !_store._disposed;

  @override
  void record(
    AgentTraceKind kind, {
    AgentTraceStatus? status,
    String? name,
    String? callId,
    String? parentCallId,
    int? attempt,
    int? durationMs,
    String? faultCode,
    String? errorMessage,
    String? errorOrigin,
    Map<String, Object?> data = const {},
  }) {
    if (!enabled) return;
    try {
      final important = DriftAgentTraceStore._important(
        kind.name,
        status?.name,
      );
      final full = _storedBytes + _queuedBytes >= _store._maxRunBytes - 1024;
      final totalQueued = _store._runs.values.fold(
        0,
        (n, run) => n + run._queuedBytes,
      );
      if (!important && (full || totalQueued >= _store._maxTotalBytes)) {
        _capDrops++;
        _gapDirty = true;
        _store._schedule();
        return;
      }
      final sanitizer = AgentTraceSanitizer();
      var record = AgentTraceRecord(
        runId: runId,
        seq: ++_seq,
        at: _store._clock().toUtc(),
        elapsedMs: _watch.elapsedMilliseconds,
        kind: kind,
        sessionId: sessionId,
        conversationId: conversationId,
        parentRunId: parentRunId,
        status: status,
        name: name == null ? null : sanitizer.text(name),
        callId: callId,
        parentCallId: parentCallId,
        attempt: attempt,
        durationMs: durationMs,
        faultCode: faultCode,
        errorMessage: errorMessage == null
            ? null
            : sanitizer.text(errorMessage),
        errorOrigin: errorOrigin == null ? null : sanitizer.text(errorOrigin),
        data: (sanitizer.sanitize(data) as Map).cast<String, Object?>(),
      );
      var size = utf8.encode(jsonEncode(record.toJson())).length;
      final recordBudget = _store._maxRunBytes < _store._maxTotalBytes
          ? _store._maxRunBytes
          : _store._maxTotalBytes;
      if (important && size > recordBudget ~/ 4) {
        final message = record.errorMessage;
        record = AgentTraceRecord.fromJson({
          ...record.toJson(),
          'data': AgentTraceSanitizer(
            stringBytes: 512,
            detailBytes: 1024,
            priorityKeys: const [
              'delivered',
              'unknownEffect',
              'steps',
              'toolCalls',
              'failedToolCalls',
              'activeMs',
              'budgetMs',
              'answerChars',
              'stage',
              'action',
              'stopReason',
              'reason',
            ],
          ).sanitize(data),
          if (message != null)
            'errorMessage': message.length > 512
                ? AgentTraceSanitizer().text(errorMessage!, maxBytes: 512)
                : message,
        });
        size = utf8.encode(jsonEncode(record.toJson())).length;
      }
      if (!important &&
          _storedBytes + _queuedBytes + size > _store._maxRunBytes - 1024) {
        _capDrops++;
        _gapDirty = true;
      } else if (size > _store._maxRunBytes || !_store._makeQueueRoom(size)) {
        _capDrops++;
        _gapDirty = true;
      } else {
        while (_queuedBytes + size > _store._maxRunBytes) {
          final ordinary = _pending.indexWhere(
            (record) => !DriftAgentTraceStore._important(
              record.kind.name,
              record.status?.name,
            ),
          );
          _dropQueuedAt(ordinary < 0 ? 0 : ordinary);
        }
        _pending.add(record);
        _queuedBytes += size;
      }
      _store._schedule();
      // log-hygiene: ignore _logFailure reports agent.runtime_session_write.failed.
    } catch (error) {
      _writeDrops++;
      _store._failedRecordCount++;
      DriftAgentTraceStore._logFailure('trace_record', error, count: 1);
      _store._schedule();
    }
  }

  int _dropQueuedAt(int index) {
    final record = _pending.removeAt(index);
    final bytes = utf8.encode(jsonEncode(record.toJson())).length;
    _queuedBytes -= bytes;
    _capDrops++;
    _gapDirty = true;
    return bytes;
  }

  AgentTraceRecord _gap(int seq, int count, String reason) => AgentTraceRecord(
    runId: runId,
    seq: seq,
    at: _store._clock().toUtc(),
    elapsedMs: _watch.elapsedMilliseconds,
    kind: AgentTraceKind.gap,
    sessionId: sessionId,
    conversationId: conversationId,
    parentRunId: parentRunId,
    data: {'droppedCount': count, 'reason': reason},
  );
}
