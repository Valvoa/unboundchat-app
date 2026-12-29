// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../../core/errors/exceptions.dart';
import '../../../core/utils/log_ref.dart';
import '../../../core/async/bounded.dart';
import '../../../services/security/app_lock_service.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import 'ssh_authority_service.dart';

/// One POSIX shell argument, including newlines and shell metacharacters.
String sshShellQuote(String value) => "'${value.replaceAll("'", "'\"'\"'")}'";

bool _looksBinary(Uint8List bytes) {
  if (bytes.contains(0)) return true;
  if (bytes.length >= 4) {
    final prefix = bytes.take(4).toList();
    if ((prefix[0] == 0x25 &&
            prefix[1] == 0x50 &&
            prefix[2] == 0x44 &&
            prefix[3] == 0x46) ||
        (prefix[0] == 0x50 &&
            prefix[1] == 0x4b &&
            prefix[2] == 0x03 &&
            prefix[3] == 0x04) ||
        (prefix[0] == 0x89 &&
            prefix[1] == 0x50 &&
            prefix[2] == 0x4e &&
            prefix[3] == 0x47) ||
        (prefix[0] == 0x7f &&
            prefix[1] == 0x45 &&
            prefix[2] == 0x4c &&
            prefix[3] == 0x46)) {
      return true;
    }
  }
  if (bytes.length >= 2 && bytes[0] == 0x1f && bytes[1] == 0x8b) {
    return true;
  }
  final controlCount = bytes
      .where((byte) => byte < 32 && byte != 9 && byte != 10 && byte != 13)
      .length;
  return bytes.length >= 20 && controlCount * 20 > bytes.length;
}

final class _HeadTailOutput {
  _HeadTailOutput(this.limit);

  final int limit;
  final head = BytesBuilder(copy: false);
  final tail = Queue<Uint8List>();
  int tailLength = 0;
  int totalBytes = 0;
  static const _marker = '\n[... SSH output truncated ...]\n';

  void add(Uint8List bytes) {
    totalBytes += bytes.length;
    final headLimit = limit ~/ 2;
    final remaining = headLimit - head.length;
    if (remaining > 0) {
      head.add(bytes.length <= remaining ? bytes : bytes.sublist(0, remaining));
    }
    final rest = remaining >= bytes.length
        ? const <int>[]
        : bytes.sublist(remaining.clamp(0, bytes.length));
    if (rest.isNotEmpty) {
      tail.add(Uint8List.fromList(rest));
      tailLength += rest.length;
    }
    final tailLimit = limit - headLimit;
    if (tailLength > tailLimit) {
      while (tailLength > tailLimit) {
        final first = tail.removeFirst();
        final overflow = tailLength - tailLimit;
        if (first.length > overflow) {
          tail.addFirst(Uint8List.fromList(first.sublist(overflow)));
          tailLength -= overflow;
        } else {
          tailLength -= first.length;
        }
      }
    }
  }

  bool truncatedAt(int maxBytes) => totalBytes > maxBytes;

  String finish(int maxBytes) {
    if (maxBytes == 0) return '';
    final first = head.takeBytes();
    final last = [for (final chunk in tail) ...chunk];
    if (!truncatedAt(maxBytes)) {
      return utf8.decode([...first, ...last], allowMalformed: true);
    }
    final headBytes = maxBytes ~/ 2 - _marker.length;
    final tailBytes = maxBytes - headBytes - _marker.length;
    final entire = totalBytes <= limit ? [...first, ...last] : null;
    return utf8.decode([
      ...(entire ?? first).take(headBytes),
      ...utf8.encode(_marker),
      ...(entire ?? last).skip((entire ?? last).length - tailBytes),
    ], allowMalformed: true);
  }
}

/// SSH closes on suspension, not on focus loss: `inactive` is a desktop window
/// losing focus or a shade, dialog or app switcher briefly covering the app.
@visibleForTesting
bool sshLifecycleStateClosesConnections(AppLifecycleState state) =>
    switch (state) {
      AppLifecycleState.resumed || AppLifecycleState.inactive => false,
      AppLifecycleState.hidden ||
      AppLifecycleState.paused ||
      AppLifecycleState.detached => true,
    };

final sshControlServiceProvider = Provider<SshControlService>((ref) {
  final control = SshControlService(ref.watch(sshAuthorityServiceProvider));
  ref.listen(appLockServiceProvider, (_, next) {
    if (next.isLocked) unawaited(control.closeAll());
  });
  final lifecycle = AppLifecycleListener(
    onStateChange: (state) {
      if (sshLifecycleStateClosesConnections(state)) {
        unawaited(control.closeAll());
      }
    },
  );
  ref.onDispose(() {
    lifecycle.dispose();
    unawaited(control.dispose());
  });
  return control;
});

final class SshCommandOutcome {
  const SshCommandOutcome({
    required this.stdout,
    required this.stderr,
    required this.exitCode,
    required this.truncated,
    required this.outcomeUnknown,
  });

  final String stdout;
  final String stderr;
  final int? exitCode;
  final bool truncated;
  final bool outcomeUnknown;
}

final class SshForwardOutcome {
  const SshForwardOutcome(this.id, this.port);

  final String id;
  final int port;
}

final class SshTextFilePage {
  const SshTextFilePage({
    required this.text,
    required this.binary,
    required this.totalBytes,
    required this.nextOffset,
  });

  final String? text;
  final bool binary;
  final int totalBytes;
  final int nextOffset;
}

final class SshJobStartOutcome {
  const SshJobStartOutcome(this.jobId, this.pid, this.outcomeUnknown);

  final String jobId;
  final int? pid;
  final bool outcomeUnknown;
}

final class SshJobStatusOutcome {
  const SshJobStatusOutcome({
    required this.running,
    required this.exitCode,
    required this.outputTail,
    required this.outputBytes,
    required this.nextOffset,
  });

  final bool running;
  final int? exitCode;
  final String outputTail;
  final int outputBytes;
  final int nextOffset;
}

