// SPDX-License-Identifier: MIT
import 'dart:async';

import 'add_code_diagnostics.dart';
import 'protocol/protocol.dart';

/// Delivery hints never confer consent. The owning service still verifies status.
/// A single reader drains one coalesced hint after an outstanding refresh.
final class AddCodeRefresh {
  AddCodeRefresh({
    required this.refresh,
    this.side,
    this.queuedReadDelays = _queuedReadDelays,
  });
  final List<Duration> queuedReadDelays;
  final String? side;
  final Future<void> Function() refresh;
  Timer? _timer, _queuedReadTimer;
  Duration _fallback = const Duration(seconds: 25);
  bool _closed = false, _queued = false, _running = false;
  bool _queuedReadPending = false;
  bool get queuedReadScheduled => _queuedReadTimer != null;
  int _step = 5;
  List<int> _burst = _offsets;
  bool _ticketPending = false;
  bool _foreground = false;

  void setForeground(bool visible) {
    if (_foreground == visible || _closed) return;
    _foreground = visible;
    addCodeEvent(
      AddCodeOperation.reconcile,
      'foreground_changed',
      side: side,
      enabled: visible,
    );
    if (visible && _timer != null) {
      _timer?.cancel();
      _schedule(const Duration(seconds: 5));
    }
  }

  int _queuedReadStep = 0;
  bool _nextUrgent = false;
  bool get idleRead => _running && !_urgent;
  bool _urgent = true;
  static const _offsets = [1, 2, 3, 5, 8];
  static const _queuedReadDelays = [
    Duration(seconds: 1),
    Duration(seconds: 2),
    Duration(seconds: 3),
    Duration(seconds: 5),
  ];

  void start() {
    if (_closed || _timer != null || _queuedReadPending) return;
    _schedule(const Duration(seconds: 25));
  }

  void expectPeer({Duration fallback = const Duration(seconds: 25)}) {
    if (_closed) return;
    _timer?.cancel();
    _burst = _offsets;
    _step = 0;
    _fallback = fallback;
    addCodeEvent(AddCodeOperation.reconcile, 'peer_wait_started', side: side);
    if (_queuedReadPending) {
      if (_queuedReadTimer == null) _schedule(_fallback);
      return;
    }
    _schedule(const Duration(seconds: 1));
  }

  /// Ticket bootstrap has no socket receiver. Four early exact retrievals
  /// replace the idle timer; repeated pending replies cannot restart the burst.
  void expectTicket() {
    if (_closed || _ticketPending) return;
    _ticketPending = true;
    _burst = const [1, 2, 3, 5];
    _step = 0;
    _fallback = const Duration(seconds: 25);
    _timer?.cancel();
    _schedule(const Duration(seconds: 1));
  }

  void ticketComplete() {
    if (!_ticketPending) return;
    _ticketPending = false;
    _step = _burst.length;
    _timer?.cancel();
    if (!_closed) _schedule(_fallback);
  }

  /// Pending is relay queue state, not a peer observation. Retrieving the
  /// exact signed response must not wait for the next idle fallback or hint.
  /// The service still admits every retrieval against its durable allowance.
  void retryQueued() {
    if (_closed) return;
    // One immutable queued observation replaces burst/idle observations until
    // it completes. Parallel clocks otherwise spend the allowance twice and
    // can also starve the survivor's independent verification requests.
    _queuedReadPending = true;
    _step = _burst.length;
    _timer?.cancel();
    _timer = null;
    if (_queuedReadTimer != null) return;
    // Repeated pending replies mean the connector has not drained this read.
    // Leave shared verification capacity for survivor recovery instead of
    // spending the whole allowance before the peer can commit.
    final delay = _queuedReadStep < queuedReadDelays.length
        ? queuedReadDelays[_queuedReadStep++]
        : queuedReadDelays.last;
    addCodeEvent(
      AddCodeOperation.reconcile,
      'queued_read_scheduled',
      side: side,
      waitingFor: 'queued_status',
      pollInterval: delay,
    );
    _queuedReadTimer = Timer(delay, () {
      _queuedReadTimer = null;
      // The service may return without retrying after a quota/HTTP refusal.
      // Keep expiry and restored capacity observable in that case. A pending
      // response replaces this safety fallback with its bounded retrieval.
      _schedule(_fallback);
      notice();
    });
  }

