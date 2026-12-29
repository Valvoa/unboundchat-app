// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/logging/app_logger.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../../../core/async/bounded.dart';
import '../../logging/log_fields.dart';
import '../../logging/log_events.dart';

import 'agent_code_sandbox.dart';
import 'sandbox_reply_framer.dart';

/// Content-free categories supplied only by the trusted guardian channel.
enum CodeSandboxOwnershipStage {
  launch,
  input,
  output,
  monitor,
  admission,
  controlAdmission,
  verifyBeforePause,
  freeze,
  verifyAfterPause,
  frozenReadback,
  verifyBeforeResume,
  thaw,
  verifyAfterResume,
  thawedReadback,
  repair,
  retireVerify,
  retireThaw,
  retireSignal,
  retireBirthJoin,
  retireStop,
  retireWrapperJoin,
  unexpected,
}

enum CodeSandboxOwnershipReason {
  proofAbsent,
  proofLost,
  controlUnavailable,
  freezerUnproved,
  launchUnproved,
  capsUnproved,
  inputBound,
  outputBound,
  invalidOutput,
  birthBound,
  admissionClosed,
  controlRefused,
  invalidExecution,
  extraExecution,
  queueBound,
  invalidMessage,
  repairUnproved,
  repairInvalid,
  resourceProofAbsent,
  retirementProofLost,
  thawUnproved,
  killUnproved,
  kernelReadUnavailable,
  timedOut,
  pipeUnavailable,
  unavailable,
}

/// Cleanup could not prove that the exact native execution has retired.
/// This is an ownership debt, rather than an ordinary JavaScript failure.
final class CodeSandboxOwnershipException implements Exception {
  const CodeSandboxOwnershipException({this.stage, this.reason});
  final CodeSandboxOwnershipStage? stage;
  final CodeSandboxOwnershipReason? reason;
  @override
  String toString() => 'Code sandbox ownership unavailable.';
}

/// Owns the trusted guardian pipe and its private kernel execution scope.
///
/// The guardian stays outside the frozen scope. Only its control envelopes may
/// establish authority; all sandbox messages arrive in a separate channel.
final class CodeSandboxProcessOwner implements CodeExecutionControl {
  CodeSandboxProcessOwner._({
    required this.node,
    required this.guardian,
    required this.lifetime,
    required this.enableQuiescence,
    required this.nonce,
    required this.fixedPdf,
  });