final class _LiveConnection {
  _LiveConnection({
    required this.id,
    required this.conversationId,
    required this.targetId,
    required this.client,
    required this.authorization,
    this.shell,
    this.listener,
    this.dynamicForward,
    this.remoteForward,
  });

  final String id;
  final int conversationId;
  final String targetId;
  final SSHClient client;
  final SshAuthorizedTarget authorization;
  Timer? expiry;
  final retired = Completer<void>();
  final SSHSession? shell;
  final ServerSocket? listener;
  final SSHDynamicForward? dynamicForward;
  final SSHRemoteForward? remoteForward;
  final output = BytesBuilder(copy: false);
  Timer? heartbeat;
  bool checking = false;
  bool closed = false;
  bool outputTruncated = false;
  StreamSubscription<Uint8List>? stdoutSubscription;
  StreamSubscription<Uint8List>? stderrSubscription;
  StreamSubscription<Socket>? listenerSubscription;
  StreamSubscription<SSHForwardChannel>? remoteSubscription;

  bool get leaseValid => !closed && heartbeat?.isActive == true;
}

/// An app-owned SSH transport. Each model action is admitted by
/// [SshAuthorityService], including actions on an already-open shell.
final class SshControlService {
  SshControlService(
    this._authority, {
    Future<SSHClient> Function(SshAuthorizedTarget)? connect,
    Duration heartbeatInterval = const Duration(seconds: 25),
    Duration sftpTimeout = const Duration(seconds: 90),
    Duration cleanupTimeout = const Duration(seconds: 2),
    Duration terminalRetention = const Duration(minutes: 2),
  }) : _connectOverride = connect,
       _heartbeatInterval = heartbeatInterval,
       _sftpTimeout = sftpTimeout,
       _cleanupTimeout = cleanupTimeout,
       _terminalRetention = terminalRetention {
    _revocations = _authority.revokedTargets.listen((targetId) {
      _targetEpoch[targetId] = (_targetEpoch[targetId] ?? 0) + 1;
      for (final entry in _shortClients.entries.toList()) {
        if (entry.value == targetId) unawaited(entry.key.close());
      }
      for (final live in [..._live.values, ..._terminal.values]) {
        if (live.targetId == targetId) unawaited(_close(live));
      }
    });
  }

  final SshActionAuthority _authority;
  final Future<SSHClient> Function(SshAuthorizedTarget)? _connectOverride;
  final Duration _heartbeatInterval;
  final Duration _sftpTimeout;
  final Duration _cleanupTimeout;
  final Duration _terminalRetention;
  final Map<String, _LiveConnection> _terminal = {};
  final _logger = AppLogger.instance;
  late final StreamSubscription<String> _revocations;
  final Map<String, _LiveConnection> _live = {};
  final Map<SSHClient, String> _shortClients = {};
  final Map<String, int> _targetEpoch = {};
  int _stopEpoch = 0;
  int _activeShortConnections = 0;
  int _pendingLiveConnections = 0;
  static const _uuid = Uuid();
  static const _maxLive = 4;
  static const _maxOutputBytes = 64 * 1024;
  static const _maxTransferBytes = 10 * 1024 * 1024;
  static const _commandTimeout = Duration(seconds: 90);

  static List<SSHKeyPair> _decodeKeys((String, String?) input) =>
      SSHKeyPair.fromPem(input.$1, input.$2);

  (int, int) _lease(String targetId) =>
      (_stopEpoch, _targetEpoch[targetId] ?? 0);

  bool _leaseCurrent(String targetId, (int, int) lease) =>
      lease == _lease(targetId);

  Future<void> _requireCurrentLease(
    SSHClient client,
    String targetId,
    (int, int) lease,
  ) async {
    if (_leaseCurrent(targetId, lease)) return;
    await client.close();
    throw const SshAuthorizationUnavailable();
  }

  void _reserveLive() {
    if (_activeShortConnections + _pendingLiveConnections + _live.length >=
        _maxLive) {
      throw StateError('Too many SSH connections');
    }
    _pendingLiveConnections++;
  }

  Future<SSHClient> _connect(SshAuthorizedTarget authorized) async {
    final connect = _connectOverride;
    if (connect != null) return connect(authorized);
    final target = authorized.target;
    final decoded = jsonDecode(authorized.credential);
    if (decoded is! Map || decoded['kind'] != target.authentication) {
      throw const SshAuthorizationUnavailable();
    }
    List<SSHKeyPair>? keys;
    String? password;
    if (target.authentication == 'key') {
      final pem = decoded['pem'];
      final passphrase = decoded['passphrase'];
      if (pem is! String ||
          pem.isEmpty ||
          (passphrase != null && passphrase is! String)) {
        throw const SshAuthorizationUnavailable();
      }
      keys = await compute(_decodeKeys, (pem, passphrase as String?));
      if (keys == null || keys.isEmpty) {
        throw const SshAuthorizationUnavailable();
      }
    } else {
      password = decoded['password'] as String?;
      if (password == null || password.isEmpty) {
        throw const SshAuthorizationUnavailable();
      }
    }
    final socket = await SSHSocket.connect(
      target.host,
      target.port,
      timeout: const Duration(seconds: 10),
    );
    final client = SSHClient(
      socket,
      username: target.username,
      identities: keys,
      onPasswordRequest: password == null ? null : () => password,
      onVerifyHostKey: (type, fingerprint) =>
          type == target.hostKeyType &&
          utf8.decode(fingerprint) == target.hostKeyFingerprint,
      handshakeTimeout: const Duration(seconds: 15),
      authTimeout: const Duration(seconds: 15),
    );
    try {
      await client.authenticated.timeout(const Duration(seconds: 25));
      return client;
    } catch (error) {
      await client.close();
      rethrow;
    }
  }

