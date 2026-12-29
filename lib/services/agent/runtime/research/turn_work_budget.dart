// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_fields.dart';
import 'dart:async';

import '../../../../core/async/bounded.dart';
import '../../../../features/agent/data/repositories/agent_run_repository.dart';
import '../../../../features/agent/domain/runtime/session_message.dart';
import '../../../../features/agent/domain/agent_external_action_draft.dart';
import '../../../../features/agent/domain/runtime/turn_event.dart';
import '../../../logging/log_events.dart';
import '../../agent_run_lifecycle.dart';
import '../../trace/agent_trace.dart';
import '../code/code_cell_scope.dart';
import '../contracts/turn_types.dart';
import 'research_evidence.dart';

/// One active-work clock shared by the loop, facade and delegated work.
/// Explicit user waits stop both deadlines; provider and tool waits do not.
class TurnWorkBudget {
  TurnWorkBudget._(this.turn, this.policy, this.now, this.timer)
    : _started = now(),
      _resumed = now() {
    turn.trace.record(
      AgentTraceKind.runStarted,
      data: {
        'turnKind': turn.kind.name,
        'provider': turn.model.provider.name,
        'model': turn.model.id,
        'toolCount': turn.surface.tools.length,
        'budgetMs': policy.activeWorkBudget.inMilliseconds,
      },
    );
    turn.trace.record(
      AgentTraceKind.budget,
      data: {
        'budgetMs': policy.activeWorkBudget.inMilliseconds,
        'activeMs': 0,
        'action': 'started',
      },
    );
    _arm();
  }

  static final _owners = Expando<TurnWorkBudget>();
  static final _parents = Expando<TurnWorkBudget>();

  /// Reuses the same clock when the facade started it before the loop.
  static TurnWorkBudget begin(
    RuntimeTurnScope turn,
    TurnPolicy policy, {
    DateTime Function()? now,
    AgentRunRepository? runs,
    Timer Function(Duration, void Function()) timer = Timer.new,
  }) {
    final started = DateTime.now();
    final elapsed = Stopwatch()..start();
    final clock = now ?? () => started.add(elapsed.elapsed);
    final budget =
        forTurn(turn) ?? TurnWorkBudget._(turn, policy, clock, timer);
    _owners[turn.token] = budget;
    budget._parentBudget = _parents[turn.token];
    if (runs != null) budget.observeRuns(runs);
    return budget;
  }

  /// Operation scopes keep their parent's clock and settlement authority.
  static TurnWorkBudget? forTurn(RuntimeTurnScope turn) => forToken(turn.token);

  /// Finds the owner through the existing code-cell token wrappers.
  static TurnWorkBudget? forToken(AgentRunCancellationToken token) {
    var current = token;
    while (true) {
      final owner = _owners[current];
      if (owner != null) return owner;
      if (current is! CodeCellCancellationToken) return null;
      current = current.parent;
    }
  }

  final RuntimeTurnScope turn;
  final TurnPolicy policy;
  final DateTime Function() now;

  /// Injectable timer factory; tests advance time without real waits.
  final Timer Function(Duration, void Function()) timer;
  final DateTime _started;
  DateTime _resumed;
  Duration _spent = Duration.zero;
  String? _wait;
  final _userWaitChanges = StreamController<bool>.broadcast(sync: true);
  String? _directWait;
  TurnWorkBudget? _parentBudget;
  final _childWaits = <AgentRunCancellationToken, String>{};
  String _workStage = 'model';
  Timer? _workTimer;
  Timer? _watchdogTimer;
  StreamSubscription<dynamic>? _runChanges;
  AgentRunRepository? _runs;
  String? _observedProgress;
  final _expired = Completer<void>();
  final _watchdog = Completer<void>();
  final _operations = <CodeCellCancellationToken>{};
  final _children = <AgentRunCancellationToken>{};
  bool _ended = false;
  bool summarizing = false;

  /// The facade keeps the watchdog alive through post-loop bookkeeping.
  bool facadeOwned = false;