  void queuedReadComplete() {
    if (!_queuedReadPending) return;
    _queuedReadPending = false;
    _queuedReadStep = 0;
    _queuedReadTimer?.cancel();
    _queuedReadTimer = null;
    _timer?.cancel();
    if (!_closed) _schedule(_fallback);
  }

  void _schedule(Duration delay) {
    if (_foreground && delay > const Duration(seconds: 5)) {
      delay = const Duration(seconds: 5);
    }
    addCodeEvent(
      AddCodeOperation.reconcile,
      'refresh_scheduled',
      side: side,
      pollInterval: delay,
      enabled: true,
      waitingFor: _ticketPending
          ? 'ticket_result'
          : _step < _burst.length
          ? 'peer_transition'
          : 'idle_fallback',
    );
    _timer = Timer(delay, () {
      _timer = null;
      notice(urgent: _step < _burst.length);
      final previous = _step < _burst.length ? _burst[_step] : 0;
      _step++;
      final next = _step < _burst.length
          ? Duration(seconds: _burst[_step] - previous)
          : _fallback;
      _schedule(next);
    });
  }

  void notice({bool urgent = true}) {
    if (_closed) return;
    _nextUrgent = _nextUrgent || urgent;
    if (_queued) return;
    _queued = true;
    scheduleMicrotask(_drain);
  }

  Future<void> _drain() async {
    if (_closed || _running) return;
    _running = true;
    try {
      while (_queued && !_closed) {
        _queued = false;
        _urgent = _nextUrgent;
        _nextUrgent = false;
        // The service owns error reporting and its pending/terminal projection.
        await refresh();
      }
    } finally {
      _running = false;
    }
  }

  void close() {
    _closed = true;
    _timer?.cancel();
    _queuedReadTimer?.cancel();
  }
}

/// Sliding endpoint allowance leaves four spare reads under the shared 64/10m
/// quota. Monotonic ages survive clock jumps; recovery conservatively retains
/// their last saved remaining waits rather than refunding uncertain elapsed time.
final class AddCodeStatusBudget {
  AddCodeStatusBudget({required this.boot, required this.now});
  final String boot;
  final int Function() now;

  bool take(
    Map<String, dynamic> record,
    String side, {
    bool idle = false,
    int reserve = 0,
    Duration idleInterval = Duration.zero,
  }) {
    final time = now();
    final saved = record['statusReadBudget'] as Map<String, dynamic>?;
    final elapsed = saved?['boot'] == boot
        ? (time - (saved!['sample'] as int)).clamp(0, 600000)
        : 0;
    final waits =
        (saved?['waits'] as List? ??
                // Older clients did not account for reads. Reserve their unknown usage
                // for one window; a restart must never restore a full allowance.
                List.filled(
                  record.containsKey('statusReads')
                      ? record['statusReads'] as int
                      : 30,
                  600000,
                ))
            .cast<int>()
            .map((remaining) => remaining - elapsed)
            .where((remaining) => remaining > 0)
            .toList();
    // Idle fallback cannot consume the six reads reserved for transition hints
    // and local actions near the end of a long offer/comparison wait.
    final limit = (30 - reserve).clamp(0, idle ? 24 : 30);
    final idleWait = ((saved?['idleWait'] as int? ?? 0) - elapsed).clamp(
      0,
      600000,
    );
    final paced = idle && idleWait > 0;
    final admitted = waits.length < limit && !paced;
    if (admitted) waits.add(600000);
    record['statusReads'] = waits.length;
    record['statusReadBudget'] = {
      'boot': boot,
      'sample': saved?['boot'] == boot
          ? (time > (saved!['sample'] as int) ? time : saved['sample'])
          : time,
      'waits': waits,
      'idleWait': admitted && idle ? idleInterval.inMilliseconds : idleWait,
    };
    addCodeEvent(
      AddCodeOperation.reconcile,
      paced
          ? 'status_read_paced'
          : admitted
          ? 'status_read_admitted'
          : waits.length < 30
          ? 'status_read_reserved'
          : 'status_budget_exhausted',
      side: side,
      count: waits.length,
      enabled: admitted,
    );
    return admitted;
  }
}