  /// Reads the presented host key without accepting it. The settings screen
  /// must display the returned fingerprint and obtain explicit confirmation.
  Future<({String type, String fingerprint})> probeHostKey(
    String host,
    int port,
  ) async {
    final socket = await SSHSocket.connect(
      host,
      port,
      timeout: const Duration(seconds: 10),
    );
    (String, String)? observed;
    final client = SSHClient(
      socket,
      username: 'unboundchat-host-key-probe',
      onVerifyHostKey: (type, fingerprint) {
        observed = (type, utf8.decode(fingerprint));
        return false;
      },
      handshakeTimeout: const Duration(seconds: 15),
      authTimeout: const Duration(seconds: 15),
    );
    try {
      await client.authenticated.timeout(const Duration(seconds: 20));
    } catch (error) {
      // The probe deliberately rejects authentication after receiving the
      // server key. A missing observation is still a connection failure.
      if (observed == null) rethrow;
    } finally {
      await client.close();
    }
    final key = observed;
    if (key == null) throw const SshAuthorizationUnavailable();
    return (type: key.$1, fingerprint: key.$2);
  }

  void _appendBounded(_LiveConnection live, Uint8List bytes) {
    final remaining = _maxOutputBytes - live.output.length;
    if (remaining <= 0) {
      live.outputTruncated = true;
      return;
    }
    live.output.add(
      bytes.length <= remaining ? bytes : bytes.sublist(0, remaining),
    );
    if (bytes.length > remaining) live.outputTruncated = true;
  }

  Future<SshCommandOutcome> execute({
    required int conversationId,
    required String targetId,
    required String command,
    Duration timeout = _commandTimeout,
    String? cwd,
    Future<void>? cancellationSignal,
  }) => _execute(
    conversationId: conversationId,
    targetId: targetId,
    command: command,
    timeout: timeout,
    cwd: cwd,
    cancellationSignal: cancellationSignal,
    maxCommandLength: 4096,
  );

  Future<SshCommandOutcome> _execute({
    required int conversationId,
    required String targetId,
    required String command,
    required int maxCommandLength,
    Duration timeout = _commandTimeout,
    String? cwd,
    Future<void>? cancellationSignal,
  }) async {
    if (command.isEmpty || command.length > maxCommandLength) {
      throw ArgumentError('SSH command length is invalid');
    }
    if (timeout.inSeconds < 5 ||
        timeout.inSeconds > 300 ||
        (cwd != null && (cwd.isEmpty || cwd.length > 4096))) {
      throw ArgumentError('SSH command options are invalid');
    }
    if (_activeShortConnections + _pendingLiveConnections + _live.length >=
        _maxLive) {
      throw StateError('Too many SSH connections');
    }
    _activeShortConnections++;
    try {
      final lease = _lease(targetId);
      final authorized = await _authority.authorize(conversationId, targetId);
      final client = await _connect(authorized);
      await _requireCurrentLease(client, targetId, lease);
      _shortClients[client] = targetId;
      var completed = false;
      if (cancellationSignal != null) {
        unawaited(
          cancellationSignal.then((_) async {
            if (!completed) await client.close();
          }),
        );
      }
      final stdout = _HeadTailOutput(256 * 1024);
      final stderr = _HeadTailOutput(256 * 1024);
      SshCommandOutcome outcome(int? exitCode, {required bool unknown}) {
        const cap = 256 * 1024;
        const half = cap ~/ 2;
        final stdoutBudget = stderr.totalBytes < half
            ? cap - stderr.totalBytes
            : stdout.totalBytes < half
            ? stdout.totalBytes
            : half;
        final stderrBudget = cap - stdoutBudget;
        return SshCommandOutcome(
          stdout: stdout.finish(stdoutBudget),
          stderr: stderr.finish(stderrBudget),
          exitCode: exitCode,
          truncated:
              stdout.truncatedAt(stdoutBudget) ||
              stderr.truncatedAt(stderrBudget),
          outcomeUnknown: unknown,
        );
      }

      try {
        final session = await bounded(
          client.execute(
            cwd == null ? command : 'cd -- ${sshShellQuote(cwd)} && $command',
          ),
          within: const Duration(seconds: 20),
          onTimeout: LogEvents.agentSshExecutionTimedOut,
          fields: {'name': LogValue.token('agent_ssh_exec')},
        );
        final outDone = session.stdout.listen(stdout.add).asFuture<void>();
        final errDone = session.stderr.listen(stderr.add).asFuture<void>();
        await bounded(
          Future.wait([session.done, outDone, errDone]),
          within: timeout,
          onTimeout: LogEvents.agentSshExecutionTimedOut,
          fields: {'name': LogValue.token('agent_ssh_exec')},
        );
        completed = true;
        return outcome(session.exitCode, unknown: session.exitCode == null);
        // log-hygiene: ignore bounded logs the timeout before returning an unknown outcome
      } on TimeoutException {
        return outcome(null, unknown: true);
      } catch (error) {
        _logger.event(
          LogEvents.agentCapabilityExecutionFailed,
          fields: {
            'name': LogValue.token('agent_ssh_exec'),
            'failureType': LogValue.errorType(error),
          },
        );
        return outcome(null, unknown: true);
      } finally {
        completed = true;
        _shortClients.remove(client);
        await client.close();
      }
    } finally {
      _activeShortConnections--;
    }
  }

  String _jobId(String value) {
    if (!RegExp(
      r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
    ).hasMatch(value)) {
      throw ArgumentError('Invalid SSH job id');
    }
    return value;
  }