  /// The visible owner has revoked even terminal transcript publication.
  bool fenced = false;
  int toolCalls = 0;
  int failedToolCalls = 0;
  final _alarms = <Completer<void>, Duration>{};
  final _alarmTimers = <Timer>[];
  Duration? _workLimit;
  int _steps = 0;
  final _sources = <String, EvidenceSource>{};
  Duration? _closingWindow;
  Duration? _closingEnd;

  /// The closing call's admission terms and result.
  ///
  /// [beginSummary] sets `atTimeLimit`: whether the closing began at the
  /// turn's time limit (the work fence had closed). A research synthesis
  /// after a step cap or a model failure is a closing too, but not at the
  /// time limit; only a time-limit closing may set aside the cut call's
  /// unknown price. The paid-call admission then sets how its wait for the
  /// cut call's bill ended (`none`, `settled`, `unpriced` or `timedOut`) and
  /// whether that price was set aside.
  ({bool atTimeLimit, String settlement, bool exemptHold}) closingAdmission = (
    atTimeLimit: false,
    settlement: 'none',
    exemptHold: false,
  );

  /// Active time, including summary and settlement, for the facade watchdog.
  Duration get active =>
      _spent + (_wait == null ? now().difference(_resumed) : Duration.zero);

  /// The turn's whole active-time limit, closing answer included.
  Duration get _limit => _workLimit ?? policy.activeWorkBudget;

  /// The closing reserve for [limit] under [policy]: its cap, but never more
  /// than its share of the limit.
  static Duration reserveFor(TurnPolicy policy, Duration limit) {
    final share = limit * policy.closingShare;
    return share < policy.closingReserve ? share : policy.closingReserve;
  }

  /// Time kept back inside the turn's limit for the closing answer.
  Duration get reserve => reserveFor(policy, _limit);

  /// Active time at which tools and work stop: the limit minus [reserve].
  Duration get _fence => _limit - reserve;

  /// Remaining work time; it ends at the fence, leaving the reserve.
  Duration get remaining => _nonNegative(_fence - active);

  /// Closing time still left: inside the window taken when the closing
  /// began, or the window it would get now.
  Duration get closingLeft {
    final end = _closingEnd;
    if (end == null) return _closingWindowAt(active);
    return _nonNegative(end - active);
  }

  /// The longest the closing call waits for the cut call's bill: a tenth of
  /// its window, at most 8 s.
  Duration get closingSettlementWait {
    final share = (_closingWindow ?? _closingWindowAt(active)) * 0.1;
    const cap = Duration(seconds: 8);
    return share < cap ? share : cap;
  }

  Duration _closingWindowAt(Duration at) {
    final left = _nonNegative(_limit - at);
    return left < reserve ? left : reserve;
  }

  static Duration _nonNegative(Duration value) =>
      value.isNegative ? Duration.zero : value;

  /// Pages this run read successfully, for a model-free fallback.
  List<EvidenceSource> get sources => List.unmodifiable(_sources.values);

  String get stage => _wait == null ? _workStage : 'waiting:$_wait';

  /// Resolves when no new work may be admitted.
  Future<void> get expired => _expired.future;

  /// Independent of the loop's completion and bookkeeping futures.
  Future<void> get watchdog => _watchdog.future;

  /// Whether model deadlines must pause with this turn's active-work clock.
  bool get waitingForUser => _wait != null;

  /// Synchronous clock changes let in-flight model timers pause before expiry.
  Stream<bool> get userWaitChanges => _userWaitChanges.stream;

  /// Whether the work admission fence has closed.
  bool get exhausted => _expired.isCompleted || remaining == Duration.zero;