final _statusClock = Stopwatch()..start();
final _statusBudget = AddCodeStatusBudget(
  boot: hex(randomBytes(16)),
  now: () => _statusClock.elapsedMilliseconds,
);
bool takeAddCodeStatusRead(
  Map<String, dynamic> record,
  String side, {
  bool idle = false,
  int reserve = 0,
  Duration idleInterval = Duration.zero,
}) => _statusBudget.take(
  record,
  side,
  idle: idle,
  reserve: reserve,
  idleInterval: idleInterval,
);

/// Relay charges every exact ticket retry: six per minute, thirty lifetime.
/// A restart retains unknown elapsed waits; manual checks share this journal.
final class AddCodeTicketBudget {
  AddCodeTicketBudget({required this.boot, required this.now});
  final String boot;
  final int Function() now;

  bool take(Map<String, dynamic> record) {
    final time = now();
    final saved = record['ticketReadBudget'] as Map<String, dynamic>?;
    final elapsed = saved?['boot'] == boot
        ? (time - (saved!['sample'] as int)).clamp(0, 60000)
        : 0;
    // As with status allowance recovery, an older unaccounted journal must
    // not mint a fresh lifetime quota. Fresh attempts initialize this to zero.
    final reads = record['ticketReads'] as int? ?? 30;
    final waits =
        (saved?['waits'] as List? ?? List.filled(reads.clamp(0, 6), 60000))
            .cast<int>()
            .map((remaining) => remaining - elapsed)
            .where((remaining) => remaining > 0)
            .toList();
    final admitted = reads < 30 && waits.length < 6;
    if (admitted) waits.add(60000);
    record['ticketReads'] = reads + (admitted ? 1 : 0);
    record['ticketReadBudget'] = {'boot': boot, 'sample': time, 'waits': waits};
    addCodeEvent(
      AddCodeOperation.ticket,
      admitted ? 'ticket_read_admitted' : 'ticket_read_reserved',
      side: 'joiner',
      count: record['ticketReads'],
      enabled: admitted,
    );
    return admitted;
  }
}

final _ticketBudget = AddCodeTicketBudget(
  boot: _statusBudget.boot,
  now: () => _statusClock.elapsedMilliseconds,
);
bool takeAddCodeTicketRead(Map<String, dynamic> record) =>
    _ticketBudget.take(record);

/// Scoped by pair, binding and socket recipient; hints retain no authority.
/// Socket delivery wakes readers without starting a second mailbox consumer.
final class AddCodeDelivery {
  static final _reconnections = StreamController<(String, String)>.broadcast();
  static Stream<void> reconnections(String binding, String pair) =>
      _reconnections.stream
          .where((event) => event.$1 == binding && event.$2 == pair)
          .map((_) {});

  /// A new authenticated reader needs one catch-up observation. This is a wake,
  /// never evidence that the peer confirmed or that membership committed.
  static void reconnected(String binding, String pair) =>
      _reconnections.add((binding, pair));

  // Only the authenticated gateway publishes evidence. Raw socket hints keep
  // their separate channel and cannot become consent or membership authority.
  static final _evidence =
      StreamController<(String, String, Map<String, dynamic>)>.broadcast();
  static Stream<Map<String, dynamic>> evidence(String binding, String pair) =>
      _evidence.stream
          .where((event) => event.$1 == binding && event.$2 == pair)
          .map((event) => event.$3);

  static void authenticated(
    String binding,
    String pair,
    Map<String, dynamic> status,
  ) => _evidence.add((binding, pair, status));

  static final _hints =
      StreamController<(String, String, String, String?)>.broadcast();

  /// Raw socket delivery only. The actor uses IDs to avoid reading a notice
  /// already consumed by an outstanding exchange; this grants no authority.
  static Stream<String> socketFrames(String binding, String recipient) => _hints
      .stream
      .where((hint) => hint.$1 == binding && hint.$4 == recipient)
      .map((hint) => hint.$3);

  static Stream<void> watch(String binding, String pair, {String? recipient}) {
    final seen = <String>{};
    return _hints.stream
        .where(
          (hint) =>
              hint.$1 == binding &&
              hint.$2 == pair &&
              // Remember scoped deliveries even for another endpoint: the
              // gateway can report the same envelope again without its route.
              seen.add(hint.$3) &&
              (hint.$4 == null || recipient == null || hint.$4 == recipient),
        )
        .map((_) {});
  }

  static void delivered(
    String binding,
    String pair,
    String envelopeId, {
    String? recipient,
  }) => _hints.add((binding, pair, envelopeId, recipient));
}