  Future<SshJobStartOutcome> startJob({
    required int conversationId,
    required String targetId,
    required String command,
    String? cwd,
    Future<void>? cancellationSignal,
  }) async {
    if (command.isEmpty ||
        command.length > 4096 ||
        (cwd != null && (cwd.isEmpty || cwd.length > 4096))) {
      throw ArgumentError('Invalid SSH job command');
    }
    final id = _uuid.v4();
    final watch = Stopwatch()..start();
    _jobEvent('ssh_job_start', id, null, false);
    final jobCommand = cwd == null
        ? command
        : 'cd -- ${sshShellQuote(cwd)} && $command';
    final encodedCommand = base64Encode(utf8.encode(jobCommand));
    final commandFromStdin =
        'printf %s ${sshShellQuote(encodedCommand)} | base64 -d | sh';
    // Drain excess bytes instead of SIGPIPE-ing the user's command at the cap.
    final script =
        'base="\$HOME/.unboundchat/jobs/$id"; '
        ': > "\$base.log" || exit 1; '
        'mkfifo "\$base.pipe" || exit 1; '
        '(head -c 1048576 > "\$base.log"; cat >/dev/null) '
        '< "\$base.pipe" & drain=\$!; '
        'exec 3>"\$base.pipe"; '
        'printf "%s\\n" "\$\$" > "\$base.pid" || exit 1; '
        ': > "\$base.ready"; '
        'sh -c ${sshShellQuote(commandFromStdin)} >&3 2>&1; '
        'code=\$?; exec 3>&-; wait "\$drain"; '
        'rm -f "\$base.pipe"; printf "%s\\n" "\$code" > "\$base.exit"';
    final launcher =
        'command -v setsid >/dev/null 2>&1 || exit 127; '
        'mkdir -p "\$HOME/.unboundchat/jobs" || exit; '
        // Only completed jobs expire; active jobs must survive reconnects.
        'find "\$HOME/.unboundchat/jobs" -name "*.exit" -mtime +6 '
        '-exec sh -c \'for f do b=\${f%.exit}; '
        'rm -f "\$b.log" "\$b.pid" "\$b.ready" "\$b.pipe" "\$f" '
        '|| exit 1; done\' sh {} + || exit; '
        // Interrupted supervisors may never publish an exit marker.
        'find "\$HOME/.unboundchat/jobs" -name "*.pid" -mtime +6 '
        '-exec sh -c \'for f do b=\${f%.pid}; '
        '[ -f "\$b.exit" ] && continue; p=\$(cat "\$f"); '
        'case "\$p" in ""|*[!0-9]*) continue;; esac; '
        'kill -0 "-\$p" 2>/dev/null && continue; '
        'rm -f "\$b.log" "\$b.ready" "\$b.pipe" "\$f" '
        '|| exit 1; done\' sh {} + || exit; '
        'nohup setsid sh -c ${sshShellQuote(script)} '
        '</dev/null >/dev/null 2>&1 & child=\$!; '
        'base="\$HOME/.unboundchat/jobs/$id"; n=0; '
        'while [ ! -f "\$base.ready" ]; do '
        'kill -0 "\$child" 2>/dev/null || exit 1; '
        '[ "\$n" -lt 5 ] || exit 124; n=\$((n + 1)); sleep 1; done; '
        'cat "\$base.pid"';
    final outcome = await _execute(
      conversationId: conversationId,
      targetId: targetId,
      command: launcher,
      maxCommandLength: 65536,
      timeout: const Duration(seconds: 20),
      cancellationSignal: cancellationSignal,
    );
    final pid = outcome.exitCode == 0
        ? int.tryParse(outcome.stdout.trim())
        : null;
    final unknown = outcome.outcomeUnknown || pid == null || pid <= 0;
    _jobEvent('ssh_job_start', id, outcome, unknown, watch.elapsed);
    return SshJobStartOutcome(id, pid, unknown);
  }

  void _jobEvent(
    String name,
    String id,
    SshCommandOutcome? result,
    bool unknown, [
    Duration elapsed = Duration.zero,
  ]) {
    _logger.event(
      result == null
          ? LogEvents.agentCapabilityExecutionStarted
          : result.outcomeUnknown
          ? LogEvents.uiSshStreamDegraded
          : result.exitCode == 124
          ? LogEvents.agentCapabilityExecutionTimedOut
          : unknown
          ? LogEvents.agentCapabilityExecutionFailed
          : LogEvents.agentCapabilityExecutionOk,
      fields: {
        'name': LogValue.token(name),
        'jobId': LogValue.ref(LogRef.uuid(id)),
        'elapsedMs': LogValue.elapsed(elapsed),
        'outputLimitBytes': LogValue.count(1048576),
        'retentionDays': LogValue.count(7),
        if (unknown) 'errorRuntimeType': LogValue.errorType(StateError('job')),
        if (unknown)
          'errorCode': LogValue.errorCode(AppErrorCode.agentSshActionFailed),
        if (result?.exitCode != null)
          'exitCode': LogValue.number(result!.exitCode!),
      },
    );
  }

  Future<SshJobStatusOutcome> jobStatus({
    required int conversationId,
    required String targetId,
    required String jobId,
    int tailBytes = 4096,
    int? offset,
    Future<void>? cancellationSignal,
  }) async {
    final id = _jobId(jobId);
    if (tailBytes < 1 ||
        tailBytes > 64 * 1024 ||
        (offset != null && offset < 0)) {
      throw ArgumentError('Invalid SSH job page');
    }
    final script =
        'base="\$HOME/.unboundchat/jobs/$id"; '
        '[ -f "\$base.pid" ] || exit 4; '
        'bytes=\$(wc -c < "\$base.log"); '
        'if [ -f "\$base.exit" ]; then state=done; '
        'code=\$(cat "\$base.exit"); '
        'elif kill -0 "\$(cat "\$base.pid")" 2>/dev/null; then '
        'state=running; code=; else state=stopped; code=; fi; '
        'start=${offset ?? '\$((bytes > $tailBytes ? bytes - $tailBytes : 0))'}; '
        'printf "UBCJOB\\n%s\\n%s\\n%s\\n%s\\n" '
        '"\$state" "\$code" "\$bytes" "\$start"; '
        'tail -c +\$((start + 1)) "\$base.log" | head -c $tailBytes '
        '| base64 | tr -d "\\n"';
    final result = await _execute(
      conversationId: conversationId,
      targetId: targetId,
      command: script,
      maxCommandLength: 65536,
      timeout: const Duration(seconds: 20),
      cancellationSignal: cancellationSignal,
    );
    if (result.outcomeUnknown ||
        result.exitCode != 0 ||
        !result.stdout.startsWith('UBCJOB\n')) {
      throw StateError('SSH job status unavailable');
    }
    final parts = result.stdout.split('\n');
    if (parts.length < 5) throw StateError('Invalid SSH job status');
    final bytes = int.tryParse(parts[3]);
    final start = int.tryParse(parts[4]);
    if (bytes == null || start == null) {
      throw StateError('Invalid SSH job status');
    }
    final headerLength = parts.take(5).join('\n').length + 1;
    final outputBytes = base64Decode(result.stdout.substring(headerLength));
    return SshJobStatusOutcome(
      running: parts[1] == 'running',
      exitCode: int.tryParse(parts[2]),
      outputTail: utf8.decode(outputBytes, allowMalformed: true),
      outputBytes: bytes,
      nextOffset: start + outputBytes.length,
    );
  }