  void _arm() {
    _workTimer?.cancel();
    _watchdogTimer?.cancel();
    for (final timer in _alarmTimers) {
      timer.cancel();
    }
    _alarmTimers.clear();
    if (_ended || _wait != null) return;
    if (!_expired.isCompleted && !summarizing && remaining == Duration.zero) {
      _expired.complete();
      stopWork();
    }
    for (final entry in _alarms.entries.toList()) {
      final left = entry.value - active;
      _alarmTimers.add(
        timer(left.isNegative ? Duration.zero : left, () {
          _alarms.remove(entry.key);
          if (!entry.key.isCompleted) entry.key.complete();
        }),
      );
    }
    if (!_expired.isCompleted && !summarizing) {
      _workTimer = timer(remaining, () {
        if (!_expired.isCompleted) _expired.complete();
        turn.trace.record(
          AgentTraceKind.budget,
          status: AgentTraceStatus.timeout,
          data: {
            'budgetMs': policy.activeWorkBudget.inMilliseconds,
            'limitMs': _limit.inMilliseconds,
            'reserveMs': reserve.inMilliseconds,
            'activeMs': active.inMilliseconds,
            'action': 'summarize',
          },
        );
        stopWork();
      });
    }
    final left = _limit + policy.watchdogGrace - active;
    _watchdogTimer = timer(left.isNegative ? Duration.zero : left, () {
      if (!_watchdog.isCompleted) _watchdog.complete();
    });
  }

  /// Research may reduce the work budget but can never extend it.
  void limitWork(Duration limit) {
    if (limit < (_workLimit ?? policy.activeWorkBudget)) {
      _workLimit = limit;
      turn.trace.record(
        AgentTraceKind.budget,
        data: {
          'budgetMs': limit.inMilliseconds,
          'activeMs': active.inMilliseconds,
          'reason': 'research',
          'action': 'reduced',
        },
      );
      _arm();
      _persist();
    }
  }

  /// Bounds setup or a child join with the same pausable active clock.
  Future<T> boundActive<T>(Future<T> task, Duration within) async {
    final alarm = Completer<void>();
    _alarms[alarm] = active + within;
    _arm();
    try {
      return await Future.any([
        task,
        alarm.future.then<T>(
          (_) => throw TimeoutException('Active operation deadline reached'),
        ),
      ]);
    } finally {
      _alarms.remove(alarm);
      _arm();
    }
  }

  /// Tracks persisted wait state, the same source the approval UI uses.
  void observeRuns(AgentRunRepository runs) {
    if (_runs != null) return;
    _runs = runs;
    _runChanges = runs
        .watchRun(turn.run.id)
        .listen(
          (run) {
            if (run == null ||
                _ended ||
                run.progressLabel == _observedProgress) {
              return;
            }
            _observedProgress = run.progressLabel;
            final drafts = AgentExternalActionDraftState.fromRunMetadata(
              runs.decodeMetadata(run.metadata),
            );
            final kind = switch (run.progressLabel) {
              'waiting_for_permission' => 'approval',
              'waiting_for_feedback' =>
                drafts.pendingDrafts(now: now()).isNotEmpty
                    ? 'confirmation'
                    : 'question',
              'waiting_for_browser_recovery' => 'takeover',
              _ => null,
            };
            userWait(kind);
          },
          onError: (Object error, StackTrace stack) {
            AppLogger.instance.event(
              error is TimeoutException
                  ? LogEvents.agentRuntimeObservationTimedOut
                  : LogEvents.agentRuntimeObservationDegraded,
              fields: asyncFailureFields(
                error,
                source: 'turn_work_budget',
                operation: 'observe_runs',
                category: 'agent',
              ),
            );

            turn.trace.record(
              AgentTraceKind.gap,
              status: AgentTraceStatus.error,
              data: {'reason': 'wait_observation_failed'},
            );
          },
        );
    _persist();
  }

  /// Starts or ends a real user wait. Repeated snapshots do not reset time.
  void userWait(String? kind) {
    _directWait = kind;
    _applyWait(_directWait ?? _childWaits.values.firstOrNull);
  }

  void _childWaitChanged(AgentRunCancellationToken child, String? kind) {
    if (kind == null) {
      _childWaits.remove(child);
    } else {
      _childWaits[child] = kind;
    }
    _applyWait(_directWait ?? _childWaits.values.firstOrNull);
  }

