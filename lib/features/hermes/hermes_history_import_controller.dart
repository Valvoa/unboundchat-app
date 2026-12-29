// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:math';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show KeepAliveLink;

import '../../core/errors/exceptions.dart';
import '../../services/hermes/hermes_history_import_wire.dart';
import '../../services/hermes/hermes_e2e_gateway.dart'
    show HermesE2eRemoteRefusal;
import '../../services/logging/log_event.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_fields.dart';
import '../e2e/data/history_import_provider.dart';
import 'hermes_history_import_models.dart';

final hermesHistoryImportControllerProvider = NotifierProvider.autoDispose
    .family<
      HermesHistoryImportController,
      HermesHistoryImportViewState,
      String
    >(HermesHistoryImportController.new);

/// Local recovery is separate from discovery: observing settings never imports.
class HermesHistoryImportController
    extends Notifier<HermesHistoryImportViewState> {
  HermesHistoryImportController(this.gateway);
  final String gateway;
  late HermesHistoryImportPort _port;
  late HermesHistoryImportDiagnostics _diagnostics;
  late Future<bool> _restored;
  bool _restoreFailed = false;
  int _generation = 0;
  int _missingJobs = 0;
  List<Map<String, dynamic>> _checkpoints = [];
  final List<Map<String, dynamic>> _jobs = [];
  final Set<String> _failures = {};
  String? _run;
  String? _activeSession;
  String? _next;
  bool _opened = false;
  bool _listing = false;
  int _pages = 0;
  bool _retryFailed = false;
  bool _allImportedShown = false;
  bool _cancelRequested = false;
  Future<void>? _work;
  KeepAliveLink? _lease;
  final _clock = Stopwatch();

  @override
  HermesHistoryImportViewState build() {
    _port = ref.watch(hermesHistoryImportPortProvider);
    _diagnostics = ref.watch(hermesHistoryImportDiagnosticsProvider);
    final generation = ++_generation;
    _checkpoints = [];
    _jobs.clear();
    _failures.clear();
    _run = null;
    _activeSession = null;
    _missingJobs = 0;
    _next = null;
    _opened = false;
    _listing = false;
    _pages = 0;
    _retryFailed = false;
    _allImportedShown = false;
    _work = null;
    _restoreFailed = false;
    _cancelRequested = false;
    ref.onDispose(() {
      _generation++;
      _release();
    });
    _restored = Future.microtask(() => _restore(generation));
    return const HermesHistoryImportViewState(
      phase: HermesHistoryListPhase.loading,
    );
  }

  Future<bool> _restore(int generation) async {
    if (!_current(generation)) return false;
    final watch = Stopwatch()..start();
    _record('restore', LogEvents.apiHistoryImportStarted);
    try {
      final checkpoints = await _port.checkpoints(gateway);
      if (!_current(generation)) return false;
      _checkpoints = checkpoints;
      _restoreFailed = false;
      final pending = _checkpoints
          .where((c) => c['run'] is String && c['state'] != 'complete')
          .firstOrNull;
      if (pending == null) {
        _record(
          'restore',
          LogEvents.apiHistoryImportOk,
          duration: watch.elapsed,
        );
        return true;
      }
      _run = pending['run'] as String;
      _jobs.addAll(
        _checkpoints
            .where((c) => c['run'] == _run)
            .map(Map<String, dynamic>.of),
      );
      _missingJobs = max(0, (pending['runTotal'] as int) - _jobs.length);
      _publishRun(paused: true, total: pending['runTotal'] as int);
      _record(
        'run_paused',
        LogEvents.apiHistoryImportDegraded,
        duration: watch.elapsed,
        reason: 'app_closed',
      );
      _record('restore', LogEvents.apiHistoryImportOk, duration: watch.elapsed);
      return true;
      // log-hygiene: ignore failure is logged by _error or _sessionFailed below
    } catch (error) {
      if (!_current(generation)) return false;
      _error('restore', error, duration: watch.elapsed);
      _restoreFailed = true;
      if (ref.mounted) _publish(phase: HermesHistoryListPhase.failed);
      return false;
    }
  }

  /// The screen calls this explicitly; settings only reads the provider state.
  Future<void> open() async {
    if (_opened) return;
    _opened = true;
    await reload();
  }

  Future<void> reload() async {
    final generation = _generation;
    if (_listing) return;
    _listing = true;
    _pages = 0;
    _allImportedShown = false;
    try {
      if (_restoreFailed) _restored = _restore(generation);
      if (!await _restored || !_current(generation)) return;
      _publish(phase: HermesHistoryListPhase.loading, listTimedOut: false);
      if (!await _listPage(generation, first: true)) return;
      // Metadata only: publish every page, then stop at 500 sessions. The
      // existing explicit Show more action handles inventories past the cap.
      while (_current(generation) && _next != null && _pages < 25) {
        if (!await _listPage(generation)) return;
      }
      if (_current(generation)) {
        _publish(loadingMore: false);
        _record('list_complete', LogEvents.apiHistoryImportOk);
        _recordAllImported();
      }
    } finally {
      if (_current(generation)) _listing = false;
    }
  }

  Future<void> showMore() async {
    final generation = _generation;
    if (_listing || _next == null) return;
    _listing = true;
    _publish(loadingMore: true);
    try {
      if (await _listPage(generation) && _current(generation)) {
        _publish(loadingMore: false);
        _recordAllImported();
      }
    } finally {
      if (_current(generation)) _listing = false;
    }
  }

  Future<bool> _listPage(int generation, {bool first = false}) async {
    final operation = first ? 'list' : 'list_more';
    final watch = Stopwatch()..start();
    _record(operation, LogEvents.apiHistoryImportStarted);
    try {
      final result = await _port.list(gateway, first ? '' : _next!);
      if (!_current(generation)) return false;
      _pages++;
      _next = result['next'] as String?;
      final rows = {
        if (!first)
          for (final c in state.conversations) c.session: c,
        for (final c in _rows(result)) c.session: c,
      };
      final sorted = rows.values.toList()
        ..sort((a, b) {
          final started = b.startedAt.compareTo(a.startedAt);
          return started == 0 ? a.session.compareTo(b.session) : started;
        });
      _publish(
        phase: HermesHistoryListPhase.ready,
        conversations: sorted,
        loadingMore: _next != null,
      );
      _record(operation, LogEvents.apiHistoryImportOk, duration: watch.elapsed);
      return true;
      // log-hygiene: ignore failure is logged by _error below
    } catch (error) {
      if (!_current(generation)) return false;
      _error(operation, error, duration: watch.elapsed);
      _publish(
        phase: HermesHistoryListPhase.failed,
        loadingMore: false,
        listTimedOut: error is TimeoutException,
      );
      return false;
    }
  }

  void _recordAllImported() {
    if (!state.allImported || _allImportedShown) return;
    _allImportedShown = true;
    _record(
      'all_imported',
      LogEvents.apiHistoryImportOk,
      events: state.conversations.length,
    );
  }

  /// The pairing offer shares the catalog and its diagnostic sink. Nothing
  /// from the displayed titles or arbitrary platform tokens enters the log.
  void recordOffer(String outcome, {String? reason}) {
    _record(
      'offer',
      LogEvents.apiHistoryImportOk,
      reason: reason,
      outcome: outcome,
      events: state.selectable.length,
      platforms: state.selectable.map((c) => c.platform).toSet().length,
    );
  }

  List<HermesPastConversation> _rows(Map<String, dynamic> result) => [
    for (final raw in result['sessions'] as List)
      HermesPastConversation(
        session: raw['session'] as String,
        title: raw['title'] as String?,
        platform: raw['importedFrom'] as String,
        startedAt: DateTime.fromMillisecondsSinceEpoch(raw['startedAt'] as int),
        messageCount: raw['messageCount'] as int,
        status: _status(raw['session'] as String),
      ),
  ];

  HermesPastConversationStatus _status(String session) {
    if (_failures.contains(session)) return HermesPastConversationStatus.failed;
    final checkpoint =
        _jobs.where((c) => c['session'] == session).firstOrNull ??
        _checkpoints.where((c) => c['session'] == session).firstOrNull;
    if (checkpoint?['state'] == 'complete') {
      return HermesPastConversationStatus.imported;
    }
    if (_activeSession == session && state.running) {
      return HermesPastConversationStatus.importing;
    }
    if (_jobs.any((c) => c['session'] == session)) {
      return HermesPastConversationStatus.queued;
    }
    return HermesPastConversationStatus.available;
  }

  bool get _locked => state.running || (state.run?.paused ?? false);
  void toggle(String session) {
    if (_locked || !state.selectable.any((c) => c.session == session)) return;
    final selected = {...state.selected};
    if (!selected.remove(session)) selected.add(session);
    _publish(selected: selected);
  }

  void selectAll() {
    if (!_locked) {
      _publish(selected: state.selectable.map((c) => c.session).toSet());
    }
  }

  void clearSelection() {
    if (!_locked) _publish(selected: {});
  }

  Future<void> importSelected() async {
    final generation = _generation;
    if (_locked || _work != null || state.selected.isEmpty) return;
    _lease = ref.keepAlive();
    _run = _randomId();
    _jobs.clear();
    _retryFailed = state.selected.any(_failures.contains);
    _failures.clear();
    _missingJobs = 0;
    _cancelRequested = false;
    _clock
      ..reset()
      ..start();
    final sessions = state.selected.toList();
    for (final session in sessions) {
      _setStatus(session, HermesPastConversationStatus.queued);
    }
    _publishRun(total: sessions.length);
    _record('run_started', LogEvents.apiHistoryImportStarted);
    _work = _beginAndPage(sessions);
    await _work;
    if (_current(generation)) _work = null;
  }

  Future<void> _beginAndPage(List<String> sessions) async {
    final generation = _generation;
    _jobs.addAll([
      for (final session in sessions)
        {'session': session, 'job': _randomId(), 'state': 'pending'},
    ]);
    var unknown = false;
    // Begin all jobs before requesting text. An unknown begin retains its job
    // ID so an explicit resume retries the same durable intent.
    for (final job in _jobs) {
      if (!await _beginJob(job)) unknown = true;
      if (!_current(generation)) return;
      if (_cancelRequested) {
        await _pause(job);
        return;
      }
    }
    if (unknown) {
      _pauseUnknown();
      return;
    }
    await _pageJobs();
  }

  Future<bool> _beginJob(Map<String, dynamic> job) async {
    final generation = _generation;
    final session = job['session'] as String;
    try {
      final result = await _port.begin(
        gateway,
        session,
        job['job'] as String,
        _run!,
        state.run!.total,
      );
      if (!_current(generation)) return false;
      job.addAll({...result, 'session': session});
      _remember(job);
      _setStatus(
        session,
        job['state'] == 'complete'
            ? HermesPastConversationStatus.imported
            : HermesPastConversationStatus.queued,
      );
      return true;
      // log-hygiene: ignore failure is logged by _error or _sessionFailed below
    } catch (error) {
      if (!_current(generation)) return false;
      if (error is TimeoutException) {
        _error('session_begin', error);
        return false;
      }
      _sessionFailed(session, error);
      return true;
    }
  }

  void _pauseUnknown() {
    _activeSession = null;
    for (final job in _jobs.where(
      (j) => j['state'] != 'complete' && !_failures.contains(j['session']),
    )) {
      _setStatus(job['session'] as String, HermesPastConversationStatus.queued);
    }
    _publishRun(paused: true);
    _record(
      'run_paused',
      LogEvents.apiHistoryImportDegraded,
      reason: _cancelRequested ? 'cancelled' : 'timeout_unknown',
    );
    _release();
  }

  Future<void> _pageJobs() async {
    final generation = _generation;
    for (final job in _jobs) {
      if (!_current(generation)) return;
      if (job['state'] == 'complete' || _failures.contains(job['session'])) {
        continue;
      }
      if (_cancelRequested) {
        await _pause(job);
        return;
      }
      final session = job['session'] as String;
      _activeSession = session;
      _setStatus(session, HermesPastConversationStatus.importing);
      try {
        while (job['state'] != 'complete') {
          final result = await _port.page(
            gateway,
            job['conversationId'] as int,
          );
          if (!_current(generation)) return;
          job['state'] = result['state'];
          _remember(job);
          _record(
            'page_committed',
            LogEvents.apiHistoryImportOk,
            events: (result['events'] as List? ?? []).length,
          );
          if (job['state'] == 'complete') {
            _activeSession = null;
            _setStatus(session, HermesPastConversationStatus.imported);
            _publishRun();
            _record('session_complete', LogEvents.apiHistoryImportOk);
          }
          if (_cancelRequested) {
            await _pause(job);
            return;
          }
        }
        // log-hygiene: ignore failure is logged by _error or _sessionFailed below
      } catch (error) {
        if (!_current(generation)) return;
        if (_cancelRequested) {
          _error('session_page', error);
          await _pause(job);
          return;
        }
        if (error is TimeoutException) {
          _error('session_page', error);
          _pauseUnknown();
          return;
        }
        if (!_current(generation)) return;
        _sessionFailed(session, error);
      }
    }
    _publishRun();
    _publish(selected: {..._failures});
    _recordAllImported();
    _record('run_finished', LogEvents.apiHistoryImportOk);
    _release();
  }

  Future<void> cancel() async {
    if (!state.running || _cancelRequested) return;
    _cancelRequested = true;
    _publishRun(cancelling: true);
    // Serialize with the in-flight page: a late page cannot undo durable cancel.
    await _work;
  }

  Future<void> _pause(Map<String, dynamic> job) async {
    final generation = _generation;
    try {
      if (job['state'] != 'complete') {
        final result = await _port.control(
          gateway,
          'cancel',
          job['job'] as String,
        );
        if (!_current(generation)) return;
        job['state'] = result['state'];
      }
      _record('run_cancelled', LogEvents.apiHistoryImportCancelled);
      // log-hygiene: ignore failure is logged by _error or _sessionFailed below
    } catch (error) {
      if (!_current(generation)) return;
      _error('cancel', error);
    } finally {
      if (_current(generation)) _pauseUnknown();
    }
  }

  Future<void> resume() async {
    final generation = _generation;
    if (state.run?.paused != true || _work != null) return;
    _lease = ref.keepAlive();
    _cancelRequested = false;
    _failures.clear();
    _clock
      ..reset()
      ..start();
    _publishRun();
    _record('run_resumed', LogEvents.apiHistoryImportStarted);
    _work = _resumeAndPage();
    await _work;
    if (_current(generation)) _work = null;
  }

  Future<void> _resumeAndPage() async {
    final generation = _generation;
    // A begin reply may have committed after the page timed out or closed.
    try {
      final saved = await _port.checkpoints(gateway);
      if (!_current(generation)) return;
      for (final checkpoint in saved.where((c) => c['run'] == _run)) {
        final existing = _jobs
            .where((j) => j['job'] == checkpoint['job'])
            .firstOrNull;
        if (existing == null) {
          _jobs.add(Map<String, dynamic>.of(checkpoint));
        } else {
          existing.addAll(checkpoint);
        }
        if (checkpoint['state'] == 'complete') {
          _setStatus(
            checkpoint['session'] as String,
            HermesPastConversationStatus.imported,
          );
        }
      }
      _missingJobs = max(0, state.run!.total - _jobs.length);
      _publishRun();
      if (_missingJobs > 0) {
        _error('session_failed', StateError('history_checkpoint_missing'));
      }
      // log-hygiene: ignore failure is logged by _error below
    } catch (error) {
      if (!_current(generation)) return;
      _error('restore', error);
      _pauseUnknown();
      return;
    }
    for (final job in _jobs.where((c) => c['state'] != 'complete')) {
      if (job['state'] == 'pending') {
        if (!await _beginJob(job)) {
          if (_current(generation)) _pauseUnknown();
          return;
        }
        if (!_current(generation)) return;
        if (job['state'] != 'cancelled') continue;
      }
      try {
        // Explicit resume also resolves an unknown cancel outcome after timeout.
        final result = await _port.control(
          gateway,
          'resume',
          job['job'] as String,
        );
        if (!_current(generation)) return;
        job['state'] = result['state'];
        if (job['state'] == 'complete') {
          _setStatus(
            job['session'] as String,
            HermesPastConversationStatus.imported,
          );
        }
        // log-hygiene: ignore failure is logged by _error or _sessionFailed below
      } catch (error) {
        if (!_current(generation)) return;
        if (error is TimeoutException) {
          _error('session_resume', error);
          _pauseUnknown();
          return;
        }
        _sessionFailed(job['session'] as String, error);
      }
    }
    if (_current(generation)) await _pageJobs();
  }

  void _sessionFailed(String session, Object error) {
    if (_activeSession == session) _activeSession = null;
    _failures.add(session);
    _setStatus(session, HermesPastConversationStatus.failed);
    _publishRun();
    _error('session_failed', error);
  }

  void _remember(Map<String, dynamic> job) {
    _checkpoints = [
      for (final c in _checkpoints)
        if (c['session'] != job['session']) c,
      Map<String, dynamic>.of(job),
    ];
  }

  void _release() {
    _lease?.close();
    _lease = null;
  }

  static String _randomId() {
    final random = Random.secure();
    return List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  bool _current(int generation) => ref.mounted && generation == _generation;

  void _publishRun({bool paused = false, bool cancelling = false, int? total}) {
    if (!ref.mounted) return;
    _publish(
      run: HermesHistoryImportRun(
        done: _jobs.where((c) => c['state'] == 'complete').length,
        total: total ?? state.run!.total,
        failed: _failures.length + _missingJobs,
        paused: paused,
        cancelling: cancelling,
      ),
    );
  }

  void _setStatus(String session, HermesPastConversationStatus status) {
    if (!ref.mounted) return;
    _publish(
      conversations: [
        for (final c in state.conversations)
          if (c.session == session)
            HermesPastConversation(
              session: c.session,
              title: c.title,
              platform: c.platform,
              startedAt: c.startedAt,
              messageCount: c.messageCount,
              status: status,
            )
          else
            c,
      ],
    );
  }

  void _publish({
    HermesHistoryListPhase? phase,
    List<HermesPastConversation>? conversations,
    Set<String>? selected,
    bool? loadingMore,
    HermesHistoryImportRun? run,
    bool? listTimedOut,
  }) {
    state = HermesHistoryImportViewState(
      phase: phase ?? state.phase,
      conversations: conversations ?? state.conversations,
      selected: selected ?? state.selected,
      hasMore: _next != null,
      loadingMore: loadingMore ?? state.loadingMore,
      run: run ?? state.run,
      listTimedOut: listTimedOut ?? state.listTimedOut,
    );
  }

  void _record(
    String operation,
    LogEvent event, {
    int events = 0,
    Duration? duration,
    String? reason,
    String? outcome,
    int? platforms,
  }) {
    _diagnostics(
      event,
      fields: {
        'operation': LogValue.token(operation),
        if (reason != null) 'reason': LogValue.token(reason),
        if (outcome != null) 'outcome': LogValue.token(outcome),
        if (platforms != null) 'platforms': LogValue.count(platforms),
        'pages': LogValue.count(_pages),
        'sessions': LogValue.count(state.conversations.length),
        'capReached': LogValue.flag(_pages >= 25 && _next != null),
        'retryFailed': LogValue.flag(_retryFailed),
        'selected': LogValue.count(state.selected.length),
        'done': LogValue.count(state.run?.done ?? 0),
        'failed': LogValue.count(state.run?.failed ?? 0),
        'total': LogValue.count(state.run?.total ?? 0),
        'count': LogValue.count(events),
        'state': LogValue.token(
          state.run == null
              ? 'catalog'
              : state.run?.paused == true
              ? 'paused'
              : state.run?.finished == true
              ? 'finished'
              : 'active',
        ),
        'durationMs': LogValue.elapsed(duration ?? _clock.elapsed),
      },
    );
  }

  void _error(String operation, Object error, {Duration? duration}) {
    _diagnostics(
      error is TimeoutException
          ? LogEvents.apiHistoryImportTimedOut
          : LogEvents.apiHistoryImportFailed,
      fields: {
        'operation': LogValue.token(operation),
        'reason': LogValue.name(historyImportFault(error)),
        if (error is HermesE2eRemoteRefusal)
          'connectorCode': LogValue.token(error.connectorCode),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(
          error is LoggableError
              ? error.errorCode
              : AppErrorCode.asyncReadFailed,
        ),
        'done': LogValue.count(state.run?.done ?? 0),
        'failed': LogValue.count(state.run?.failed ?? 0),
        'total': LogValue.count(state.run?.total ?? 0),
        'durationMs': LogValue.elapsed(duration ?? _clock.elapsed),
      },
    );
  }
}