  Future<void> stopJob({
    required int conversationId,
    required String targetId,
    required String jobId,
    Future<void>? cancellationSignal,
  }) async {
    final id = _jobId(jobId);
    final watch = Stopwatch()..start();
    _jobEvent('ssh_job_stop', id, null, false);
    final script =
        'base="\$HOME/.unboundchat/jobs/$id"; '
        '[ -f "\$base.pid" ] || exit 4; '
        'pid=\$(cat "\$base.pid"); '
        // A completion marker alone cannot prove the whole group has stopped.
        'if kill -0 "-\$pid" 2>/dev/null; then '
        'kill -TERM "-\$pid" 2>/dev/null || exit 5; '
        'n=0; while kill -0 "-\$pid" 2>/dev/null; do '
        '[ "\$n" -lt 5 ] || exit 124; n=\$((n + 1)); sleep 1; done; fi; '
        '[ -f "\$base.exit" ] || printf "143\\n" > "\$base.exit"';
    final result = await _execute(
      conversationId: conversationId,
      targetId: targetId,
      command: script,
      maxCommandLength: 65536,
      timeout: const Duration(seconds: 20),
      cancellationSignal: cancellationSignal,
    );
    _jobEvent(
      'ssh_job_stop',
      id,
      result,
      result.outcomeUnknown || result.exitCode != 0,
      watch.elapsed,
    );
    if (result.outcomeUnknown || result.exitCode != 0) {
      throw StateError('SSH job stop outcome unknown');
    }
  }

  Future<_LiveConnection> _newLive(
    int conversationId,
    String targetId, {
    SSHSession? shell,
    ServerSocket? listener,
    SSHDynamicForward? dynamicForward,
    SSHRemoteForward? remoteForward,
    required SSHClient client,
    required SshAuthorizedTarget authorization,
    required (int, int) lease,
    Future<void>? cancellationSignal,
  }) async {
    try {
      await _requireCurrentLease(client, targetId, lease);
      if (_live.length + _activeShortConnections >= _maxLive) {
        throw StateError('Too many SSH sessions');
      }
    } catch (error) {
      await listener?.close();
      await dynamicForward?.close();
      remoteForward?.close();
      await client.close();
      rethrow;
    }
    final live = _LiveConnection(
      id: _uuid.v4(),
      conversationId: conversationId,
      targetId: targetId,
      client: client,
      authorization: authorization,
      shell: shell,
      listener: listener,
      dynamicForward: dynamicForward,
      remoteForward: remoteForward,
    );
    _live[live.id] = live;
    if (cancellationSignal != null) {
      unawaited(cancellationSignal.then((_) => _close(live)));
    }
    live.heartbeat = Timer.periodic(_heartbeatInterval, (_) async {
      if (live.closed || live.checking) return;
      live.checking = true;
      try {
        await _validateIncarnation(live);
      } catch (error) {
        _logger.event(
          error is TimeoutException
              ? LogEvents.performanceBoundedOperationTimedOut
              : LogEvents.uiSshStreamDegraded,
          fields: {
            'name': LogValue.token('agent_ssh_heartbeat'),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(
              AppErrorCode.sshAuthorizationUnavailable,
            ),
          },
        );
        await _close(live);
      } finally {
        live.checking = false;
      }
    });
    return live;
  }

  Future<void> _validateIncarnation(_LiveConnection live) async {
    final SshAuthorizedTarget current;
    try {
      current = await bounded(
        _authority.authorize(live.conversationId, live.targetId),
        within: const Duration(seconds: 5),
        onTimeout: LogEvents.performanceBoundedOperationTimedOut,
        failureCode: AppErrorCode.sshAuthorizationUnavailable,
        fields: {'name': LogValue.token('ssh_live_authorization')},
      );
    } catch (error) {
      // bounded owns diagnostics; failed authority retires transport and output.
      await _close(live);
      rethrow;
    }
    if (!live.authorization.sameIncarnation(current)) {
      _logger.event(
        LogEvents.uiSshStreamDegraded,
        fields: {
          'entityKind': LogValue.token('ssh_authorization_changed'),
          'errorRuntimeType': LogValue.errorType(
            const SshAuthorizationUnavailable(),
          ),
          'errorCode': LogValue.errorCode(
            AppErrorCode.sshAuthorizationUnavailable,
          ),
        },
      );
      await _close(live);
      throw const SshAuthorizationUnavailable();
    }
  }

  Future<_LiveConnection> _requireLive(String id, int conversationId) async {
    final live = _live[id];
    if (live == null || live.closed || live.conversationId != conversationId) {
      throw const SshAuthorizationUnavailable();
    }
    await _validateIncarnation(live);
    if (live.closed) throw const SshAuthorizationUnavailable();
    return live;
  }