  void _applyWait(String? kind) {
    if (_ended || kind == _wait) return;
    if (_wait != null) {
      turn.trace.record(
        AgentTraceKind.userWait,
        data: {'waitKind': _wait, 'phase': 'end'},
      );
    } else {
      _spent = active;
    }
    _wait = kind;
    _resumed = now();
    _userWaitChanges.add(kind != null);
    if (kind != null) {
      turn.trace.record(
        AgentTraceKind.userWait,
        data: {'waitKind': kind, 'phase': 'start'},
      );
    }
    _arm();
    _persist();
    _parentBudget?._childWaitChanged(turn.token, kind);
  }

  /// Updates only stage metadata; model/tool attempt tracing belongs to peers.
  void observe(TurnEvent event) {
    if (_ended) {
      turn.trace.record(AgentTraceKind.gap, data: {'reason': 'late_event'});
      return;
    }
    if (event is ModelCallStarted) {
      _steps = event.iteration;
      userWait(null);
      setStage(summarizing ? 'summarizing' : 'model');
    }
    if (event is ToolCallStarted) {
      toolCalls++;
      setStage('tool:${event.toolName}');
    }
    if (event is TurnFinished) {
      userWait(null);
      _steps = event.summary.iterationsUsed;
    }
    if (event is ToolCallFinished) {
      if (event.outcome != SessionToolOutcome.ok) failedToolCalls++;
      userWait(null);
    }
  }

  /// Keeps links to pages this run read, never tool text, for a fallback.
  void captureHistory(List<SessionMessage> rows) {
    for (final row in rows) {
      if (_sources.length >= maxEvidenceSources) return;
      if (row.turnRunId != turn.run.id ||
          row.role != SessionRole.tool ||
          row.toolName != 'web_extract') {
        continue;
      }
      for (final source in ResearchEvidence.pageSources(
        'web_extract',
        row.text,
      )) {
        if (_sources.length >= maxEvidenceSources) return;
        _sources.putIfAbsent(source.url, () => source);
      }
    }
  }

  /// Persists a stage before dispatch without making storage block admission.
  void setStage(String value) {
    _workStage = value;
    _persist();
  }

  void _persist() {
    final runs = _runs;
    if (runs == null || _ended || !turn.token.accountWritesAllowed) return;
    final snapshot = {
      'lastStage': stage,
      // The deadline and budget name the whole limit, closing included.
      'activeWorkDeadline': now()
          .add(_nonNegative(_limit - active))
          .toUtc()
          .toIso8601String(),
      'activeWorkMs': active.inMilliseconds,
      'activeWorkBudgetMs': _limit.inMilliseconds,
      'userWait': _wait,
    };
    unawaited(
      boundedOr<void>(
        runs
            .updateActiveRunMetadata(
              id: turn.run.id,
              update: (metadata) => {...metadata, ...snapshot},
            )
            .then((_) {}),
        fallback: null,
        within: const Duration(seconds: 2),
        onFailure: LogEvents.agentRuntimeBookkeepingDegraded,
      ),
    );
  }

  /// A child may not keep running when this parent's work ends.
  void bindChild(AgentRunCancellationToken token) {
    _children.add(token);
    _parents[token] = this;
    unawaited(
      token.cancelled.then((_) {
        _children.remove(token);
        _childWaitChanged(token, null);
      }),
    );
    if (exhausted || summarizing || _ended) token.cancel();
  }

  /// Revokes in-flight authority without cancelling report delivery.
  void stopWork() {
    if (_operations.isNotEmpty || _children.isNotEmpty) {
      turn.trace.record(
        AgentTraceKind.gap,
        status: AgentTraceStatus.unknown,
        data: {
          'reason': 'inflight_work_revoked',
          'pendingOperations': _operations.length,
          'pendingChildren': _children.length,
        },
      );
    }
    for (final token in _operations) {
      token.revokeCell();
    }
    _operations.clear();
    for (final token in _children) {
      token.cancel();
    }
    _children.clear();
  }