  static Future<CodeSandboxProcessOwner> start({
    required String node,
    required String guardian,
    required Duration lifetime,
    Future<void>? cancellationSignal,
    bool enableQuiescence = true,
    bool fixedPdf = false,
  }) async {
    final random = Random.secure();
    final nonce = List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    final owner = CodeSandboxProcessOwner._(
      node: node,
      guardian: guardian,
      lifetime: lifetime,
      enableQuiescence: enableQuiescence,
      nonce: nonce,
      fixedPdf: fixedPdf,
    );
    // Attach the error observer before either the pipe or cancellation can fail.
    unawaited(
      owner._ready.future.then<void>(
        (_) {},
        onError: (Object error) {
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.agentCodeObservationTimedOut
                : LogEvents.agentCodeObservationDegraded,
            fields: asyncFailureFields(
              error,
              source: 'code_sandbox_process_owner',
              operation: 'start',
              category: 'agent',
            ),
          );
        },
      ),
    );
    owner._retirementUnknown.future.ignore();
    try {
      await owner._spawn();
      if (cancellationSignal != null) {
        final reference = WeakReference(owner);
        unawaited(
          cancellationSignal.then<void>((_) {
            final current = reference.target;
            if (current == null) return;
            current._cancelRequested = true;
            unawaited(
              current.close().then<void>(
                (_) {},
                onError: (Object error) {
                  AppLogger.instance.event(
                    error is TimeoutException
                        ? LogEvents.agentCodeObservationTimedOut
                        : LogEvents.agentCodeObservationDegraded,
                    fields: asyncFailureFields(
                      error,
                      source: 'code_sandbox_process_owner',
                      operation: 'start',
                      category: 'agent',
                    ),
                  );

                  // The original close future remains joined by start/run's owner.
                },
              ),
            );
          }),
        );
      }
      await owner._ready.future;
      return owner;
    } on Object {
      try {
        await owner.close();
      } on Object {
        throw CodeNativeCleanupDebt(
          owner: owner,
          actualRetirement: owner.actualRetirement,
        );
      }
      if (owner._cancelRequested && owner._retired) return owner;
      rethrow;
    }
  }

  final String node;
  final String guardian;
  final Duration lifetime;
  final bool enableQuiescence;
  final String nonce;
  final bool fixedPdf;
  final _actualRetirement = Completer<void>();
  Future<void> get actualRetirement => _actualRetirement.future;
  final _ready = Completer<void>();
  final _stdoutDone = Completer<void>();
  final _retirementUnknown = Completer<void>();
  final _messages = StreamController<Map<String, dynamic>>(sync: true);
  final _controls = <int, Completer<void>>{};
  Process? _process;
  Map<String, dynamic>? _receipt;
  Future<void>? _closing;
  Future<void>? _joining;
  var _unknownObserved = false;
  var _closed = false;
  var _cancelRequested = false;
  var _paused = false;
  var _desiredPaused = false;
  var _revoked = false;
  var _retired = false;
  var _failurePublished = false;
  var _nextControl = 0;
  CodeSandboxOwnershipException _ownershipFailure =
      const CodeSandboxOwnershipException();
  void Function()? _onRevoked;

  bool get cancelledBeforeReady => _cancelRequested && _closed && _retired;

  Stream<Map<String, dynamic>> get messages => _messages.stream;

  /// Categorical evidence for diagnostics/tests; contains no code or user data.
  Map<String, dynamic>? get receipt =>
      _receipt == null ? null : Map<String, dynamic>.unmodifiable(_receipt!);

  static String _birth(int pid) {
    final text = File('/proc/$pid/stat').readAsStringSync();
    return text.substring(text.lastIndexOf(')') + 2).split(' ')[19];
  }

  Future<void> _spawn() async {
    final process = await Process.start(
      node,
      [
        guardian,
        fixedPdf ? 'fixed-pdf' : 'run',
        nonce,
        '${lifetime.inMilliseconds}',
      ],
      includeParentEnvironment: false,
      environment: const {'PATH': '/usr/bin:/bin', 'LANG': 'C.UTF-8'},
    );
    _process = process;
    unawaited(
      process.stdin.done.then<void>(
        (_) {},
        onError: (Object error, StackTrace stackTrace) {
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.agentCodeObservationTimedOut
                : LogEvents.agentCodeObservationDegraded,
            fields: asyncFailureFields(
              error,
              source: 'code_sandbox_process_owner',
              operation: 'spawn',
              category: 'agent',
            ),
          );

          _pipeFailed();
        },
      ),
    );
    // The guardian envelope retains its existing 20 MiB aggregate bound.
    final framer = SandboxReplyFramer(maxBufferedBytes: 20 * 1024 * 1024);
    process.stdout.listen(
      (bytes) {
        try {
          framer.add(bytes);
          // log-hygiene: ignore _pipeFailed revokes authority and reports typed ownership debt to the joined caller.
        } on FormatException {
          _pipeFailed();
          return;
        }
        List<int>? line;
        while ((line = framer.takeLine()) != null) {
          try {
            final envelope = jsonDecode(utf8.decode(line!));
            if (envelope is! Map<String, dynamic>) {
              throw const CodeSandboxOwnershipException();
            }
            _receive(envelope);
            // log-hygiene: ignore _pipeFailed revokes authority and reports typed ownership debt to the joined caller.
          } on Object {
            _pipeFailed();
          }
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        AppLogger.instance.event(
          error is TimeoutException
              ? LogEvents.agentCodeObservationTimedOut
              : LogEvents.agentCodeObservationDegraded,
          fields: asyncFailureFields(
            error,
            source: 'code_sandbox_process_owner',
            operation: 'spawn',
            category: 'agent',
          ),
        );

        _pipeFailed();
      },
      onDone: () {
        if (!_retired) _pipeFailed();
        if (!_stdoutDone.isCompleted) _stdoutDone.complete();
        unawaited(_messages.close());
      },
    );
    process.stderr.listen((_) {});
    unawaited(
      process.exitCode.then<void>((_) {
        if (!_retired) _pipeFailed();
      }),
    );
  }

  void _receive(Map<String, dynamic> envelope) {
    if (envelope['channel'] == 'sandbox') {
      final data = envelope['data'];
      if (data is! Map<String, dynamic>) {
        throw const CodeSandboxOwnershipException();
      }
      if (!_closed) _messages.add(data);
      return;
    }
    if (envelope['channel'] != 'owner') {
      throw const CodeSandboxOwnershipException();
    }
    switch (envelope['event']) {
      case 'ready':
        final receipt = envelope['receipt'];
        final process = _process;
        if (receipt is! Map<String, dynamic> ||
            process == null ||
            receipt['nonce'] != nonce ||
            receipt['unit'] != 'unboundchat-code-$nonce.service' ||
            receipt['guardianPid'] != process.pid ||
            receipt['guardianBirth'] != _birth(process.pid) ||
            receipt['directoryFd'] is! int ||
            receipt['mainPid'] is! int ||
            receipt['mainBirth'] is! String ||
            receipt['invocation'] is! String ||
            receipt['cgroup'] is! String ||
            receipt['dev'] is! String ||
            receipt['ino'] is! String ||
            receipt['wrapperPid'] is! int ||
            receipt['wrapperBirth'] is! String ||
            receipt['ledgerRevision'] is! int ||
            (receipt['ledgerRevision'] as int) < 1 ||
            _receipt != null) {
          throw const CodeSandboxOwnershipException();
        }
        receipt['liveBirths'] = _validatedBirths(receipt['liveBirths']);
        _receipt = receipt;
        if (!_closed && !_ready.isCompleted) _ready.complete();
        break;
      case 'birthLedger':
        final receipt = _receipt;
        if (receipt == null ||
            envelope['nonce'] != nonce ||
            envelope['unit'] != receipt['unit'] ||
            envelope['invocation'] != receipt['invocation'] ||
            envelope['cgroup'] != receipt['cgroup'] ||
            envelope['dev'] != receipt['dev'] ||
            envelope['ino'] != receipt['ino'] ||
            envelope['guardianPid'] != receipt['guardianPid'] ||
            envelope['guardianBirth'] != receipt['guardianBirth'] ||
            envelope['ledgerRevision'] is! int ||
            (envelope['ledgerRevision'] as int) <=
                (receipt['ledgerRevision'] as int)) {
          throw const CodeSandboxOwnershipException();
        }
        receipt['liveBirths'] = _validatedBirths(envelope['liveBirths']);
        receipt['ledgerRevision'] = envelope['ledgerRevision'];
        break;
      case 'pause':
      case 'resume':
        final id = envelope['id'];
        final completion = _controls.remove(id);
        if (completion == null || _closed || _revoked) {
          throw const CodeSandboxOwnershipException();
        }
        _paused = envelope['event'] == 'pause' && _desiredPaused;
        if (_paused && !isPaused) {
          completion.completeError(_ownershipFailure);
        } else {
          completion.complete();
        }
        break;
      case 'revoked':
        _readFailureCategories(envelope);
        if (envelope.containsKey('stage') && envelope.containsKey('reason')) {
          _pipeFailed();
        } else {
          _revoke();
        }
        break;
      case 'retired':
        if (envelope['unit'] != 'unboundchat-code-$nonce.service') {
          throw const CodeSandboxOwnershipException();
        }
        _retired = true;
        _revoke();
        break;
      case 'unknown':
        _readFailureCategories(envelope);
        if (!_retirementUnknown.isCompleted) {
          _retirementUnknown.completeError(_retirementError);
        }
        _pipeFailed();
        break;
      default:
        throw const CodeSandboxOwnershipException();
    }
  }

  static List<Map<String, dynamic>> _validatedBirths(Object? value) {
    if (value is! List || value.length > 128) {
      throw const CodeSandboxOwnershipException();
    }
    final seen = <String>{};
    final births = <Map<String, dynamic>>[];
    for (final item in value) {
      if (item is! Map<String, dynamic> ||
          item['pid'] is! int ||
          (item['pid'] as int) <= 0 ||
          item['birth'] is! String ||
          !RegExp(r'^\d+$').hasMatch(item['birth'] as String) ||
          !seen.add('${item['pid']}:${item['birth']}')) {
        throw const CodeSandboxOwnershipException();
      }
      births.add(
        Map<String, dynamic>.unmodifiable({
          'pid': item['pid'],
          'birth': item['birth'],
        }),
      );
    }
    return List<Map<String, dynamic>>.unmodifiable(births);
  }

  void _readFailureCategories(Map<String, dynamic> envelope) {
    if (!envelope.containsKey('stage') && !envelope.containsKey('reason')) {
      return;
    }
    _ownershipFailure = CodeSandboxOwnershipException(
      stage: _category(CodeSandboxOwnershipStage.values, envelope['stage']),
      reason: _category(CodeSandboxOwnershipReason.values, envelope['reason']),
    );
  }

  Object get _retirementError =>
      _ownershipFailure.reason == CodeSandboxOwnershipReason.timedOut
      ? TimeoutException('Native retirement remains unproved.')
      : _ownershipFailure;

  static T _category<T extends Enum>(List<T> values, Object? value) {
    for (final category in values) {
      if (category.name == value) {
        return category;
      }
    }
    throw const CodeSandboxOwnershipException();
  }

  void _pipeFailed() {
    _revoke();
    if (!_ready.isCompleted) {
      _ready.completeError(_ownershipFailure);
    }
    if (!_failurePublished && !_closed && !_messages.isClosed) {
      _failurePublished = true;
      _messages.addError(_ownershipFailure);
    }
  }

  void _revoke() {
    _paused = false;
    _desiredPaused = false;
    if (!_ready.isCompleted) {
      _ready.completeError(_ownershipFailure);
    }
    for (final completion in _controls.values) {
      if (!completion.isCompleted) {
        completion.completeError(_ownershipFailure);
      }
    }
    _controls.clear();
    if (!_revoked) {
      _revoked = true;
      _onRevoked?.call();
    }
  }

  @override
  bool get supported =>
      enableQuiescence && _receipt != null && !_closed && !_revoked;

  @override
  bool get isPaused {
    if (!supported || !_paused) return false;
    final proof = _receipt!;
    try {
      final pid = proof['guardianPid'] as int;
      if (_birth(pid) != proof['guardianBirth']) {
        throw const CodeSandboxOwnershipException();
      }
      final root = '/proc/$pid/fd/${proof['directoryFd']}';
      final freeze = File('$root/cgroup.freeze').readAsStringSync().trim();
      final events = File('$root/cgroup.events').readAsStringSync();
      if (freeze != '1' ||
          !RegExp(r'^frozen 1$', multiLine: true).hasMatch(events)) {
        throw const CodeSandboxOwnershipException();
      }
      return true;
      // log-hygiene: ignore revoked callback removes the refund synchronously; close retains/join exact scope cleanup authority.
    } on Object {
      _pipeFailed();
      return false;
    }
  }

  @override
  set onRevoked(void Function()? callback) {
    _onRevoked = callback;
    if (_revoked) callback?.call();
  }

  void _write(Map<String, Object?> message) {
    if (_closed || _revoked || _receipt == null) {
      throw const CodeSandboxOwnershipException();
    }
    final text = jsonEncode(message);
    if (fixedPdf && utf8.encode(text).length + 1 > 64 * 1024 * 1024) {
      throw const CodeSandboxOwnershipException(
        reason: CodeSandboxOwnershipReason.inputBound,
      );
    }
    _process!.stdin.writeln(text);
  }

  void send(Map<String, Object?> data) =>
      _write({'type': 'input', 'data': data});

  Future<void> _control(String action) {
    if (!supported || _controls.length >= 8) {
      return Future<void>.error(const CodeSandboxOwnershipException());
    }
    _desiredPaused = action == 'pause';
    if (action == 'resume') {
      _paused = false; // Revoke refund before thaw begins.
    }
    final id = ++_nextControl;
    final completion = Completer<void>();
    _controls[id] = completion;
    try {
      _write({'type': action, 'id': id});
      // log-hygiene: ignore completion reports the failure to the actual joined control caller.
    } on Object catch (error, stackTrace) {
      _controls.remove(id);
      completion.completeError(error, stackTrace);
    }
    return completion.future;
  }

  @override
  Future<void> pause() => _control('pause');
  @override
  Future<void> resume() => _control('resume');

  Future<void> close() {
    if (_actualRetirement.isCompleted) return _actualRetirement.future;
    if (_closing case final existing?) return existing;
    _closed = true;
    _revoke();
    final join = _joining ??= _join();
    final observed = _unknownObserved
        ? join
        : Future.any([join, _retirementUnknown.future]);
    _unknownObserved = true;
    // The observer may report UNKNOWN while the same actual join repairs the
    // exact scope. A rejected observer must not poison a later close attempt.
    return _closing =
        bounded<void>(
          observed,
          within: const Duration(seconds: 15),
          onTimeout: LogEvents.agentCodeSandboxRunTimedOut,
          fields: {'phase': LogValue.token('native_retirement')},
        ).then<void>(
          (_) {},
          onError: (Object error, StackTrace stack) {
            _closing = null;
            Error.throwWithStackTrace(error, stack);
          },
        );
  }

  Future<void> _join() async {
    try {
      await _close();
    } finally {
      if (!_actualRetirement.isCompleted) _joining = null;
    }
  }

  Future<void> _close() async {
    final process = _process;
    if (process == null) {
      if (!_actualRetirement.isCompleted) _actualRetirement.complete();
      return;
    }
    TimeoutException? deadline;
    try {
      await bounded<void>(
        process.stdin.close(),
        within: const Duration(seconds: 5),
        onTimeout: LogEvents.agentCodeSandboxRunTimedOut,
        fields: {'phase': LogValue.token('guardian_input_close')},
      );
      // log-hygiene: ignore the saved timeout is rethrown after exact repair and the actual retirement join.
    } on TimeoutException catch (error) {
      deadline = error;
      // log-hygiene: ignore broken guardian pipe is reconciled using the retained exact receipt below.
    } on Object {
      _revoke();
    }
    if (deadline == null) {
      try {
        await bounded<void>(
          process.exitCode.then<void>((_) {}),
          within: const Duration(seconds: 5),
          onTimeout: LogEvents.agentCodeSandboxRunTimedOut,
          fields: {'phase': LogValue.token('guardian_exit')},
        );
        // log-hygiene: ignore the saved timeout is rethrown after exact repair and the actual retirement join.
      } on TimeoutException catch (error) {
        deadline = error;
      }
    }
    if (!_retired && _receipt != null) {
      // Repair must start while a stuck guardian still retains the removed
      // cgroup's original descriptor. Waiting for its exit loses that proof.
      try {
        await _repair();
      } on TimeoutException catch (error) {
        if (!_retired) rethrow;
        deadline ??= error;
      } on Object {
        if (!_retired) {
          if (deadline != null) throw deadline;
          rethrow;
        }
      } finally {
        _signalRecorded('guardian');
        _signalRecorded('wrapper');
        await bounded<void>(
          Future.wait([process.exitCode, _stdoutDone.future]),
          within: const Duration(seconds: 5),
          onTimeout: LogEvents.agentCodeSandboxRunTimedOut,
          fields: {'phase': LogValue.token('guardian_reap')},
        );
        // The original guardian may prove retirement while repair is failing.
        // Join its final pipe before deciding whether that debt is still live.
        if (_retired && !_actualRetirement.isCompleted) {
          _actualRetirement.complete();
        }
      }
    }
    await _stdoutDone.future;
    if (!_retired) throw _retirementError;
    if (!_actualRetirement.isCompleted) _actualRetirement.complete();
    // Actual later proof may clear debt; the expired operation stays UNKNOWN.
    if (deadline != null) throw deadline;
  }

  void _signalRecorded(String role) {
    final receipt = _receipt!;
    final pid = receipt['${role}Pid'] as int;
    _signalBirth(pid, receipt['${role}Birth'] as String);
  }

  void _signalBirth(int pid, String birth) {
    if (pid <= 0) throw _ownershipFailure;
    try {
      if (_birth(pid) == birth) {
        Process.killPid(pid, ProcessSignal.sigkill);
      }
    } on FileSystemException catch (error) {
      if (error.osError?.errorCode != 2 && error.osError?.errorCode != 3) {
        rethrow;
      }
    }
  }

  Future<void> _repair() async {
    final repair = await Process.start(
      node,
      [guardian, 'retire', nonce, '${lifetime.inMilliseconds}'],
      includeParentEnvironment: false,
      environment: const {'PATH': '/usr/bin:/bin', 'LANG': 'C.UTF-8'},
    );
    final birth = _birth(repair.pid);
    final reading = _readRepair(repair);
    try {
      await bounded<void>(
        reading,
        within: const Duration(seconds: 5),
        onTimeout: LogEvents.agentCodeSandboxRunTimedOut,
        fields: {'phase': LogValue.token('native_repair')},
      );
    } finally {
      // This child belongs to this repair attempt, even when its reply expires.
      _signalBirth(repair.pid, birth);
      await repair.exitCode;
      await reading.then<void>(
        (_) {},
        onError: (Object error) {
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.agentCodeObservationTimedOut
                : LogEvents.agentCodeObservationDegraded,
            fields: asyncFailureFields(
              error,
              source: 'code_sandbox_process_owner',
              operation: 'repair',
              category: 'agent',
            ),
          );

          // The bounded original reports this same error; this only joins pipes.
        },
      );
    }
  }

  Future<void> _readRepair(Process repair) async {
    var retired = false;
    unawaited(
      repair.stdin.done.then<void>(
        (_) {},
        onError: (Object error, StackTrace stackTrace) {
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.agentCodeObservationTimedOut
                : LogEvents.agentCodeObservationDegraded,
            fields: asyncFailureFields(
              error,
              source: 'code_sandbox_process_owner',
              operation: 'read_repair',
              category: 'agent',
            ),
          );

          // Actual repair exit and its categorical retirement receipt decide cleanup.
        },
      ),
    );
    final done = Completer<void>();
    final output = repair.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          (line) {
            if (line.length > 65536) return;
            try {
              final value = jsonDecode(line);
              if (value is Map<String, dynamic> &&
                  value['channel'] == 'owner') {
                if (value['event'] == 'revoked' ||
                    value['event'] == 'unknown') {
                  _readFailureCategories(value);
                } else if (value['event'] == 'retired' &&
                    value['unit'] == 'unboundchat-code-$nonce.service') {
                  retired = true;
                }
              }
              // log-hygiene: ignore malformed repair output cannot prove retirement; the joined caller receives ownership debt.
            } on Object {
              retired = false;
            }
          },
          onDone: () {
            done.complete();
          },
          onError: (Object error) {
            AppLogger.instance.event(
              error is TimeoutException
                  ? LogEvents.agentCodeObservationTimedOut
                  : LogEvents.agentCodeObservationDegraded,
              fields: asyncFailureFields(
                error,
                source: 'code_sandbox_process_owner',
                operation: 'read_repair',
                category: 'agent',
              ),
            );

            retired = false;
            if (!done.isCompleted) done.complete();
          },
        );
    repair.stderr.listen((_) {});
    repair.stdin.writeln(jsonEncode({'type': 'retire', 'receipt': _receipt}));
    // Keep stdin alive until the actual owned retirement finishes.
    final code = await repair.exitCode;
    try {
      await repair.stdin.close();
    } on Object {
      if (!retired) throw _retirementError;
    }
    await done.future;
    await output.cancel();
    if (!retired) throw _retirementError;
    _retired = true;
    if (code != 0) throw _retirementError;
  }
}