  Future<String> openShell(
    int conversationId,
    String targetId, {
    Future<void>? cancellationSignal,
  }) async {
    _reserveLive();
    try {
      final lease = _lease(targetId);
      final authorized = await _authority.authorize(conversationId, targetId);
      final client = await _connect(authorized);
      try {
        await _requireCurrentLease(client, targetId, lease);
        final shell = await client.shell().timeout(const Duration(seconds: 20));
        final live = await _newLive(
          conversationId,
          targetId,
          client: client,
          authorization: authorized,
          shell: shell,
          lease: lease,
          cancellationSignal: cancellationSignal,
        );
        final stdoutDone = Completer<void>();
        final stderrDone = Completer<void>();
        live.stdoutSubscription = shell.stdout.listen(
          (bytes) => _appendBounded(live, bytes),
          onDone: () => stdoutDone.complete(),
          onError: (Object error) {
            AppLogger.instance.event(
              LogEvents.uiSshStreamDegraded,
              fields: {
                'entityKind': LogValue.token('ssh_control_service'),
                'errorRuntimeType': LogValue.errorType(error),
                'errorCode': LogValue.errorCode(AppErrorCode.sshStreamFailed),
              },
              error: error,
            );
            return unawaited(_close(live));
          },
        );
        live.stderrSubscription = shell.stderr.listen(
          (bytes) => _appendBounded(live, bytes),
          onDone: () => stderrDone.complete(),
          onError: (Object error) {
            AppLogger.instance.event(
              LogEvents.uiSshStreamDegraded,
              fields: {
                'entityKind': LogValue.token('ssh_control_service'),
                'errorRuntimeType': LogValue.errorType(error),
                'errorCode': LogValue.errorCode(AppErrorCode.sshStreamFailed),
              },
              error: error,
            );
            return unawaited(_close(live));
          },
        );
        unawaited(_finishShell(live, stdoutDone.future, stderrDone.future));
        return live.id;
      } catch (error) {
        await client.close();
        rethrow;
      }
    } finally {
      _pendingLiveConnections--;
    }
  }