  /// Runs work behind a revocable token and races the active clock.
  Future<T> operation<T>(
    RuntimeTurnScope scope,
    Future<T> Function(RuntimeTurnScope) action,
  ) async {
    if (_ended || exhausted && !summarizing) {
      throw TimeoutException('Active work budget exhausted');
    }
    // Explicit cancellation must still end the run (for example, a scheduled
    // approval refusal). Budget expiry uses revokeCell to keep report authority.
    final token = CodeCellCancellationToken(scope.token);
    _operations.add(token);
    final task = Future<T>.sync(() => action(CodeCellTurnScope(scope, token)));
    var abandoned = false;
    unawaited(
      task.then<void>(
        (_) {
          if (abandoned) {
            turn.trace.record(
              AgentTraceKind.gap,
              data: {'reason': 'late_result', 'stage': stage},
            );
          }
        },
        onError: (Object error, StackTrace stack) {
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.agentRuntimeObservationTimedOut
                : LogEvents.agentRuntimeObservationDegraded,
            fields: asyncFailureFields(
              error,
              source: 'turn_work_budget',
              operation: 'operation',
              category: 'agent',
            ),
          );

          if (abandoned) {
            turn.trace.record(
              AgentTraceKind.gap,
              status: AgentTraceStatus.unknown,
              data: {'reason': 'late_error'},
            );
          }
        },
      ),
    );
    try {
      // The closing call's deadline is the turn's own limit, on the same
      // pausable clock; its owner logs the timeout as the closing cause.
      return summarizing
          ? await boundActive(task, closingLeft)
          : await Future.any([
              task,
              expired.then<T>(
                (_) => throw TimeoutException('Active work budget exhausted'),
              ),
            ]);
    } finally {
      abandoned = true;
      token.revokeCell();
      _operations.remove(token);
    }
  }

  /// Uses the one reserved no-tools call, never refunds normal work.
  ///
  /// The closing window is what is left of the reserve inside the limit.
  void beginSummary() {
    stopWork();
    if (_closingEnd == null) {
      final window = _closingWindowAt(active);
      _closingWindow = window;
      _closingEnd = active + window;
      closingAdmission = (
        atTimeLimit: exhausted,
        settlement: closingAdmission.settlement,
        exemptHold: closingAdmission.exemptHold,
      );
      turn.trace.record(
        AgentTraceKind.budget,
        data: {
          'budgetMs': _limit.inMilliseconds,
          'activeMs': active.inMilliseconds,
          'windowMs': window.inMilliseconds,
          'timeLimit': closingAdmission.atTimeLimit,
          'action': 'closing_started',
        },
      );
    }
    summarizing = true;
    _workTimer?.cancel();
    setStage('summarizing');
  }

  /// Keeps the stop reason on unattended run rows before their engine settles.
  Future<void> persistOutcome(TurnStopReason reason) async {
    final runs = _runs;
    if (runs == null || !turn.token.accountWritesAllowed) return;
    await boundedOr<void>(
      runs
          .updateActiveRunMetadata(
            id: turn.run.id,
            update: (metadata) => {
              ...metadata,
              AgentRunLifecycle.statusReason: reason.name,
            },
          )
          .then((_) {}),
      fallback: null,
      within: const Duration(seconds: 2),
      onFailure: LogEvents.agentRuntimeBookkeepingDegraded,
    );
  }

  /// Ends the clock exactly once; the caller closes the trace after delivery.
  void end(TurnStopReason reason, {int? steps}) {
    if (_ended) return;
    _childWaits.clear();
    userWait(null);
    _ended = true;
    _parents[turn.token] = null;
    if (!fenced) _owners[turn.token] = null;
    for (final timer in _alarmTimers) {
      timer.cancel();
    }
    _alarmTimers.clear();
    _workTimer?.cancel();
    _watchdogTimer?.cancel();
    unawaited(_runChanges?.cancel());
    unawaited(_userWaitChanges.close());
    stopWork();
    turn.trace.record(
      AgentTraceKind.runEnded,
      data: {
        'stopReason': reason.name,
        'steps': steps ?? _steps,
        'toolCalls': toolCalls,
        'failedToolCalls': failedToolCalls,
        'activeMs': active.inMilliseconds,
      },
    );
  }

  /// Run age is useful for tests and private diagnostics, never chat content.
  Duration get age => now().difference(_started);
}