  Future<void> _finishShell(
    _LiveConnection live,
    Future<void> stdoutDone,
    Future<void> stderrDone,
  ) async {
    var drained = false;
    try {
      // Shell lifetimes are unbounded. Only draining after exit has a deadline.
      final exited = await Future.any([
        live.shell!.done.then((_) => true),
        live.retired.future.then((_) => false),
      ]);
      if (!exited || live.closed) return;
      drained = await boundedOr<bool>(
        Future.any([
          Future.wait([stdoutDone, stderrDone]).then((_) => true),
          live.retired.future.then((_) => false),
        ]),
        fallback: false,
        within: _cleanupTimeout,
        onFailure: LogEvents.uiSshStreamDegraded,
        fields: {'entityKind': LogValue.token('ssh_shell_drain')},
      );
    } catch (error) {
      _logger.event(
        LogEvents.uiSshStreamDegraded,
        fields: {
          'entityKind': LogValue.token('ssh_shell_completion'),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.sshStreamFailed),
        },
      );
    } finally {
      await _close(live, retainOutput: drained);
    }
  }

  Future<void> writeShell(
    int conversationId,
    String sessionId,
    String input, {
    String? targetId,
  }) async {
    if (input.isEmpty || input.length > 4096) {
      throw ArgumentError('SSH shell input length is invalid');
    }
    final live = await _requireLive(sessionId, conversationId);
    if (targetId != null && live.targetId != targetId) {
      throw const SshAuthorizationUnavailable();
    }
    final shell = live.shell;
    if (shell == null) throw const SshAuthorizationUnavailable();
    shell.write(Uint8List.fromList(utf8.encode(input)));
  }

  Future<(String text, bool truncated)> readShell(
    int conversationId,
    String sessionId,
  ) async {
    final terminal = _terminal[sessionId];
    final _LiveConnection live;
    if (terminal != null && terminal.conversationId == conversationId) {
      await _validateIncarnation(terminal);
      if (_terminal[sessionId] != terminal) {
        throw const SshAuthorizationUnavailable();
      }
      live = terminal;
      _terminal.remove(sessionId);
      live.expiry?.cancel();
    } else {
      live = await _requireLive(sessionId, conversationId);
    }
    final bytes = live.output.takeBytes();
    final truncated = live.outputTruncated;
    live.outputTruncated = false;
    return (utf8.decode(bytes, allowMalformed: true), truncated);
  }

  Future<void> closeSession(int conversationId, String sessionId) async {
    final live = _live[sessionId] ?? _terminal[sessionId];
    if (live == null || live.conversationId != conversationId) return;
    await _close(live);
  }

  void _validateRemotePath(String path) {
    if (path.isEmpty || path.length > 2048 || path.contains('\u0000')) {
      throw ArgumentError('Invalid remote path');
    }
  }

  Future<T> _withSftp<T>(
    int conversationId,
    String targetId,
    Future<T> Function(SftpClient) action, {
    Future<void>? cancellationSignal,
  }) async {
    if (_activeShortConnections + _pendingLiveConnections + _live.length >=
        _maxLive) {
      throw StateError('Too many SSH connections');
    }
    _activeShortConnections++;
    try {
      final lease = _lease(targetId);
      final authorized = await _authority.authorize(conversationId, targetId);
      final client = await _connect(authorized);
      await _requireCurrentLease(client, targetId, lease);
      _shortClients[client] = targetId;
      var completed = false;
      if (cancellationSignal != null) {
        unawaited(
          cancellationSignal.then((_) async {
            if (!completed) await client.close();
          }),
        );
      }
      try {
        final sftp = await client.sftp().timeout(const Duration(seconds: 20));
        try {
          return await bounded(
            action(sftp),
            within: _sftpTimeout,
            onTimeout: LogEvents.agentSshExecutionTimedOut,
            fields: {'name': LogValue.token('agent_ssh_sftp')},
          );
        } finally {
          // Cleanup must not replace the operation's UNKNOWN timeout outcome.
          await boundedOr<void>(
            Future<void>.sync(sftp.close),
            fallback: null,
            within: _cleanupTimeout,
            onFailure: LogEvents.uiSshStreamDegraded,
            fields: {'entityKind': LogValue.token('ssh_sftp_cleanup')},
          );
        }
      } finally {
        completed = true;
        _shortClients.remove(client);
        await _retireTransport(client);
      }
    } finally {
      _activeShortConnections--;
    }
  }

  Future<List<String>> listRemote(
    int conversationId,
    String targetId,
    String path, {
    Future<void>? cancellationSignal,
  }) {
    _validateRemotePath(path);
    return _withSftp(conversationId, targetId, (sftp) async {
      final entries = <String>[];
      await for (final batch in sftp.readdir(path)) {
        entries.addAll(
          batch.take(200 - entries.length).map((entry) => entry.filename),
        );
        if (entries.length >= 200) break;
      }
      return entries;
    }, cancellationSignal: cancellationSignal);
  }

  Future<Uint8List> downloadRemote(
    int conversationId,
    String targetId,
    String path, {
    Future<void>? cancellationSignal,
  }) {
    _validateRemotePath(path);
    return _withSftp(conversationId, targetId, (sftp) async {
      final file = await sftp.open(path);
      try {
        final size = (await file.stat()).size;
        if (size != null && size > _maxTransferBytes) {
          throw StateError('Remote file exceeds transfer limit');
        }
        final bytes = await file.readBytes(length: _maxTransferBytes + 1);
        if (bytes.length > _maxTransferBytes) {
          throw StateError('Remote file exceeds transfer limit');
        }
        return bytes;
      } finally {
        await file.close();
      }
    }, cancellationSignal: cancellationSignal);
  }

  Future<SshTextFilePage> readRemoteTextFile(
    int conversationId,
    String targetId,
    String path, {
    int offset = 0,
    int limit = 256 * 1024,
    Future<void>? cancellationSignal,
  }) {
    _validateRemotePath(path);
    if (offset < 0 || limit < 1 || limit > 256 * 1024) {
      throw ArgumentError('Invalid SSH file page');
    }
    return _withSftp(conversationId, targetId, (sftp) async {
      final file = await sftp.open(path);
      try {
        final size = (await file.stat()).size;
        final bytes = await file.readBytes(length: limit, offset: offset);
        final next = offset + bytes.length;
        final binary = _looksBinary(bytes);
        return SshTextFilePage(
          text: binary ? null : utf8.decode(bytes, allowMalformed: true),
          binary: binary,
          totalBytes: size ?? next,
          nextOffset: next,
        );
      } finally {
        await file.close();
      }
    }, cancellationSignal: cancellationSignal);
  }

  Future<void> writeRemoteTextFile(
    int conversationId,
    String targetId,
    String path,
    String content, {
    required String mode,
    Future<void>? cancellationSignal,
  }) {
    _validateRemotePath(path);
    final bytes = utf8.encode(content);
    if (bytes.length > 1024 * 1024) {
      throw ArgumentError('SSH file content exceeds 1 MB');
    }
    final openMode = switch (mode) {
      'create' =>
        SftpFileOpenMode.write |
            SftpFileOpenMode.create |
            SftpFileOpenMode.exclusive,
      'overwrite' =>
        SftpFileOpenMode.write |
            SftpFileOpenMode.create |
            SftpFileOpenMode.truncate,
      'append' =>
        SftpFileOpenMode.write |
            SftpFileOpenMode.create |
            SftpFileOpenMode.append,
      _ => throw ArgumentError('Unsupported SSH file write mode'),
    };
    return _withSftp(conversationId, targetId, (sftp) async {
      final file = await sftp.open(path, mode: openMode);
      try {
        await file.writeBytes(Uint8List.fromList(bytes));
      } finally {
        await file.close();
      }
    }, cancellationSignal: cancellationSignal);
  }

  Future<void> uploadRemote(
    int conversationId,
    String targetId,
    String path,
    List<int> bytes, {
    Future<void>? cancellationSignal,
  }) {
    _validateRemotePath(path);
    if (bytes.length > _maxTransferBytes) {
      throw StateError('Workspace file exceeds transfer limit');
    }
    return _withSftp(conversationId, targetId, (sftp) async {
      final file = await sftp.open(
        path,
        mode:
            SftpFileOpenMode.write |
            SftpFileOpenMode.create |
            SftpFileOpenMode.truncate,
      );
      try {
        await file.writeBytes(Uint8List.fromList(bytes));
      } finally {
        await file.close();
      }
    }, cancellationSignal: cancellationSignal);
  }

  Future<void> mutateRemoteFile(
    int conversationId,
    String targetId, {
    required String operation,
    required String path,
    String? destination,
    Future<void>? cancellationSignal,
  }) {
    _validateRemotePath(path);
    if (destination != null) _validateRemotePath(destination);
    return _withSftp(conversationId, targetId, (sftp) async {
      switch (operation) {
        case 'delete':
          await sftp.remove(path);
        case 'rmdir':
          await sftp.rmdir(path);
        case 'mkdir':
          await sftp.mkdir(path);
        case 'rename':
          if (destination == null) throw ArgumentError('Missing destination');
          await sftp.rename(path, destination);
        default:
          throw ArgumentError('Unsupported SFTP operation');
      }
    }, cancellationSignal: cancellationSignal);
  }

  void _bridge(Socket socket, SSHForwardChannel channel) {
    unawaited(_copyTunnel(socket, channel));
  }

  Future<void> _copyTunnel(Socket socket, SSHForwardChannel channel) async {
    try {
      await Future.wait([
        socket.addStream(channel.stream),
        channel.sink.addStream(socket),
      ], eagerError: true);
    } catch (error) {
      _logger.event(
        LogEvents.uiSshStreamDegraded,
        fields: {
          'entityKind': LogValue.token('ssh_tunnel_bridge'),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.sshStreamFailed),
        },
      );
    } finally {
      socket.destroy();
      try {
        await boundedOr<void>(
          Future<void>.sync(channel.close),
          fallback: null,
          within: _cleanupTimeout,
          onFailure: LogEvents.uiSshStreamDegraded,
          fields: {'entityKind': LogValue.token('ssh_tunnel_cleanup')},
        );
      } finally {
        channel.destroy();
      }
    }
  }

  Future<SshForwardOutcome> startForward({
    required int conversationId,
    required String targetId,
    required String mode,
    String? remoteHost,
    int? remotePort,
    int? localPort,
    Future<void>? cancellationSignal,
  }) async {
    if (!const {'local', 'remote', 'dynamic'}.contains(mode) ||
        (remoteHost != null &&
            (remoteHost.isEmpty || remoteHost.length > 253)) ||
        (remotePort != null && (remotePort < 1 || remotePort > 65535)) ||
        (localPort != null && (localPort < 1 || localPort > 65535))) {
      throw ArgumentError('Invalid forwarding request');
    }
    _reserveLive();
    try {
      final lease = _lease(targetId);
      final authorized = await _authority.authorize(conversationId, targetId);
      final client = await _connect(authorized);
      try {
        await _requireCurrentLease(client, targetId, lease);
        switch (mode) {
          case 'dynamic':
            final forward = await client
                .forwardDynamic(
                  bindHost: '127.0.0.1',
                  bindPort: localPort,
                  options: const SSHDynamicForwardOptions(maxConnections: 16),
                )
                .timeout(const Duration(seconds: 20));
            final live = await _newLive(
              conversationId,
              targetId,
              client: client,
              authorization: authorized,
              dynamicForward: forward,
              lease: lease,
              cancellationSignal: cancellationSignal,
            );
            return SshForwardOutcome(live.id, forward.port);
          case 'local':
            if (remoteHost == null || remotePort == null) {
              throw ArgumentError('Missing forwarding destination');
            }
            final listener = await ServerSocket.bind(
              InternetAddress.loopbackIPv4,
              localPort ?? 0,
            ).timeout(const Duration(seconds: 20));
            final live = await _newLive(
              conversationId,
              targetId,
              client: client,
              authorization: authorized,
              listener: listener,
              lease: lease,
              cancellationSignal: cancellationSignal,
            );
            live.listenerSubscription = listener.listen((socket) async {
              if (!live.leaseValid) {
                socket.destroy();
                return;
              }
              try {
                final channel = await client
                    .forwardLocal(
                      remoteHost,
                      remotePort,
                      localHost: '127.0.0.1',
                      localPort: socket.port,
                    )
                    .timeout(const Duration(seconds: 10));
                _bridge(socket, channel);
              } catch (error) {
                _logger.event(
                  LogEvents.agentCapabilityExecutionFailed,
                  fields: {
                    'name': LogValue.token('agent_ssh_local_forward'),
                    'failureType': LogValue.errorType(error),
                  },
                );
                socket.destroy();
              }
            });
            return SshForwardOutcome(live.id, listener.port);
          case 'remote':
            if (localPort == null) throw ArgumentError('Missing local port');
            final forward = await client
                .forwardRemote(
                  host: '127.0.0.1',
                  port: remotePort,
                  filter: (_, _) => _live.values.any(
                    (live) => live.client == client && live.leaseValid,
                  ),
                )
                .timeout(const Duration(seconds: 20));
            if (forward == null) throw StateError('Remote forwarding refused');
            final live = await _newLive(
              conversationId,
              targetId,
              client: client,
              authorization: authorized,
              remoteForward: forward,
              lease: lease,
              cancellationSignal: cancellationSignal,
            );
            live.remoteSubscription = forward.connections.listen((
              channel,
            ) async {
              if (!live.leaseValid) {
                await channel.close();
                return;
              }
              try {
                final socket = await Socket.connect(
                  InternetAddress.loopbackIPv4,
                  localPort,
                  timeout: const Duration(seconds: 10),
                );
                _bridge(socket, channel);
              } catch (error) {
                _logger.event(
                  LogEvents.agentCapabilityExecutionFailed,
                  fields: {
                    'name': LogValue.token('agent_ssh_remote_forward'),
                    'failureType': LogValue.errorType(error),
                  },
                );
                await channel.close();
              }
            });
            return SshForwardOutcome(live.id, forward.port);
          default:
            throw ArgumentError('Unsupported forwarding mode');
        }
      } catch (error) {
        await client.close();
        rethrow;
      }
    } finally {
      _pendingLiveConnections--;
    }
  }

  Future<void> _retireTransport(SSHClient client) async {
    try {
      await boundedOr<void>(
        Future<void>.sync(client.close),
        fallback: null,
        within: _cleanupTimeout,
        onFailure: LogEvents.uiSshStreamDegraded,
        fields: {'entityKind': LogValue.token('ssh_transport_cleanup')},
      );
    } finally {
      // SSHClient.close flushes the socket; an unresponsive peer can stall it.
      client.socket.destroy();
    }
  }

  Future<void> _close(_LiveConnection live, {bool retainOutput = false}) async {
    if (!retainOutput) {
      _terminal.remove(live.id);
      live.expiry?.cancel();
    }
    if (live.closed) return;
    live.closed = true;
    live.retired.complete();
    _live.remove(live.id);
    if (retainOutput) {
      _logger.event(
        LogEvents.agentCapabilityExecutionOk,
        fields: {
          'name': LogValue.token('ssh_shell_completed'),
          'sessionId': LogValue.ref(LogRef.uuid(live.id)),
          'outputBytes': LogValue.count(live.output.length),
          'truncated': LogValue.flag(live.outputTruncated),
        },
      );
      while (_terminal.length >= _maxLive) {
        final oldest = _terminal.remove(_terminal.keys.first)!;
        oldest.expiry?.cancel();
      }
      _terminal[live.id] = live;
      live.expiry = Timer(_terminalRetention, () => _terminal.remove(live.id));
    }
    live.heartbeat?.cancel();
    try {
      await boundedOr<void>(
        Future<void>.sync(() async {
          await live.stdoutSubscription?.cancel();
          await live.stderrSubscription?.cancel();
          await live.listenerSubscription?.cancel();
          await live.remoteSubscription?.cancel();
          await live.listener?.close();
          live.shell?.close();
          await live.dynamicForward?.close();
          live.remoteForward?.close();
        }),
        fallback: null,
        within: _cleanupTimeout,
        onFailure: LogEvents.uiSshStreamDegraded,
        fields: {'entityKind': LogValue.token('ssh_session_cleanup')},
      );
    } finally {
      await _retireTransport(live.client);
    }
  }

  Future<void> closeAll() async {
    _stopEpoch++;
    await Future.wait([
      ...[..._live.values, ..._terminal.values].map((live) => _close(live)),
      ..._shortClients.keys.toList().map((client) => client.close()),
    ]);
  }

  Future<void> dispose() async {
    await _revocations.cancel();
    await closeAll();
  }
}
