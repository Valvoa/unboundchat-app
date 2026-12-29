// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_encryption.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/e2e/application/boot_pairing_actions.dart';
import 'package:unboundchat/features/e2e/application/manual_pairing_controller.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/services/byoc/boot_admission.dart';
import 'package:unboundchat/services/byoc/boot_pairing_coordinator.dart';
import 'package:unboundchat/services/byoc/boot_pairing_log.dart';
import 'package:unboundchat/services/e2e/device_key_store.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_runtime.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_transport.dart';
import 'package:unboundchat/services/hermes/hermes_media_vault.dart';

import 'live_app.dart' show installFileStorage, uuid;
import 'hosted_readd.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

Map<String, dynamic>? hostedWakeFetchTiming(
  Iterable<Map> fetches, {
  required int sequence,
  required int publishedMs,
}) {
  for (final fetched in fetches) {
    final requestStart = fetched['startedMs'] as int;
    final completed = fetched['completedMs'] as int?;
    if (completed == null ||
        completed < publishedMs ||
        completed < requestStart ||
        (fetched['after'] as int) >= sequence ||
        (fetched['through'] as int? ?? 0) < sequence) {
      continue;
    }
    // An ACK-triggered fetch can start before this publish yet return it in
    // its batch. Sequence coverage proves the match; request start does not.
    // Such a publish waits zero time for a fetch to start. Keep the raw start
    // separately so the receipt exposes the overlap without negative latency.
    final fetchStart = requestStart < publishedMs ? publishedMs : requestStart;
    return {
      'fetchRequestStartMs': requestStart,
      'fetchStartMs': fetchStart,
      'fetchCompletedMs': completed,
      'publishToFetchMs': fetchStart - publishedMs,
    };
  }
  return null;
}

Future<Map<String, dynamic>> waitForHostedWakeFetch({
  required Future<Iterable<Map>> Function() readFetches,
  required Future<void> Function(Future<bool> Function()) waitFor,
  required int sequence,
  required int publishedMs,
}) async {
  Map<String, dynamic>? timing;
  await waitFor(() async {
    timing = hostedWakeFetchTiming(
      await readFetches(),
      sequence: sequence,
      publishedMs: publishedMs,
    );
    return timing != null;
  });
  return timing!;
}

String hostedWakeFailureCode(Object error, Object? pendingObservation) {
  if (error is TimeoutException) {
    if (pendingObservation == 'delivery') return 'hosted_wake_delivery_unknown';
    if (pendingObservation == 'fetch') {
      return 'hosted_wake_fetch_observation_unknown';
    }
  }
  return 'hosted_assertion_failed';
}

/// Refusal bucket of a failed mailbox upgrade. Reads only
/// [WebSocketException.httpStatusCode]; the message holds the URL, binding
/// and endpoint and is never read.
String? hostedConnectRefusal(Object error) => error is WebSocketException
    ? hostedUpgradeRefusal(error.httpStatusCode)
    : null;

/// Network bucket of a failed mailbox connect, from the error's type and its
/// integer OS code only; message, address and URI are never read.
///
/// A [WebSocketException] (with or without a status) returns `null`: it got
/// an HTTP answer or a missing one, which [hostedConnectRefusal] already names
/// (`http_401`, `no_status`, ...). One source of truth, so no `ws_` word here.
String? hostedConnectFailure(Object error) => switch (error) {
  // 111/104/110 are Linux errno numbers (the gate runs on Linux). Other
  // systems use other numbers and fall to `socket_other`.
  SocketException(osError: OSError(errorCode: 111)) => 'socket_refused',
  SocketException(osError: OSError(errorCode: 104)) => 'socket_reset',
  SocketException(osError: OSError(errorCode: 110)) => 'socket_timeout',
  SocketException() => 'socket_other',
  HandshakeException() => 'tls_handshake',
  TimeoutException() => 'connect_timeout',
  // The type alone does not prove a closed connection, so the word is broad.
  HttpException() => 'http_error',
  _ => null,
};

/// Connect fields the catch block adds to a failed case's evidence. Values
/// already there win: the re-add wait's worker counter outranks the exception,
/// and the failure word fills only what the refusal word leaves unset.
Map<String, String> hostedConnectEvidence(
  Object error,
  Map<String, dynamic> existing,
) {
  final refusal = existing['connectRefusal'] ?? hostedConnectRefusal(error);
  final failure = existing['connectFailure'] ?? hostedConnectFailure(error);
  return {
    if (refusal is String) 'connectRefusal': refusal,
    if (failure is String) 'connectFailure': failure,
  };
}

String hostedReaddFailureCode(Object error) =>
    error is StateError && qa205FailureCodes.contains(error.message)
    ? error.message
    : 'hosted_assertion_failed';

/// Test-owned sequence evidence must outlive ACK-driven ciphertext eviction.
final class HostedSendEvidence {
  final _sequences = <String, Map<String, int>>{};

  void observeWrite(String key, String value) {
    if (!key.endsWith('.state')) return;
    _observeState(protocolMap(jsonDecode(value)));
  }

  void _observeState(Map<String, dynamic> state) {
    final binding = state['list']?['body']?['binding'] as String?;
    if (binding == null) return;
    final sequences = _sequences.putIfAbsent(binding, () => {});
    for (final row in state['outbox'] as List? ?? []) {
      final request = row['requestId'] as String?;
      if (request != null) sequences[request] = row['seq'] as int;
    }
  }

  int? findSequence(String binding, String request) =>
      _sequences[binding]?[request];

  int sequence(Map<String, dynamic> state, String request) {
    final binding = state['list']['body']['binding'] as String;
    final sequence = _sequences[binding]?[request];
    if (sequence == null) throw StateError('hosted_send_not_observed');
    return sequence;
  }
}

(ByocBootMailbox, BootMailboxRequest) _hostedBootMailbox(
  HostedPairingDiagnostics diagnostics,
  String root,
  Future<String?> Function() accountToken, {
  BootAdmission? admission,
}) {
  final mailbox = ByocBootMailbox(accountToken, admission: admission);
  mailbox.dio.httpClientAdapter = _ObservedAdapter(
    mailbox.dio.httpClientAdapter,
  );
  final relayLog = File('$root/relay.log');
  return (
    mailbox,
    (url, binding, operation, body) => diagnostics.request(
      mailbox.request,
      url,
      binding,
      operation,
      body,
      relayLog: relayLog,
    ),
  );
}

final class _ObservedAdapter implements HttpClientAdapter {
  _ObservedAdapter(this._adapter);

  final HttpClientAdapter _adapter;
  static final requestObservation = Object();

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final observation =
        Zone.current[requestObservation] as _MailboxObservation?;
    try {
      final response = await _adapter.fetch(
        options,
        requestStream,
        cancelFuture,
      );
      if (observation != null) {
        response.stream = response.stream.transform(
          StreamTransformer<Uint8List, Uint8List>.fromHandlers(
            handleError: (error, stack, sink) {
              observation.failure = _failureFields(error, responseStream: true);
              sink.addError(error, stack);
            },
          ),
        );
      }
      return response;
    } catch (error) {
      observation?.failure = _failureFields(error, adapterFetch: true);
      rethrow;
    }
  }

  @override
  void close({bool force = false}) => _adapter.close(force: force);
}

final class _MailboxObservation {
  Map<String, Object?>? failure;
}

Map<String, Object?> _failureFields(
  Object error, {
  bool responseStream = false,
  bool adapterFetch = false,
}) {
  final dioType = error is DioException ? error.type : null;
  final cause = error is DioException ? error.error ?? error : error;
  final exceptionClass = switch ((dioType, cause)) {
    (
      DioExceptionType.connectionTimeout ||
          DioExceptionType.sendTimeout ||
          DioExceptionType.receiveTimeout ||
          DioExceptionType.transformTimeout,
      _,
    ) =>
      'timeout',
    (_, TimeoutException()) => 'timeout',
    (_, SocketException()) => 'socket_exception',
    (_, HttpException()) => 'http_exception',
    (_, HandshakeException()) => 'handshake_exception',
    (DioExceptionType.connectionError, _) => 'dio_connection_error',
    (DioExceptionType.unknown, _) => 'dio_unknown',
    _ => 'other',
  };
  final (stage, stageSource) = switch (cause) {
    _ when responseStream => ('body', 'response_stream'),
    HandshakeException() when adapterFetch => ('connect', 'tls_handshake'),
    _
        when adapterFetch &&
            (dioType == DioExceptionType.connectionTimeout ||
                dioType == DioExceptionType.connectionError &&
                    cause is SocketException) =>
      ('connect', 'adapter_connect'),
    _ when adapterFetch && dioType == DioExceptionType.receiveTimeout => (
      'headers',
      'adapter_receive_timeout',
    ),
    // Dart 3.12.2 (Flutter 3.44.5) emits this exact typed parser error
    // when EOF interrupts response headers. Other messages are ambiguous.
    HttpException(:final message)
        when adapterFetch &&
            message == 'Connection closed before full header was received' =>
      ('headers', 'http_parser'),
    _ => (null, 'unobserved'),
  };
  // Dio's IO adapter delegates socket selection to HttpClient. Neither
  // exposes the pool decision or socket identity for a request.
  return {
    'exceptionClass': exceptionClass,
    'errno': cause is SocketException ? cause.osError?.errorCode : null,
    'stage': stage,
    'stageSource': stageSource,
  };
}

int? _relayLogCutoff(File file) {
  try {
    return file.lengthSync();
  } on FileSystemException {
    return null;
  }
}

double? _linuxLoadAverage() {
  try {
    final field = File('/proc/loadavg').readAsStringSync().split(' ').first;
    final value = double.tryParse(field);
    return value != null && value.isFinite && value >= 0 ? value : null;
  } on FileSystemException {
    return null;
  } on FormatException {
    return null;
  }
}

// Route keys stay in memory. Python projects the private snapshot for export.
final class HostedPairingDiagnostics {
  final watch = Stopwatch()..start();
  final operations = <String, Map<String, dynamic>>{};
  final phases = <String, Map<String, int>>{};
  final codes = <String, int>{};
  final _lastSuccessMs = <(String, String), int>{};
  int? waitStartedMs;
  int? setupRemainingMs;

  void startWait(DateTime expiresAt, DateTime now) {
    waitStartedMs = watch.elapsedMilliseconds;
    setupRemainingMs = expiresAt.difference(now).inMilliseconds;
  }

  void observeLog(String line) {
    for (final operation in ['boot_select', 'boot_wait', 'boot_finish']) {
      for (final state in [
        'started',
        'ok',
        'failed',
        'timedOut',
        'cancelled',
      ]) {
        if (line.contains('operation=$operation state=$state ')) {
          final phase = phases.putIfAbsent('$operation.$state', () => {});
          phase['count'] = (phase['count'] ?? 0) + 1;
          phase['elapsedMs'] = watch.elapsedMilliseconds;
          for (final reason in const {
            'invalid_shape',
            'invalid_signature',
            'invalid_encoding',
            'candidate_rejected',
            'pair_used',
            'pair_expired',
            'deadline_unknown',
            'deadline_exceeded',
            'network_unavailable',
            'transport_error',
          }) {
            if (line.contains('reason=$reason ')) {
              final code = '$operation.$reason';
              codes[code] = (codes[code] ?? 0) + 1;
            }
          }
        }
      }
    }
  }

  Future<Map<String, dynamic>> request(
    BootMailboxRequest send,
    String url,
    String binding,
    String operation,
    Map<String, dynamic> body, {
    File? relayLog,
  }) async {
    const allowed = {
      'grant',
      'reserve',
      'server',
      'announce',
      'poll',
      'challenge',
      'select',
      'result',
      'reject',
      'cancel',
    };
    final row = operations.putIfAbsent(
      allowed.contains(operation) ? operation : 'other',
      () => {'started': 0, 'ok': 0, 'failed': 0, 'timedOut': 0, 'inFlight': 0},
    );
    row['started'] = (row['started'] as int) + 1;
    row['inFlight'] = (row['inFlight'] as int) + 1;
    final started = watch.elapsedMilliseconds;
    row['startedMs'] = started;
    final route = (url, binding);
    final priorSuccess = relayLog == null ? null : _lastSuccessMs[route];
    final observation = relayLog == null ? null : _MailboxObservation();
    final call = Stopwatch()..start();
    try {
      final result = await (observation == null
          ? send(url, binding, operation, body)
          : runZoned(
              () => send(url, binding, operation, body),
              zoneValues: {_ObservedAdapter.requestObservation: observation},
            ));
      if (observation != null) {
        _lastSuccessMs[route] = watch.elapsedMilliseconds;
      }
      row['ok'] = (row['ok'] as int) + 1;
      if (operation == 'poll') {
        final candidates = result['candidates'];
        final count = candidates is List ? candidates.length : 0;
        if (candidates != null && candidates is! List) {
          row['invalidCandidateShapeCount'] =
              (row['invalidCandidateShapeCount'] as int? ?? 0) + 1;
        }
        row['candidateCount'] = count;
        if (count > (row['maxCandidateCount'] as int? ?? 0)) {
          row['maxCandidateCount'] = count;
        }
        row['receiptCount'] =
            (row['receiptCount'] as int? ?? 0) +
            (result['receipt'] is Map ? 1 : 0);
      }
      return result;
    } on Object catch (error) {
      final relayCutoff = relayLog == null ? null : _relayLogCutoff(relayLog);
      final load = observation == null ? null : _linuxLoadAverage();
      final code = bootFailureCode(error);
      final outcome = error is TimeoutException || code == 'provider_timeout'
          ? 'timedOut'
          : 'failed';
      row[outcome] = (row[outcome] as int) + 1;
      row['errorCode'] = code;
      row['reason'] = bootFailureReason(error);
      if (observation != null) {
        row['lastFailure'] = {
          ...observation.failure ?? _failureFields(error),
          if (outcome == 'timedOut') 'exceptionClass': 'timeout',
          'priorSameRouteOkAgeMs': priorSuccess == null
              ? null
              : started - priorSuccess,
          'loadAvg1mAtFailure': load,
          'relayLogCutoffBytes': relayCutoff,
        };
      }
      rethrow;
    } finally {
      row['inFlight'] = (row['inFlight'] as int) - 1;
      row['durationMs'] = call.elapsedMilliseconds;
      row['completedMs'] = watch.elapsedMilliseconds;
    }
  }

  Map<String, dynamic> snapshot(ManualPairingState state) => {
    'elapsedMs': watch.elapsedMilliseconds,
    'harnessDeadlineMs': 70000,
    if (waitStartedMs case final started?) ...{
      'waitStartedMs': started,
      'harnessDeadlineAtMs': started + 70000,
      'setupRemainingMs': setupRemainingMs,
      'setupDeadlineAtMs': started + setupRemainingMs!,
    },
    'mailboxDeadlineMs': 20000,
    'pollIntervalMs': 150,
    'state': switch (state) {
      ManualPairingIdle() => 'idle',
      ManualPairingReserving() => 'reserving',
      ManualPairingWaitingForServer() => 'waiting',
      ManualPairingVerifying() => 'verifying',
      ManualPairingPaired() => 'paired',
      ManualPairingExpired() => 'expired',
      ManualPairingFailed() => 'failed',
      ManualPairingTimedOut() => 'timedOut',
      ManualPairingCancelled() => 'cancelled',
    },
    'operations': operations,
    'phases': phases,
    'codes': codes,
    if (state
        case ManualPairingFailed(:final code) ||
            ManualPairingTimedOut(:final code))
      'errorCode': code,
  };
}

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}

class _LoopbackHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)..findProxy = (_) => 'DIRECT';
}

final class _FixtureHttpAdapter implements HttpClientAdapter {
  _FixtureHttpAdapter(this.responses);

  final Map<String, Completer<ResponseBody>> responses;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) => responses[options.path]!.future;

  @override
  void close({bool force = false}) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'pairing diagnostics retain signals and redact payloads and errors',
    () async {
      final probe = HostedPairingDiagnostics();
      const secret = 'private-diagnostic-sentinel';
      final gate = Completer<Map<String, dynamic>>();
      final pending = probe.request(
        (_, _, _, _) => gate.future,
        secret,
        secret,
        'poll',
        {'secret': secret},
      );
      expect(probe.operations['poll']!['inFlight'], 1);
      gate.complete({
        'candidates': [secret],
        'receipt': {'secret': secret},
      });
      await pending;
      expect(probe.operations['poll'], containsPair('candidateCount', 1));
      expect(probe.operations['poll'], containsPair('receiptCount', 1));
      expect(probe.operations['poll'], containsPair('inFlight', 0));
      // Observing a malformed response must leave production validation in
      // charge of the result and its error classification.
      final malformed = {'candidates': secret};
      expect(
        await probe.request(
          (_, _, _, _) async => malformed,
          secret,
          secret,
          'poll',
          {},
        ),
        same(malformed),
      );
      expect(
        probe.operations['poll'],
        containsPair('invalidCandidateShapeCount', 1),
      );
      await expectLater(
        probe.request(
          (_, _, _, _) async => throw TimeoutException(secret),
          secret,
          secret,
          'select',
          {},
        ),
        throwsA(isA<TimeoutException>()),
      );
      expect(probe.operations['select'], containsPair('timedOut', 1));
      await expectLater(
        probe.request(
          (_, _, _, _) async => throw StateError(secret),
          secret,
          secret,
          secret,
          {},
        ),
        throwsA(isA<StateError>()),
      );
      expect(probe.operations['other'], containsPair('failed', 1));
      expect(probe.operations['other'], containsPair('inFlight', 0));
      probe.observeLog(
        'operation=boot_select state=ok mode=boot_pairing_v1 $secret',
      );
      expect(probe.phases['boot_select.ok']!['count'], 1);
      probe.observeLog(
        'operation=boot_finish state=failed mode=boot_pairing_v1 reason=invalid_shape errorCode=boot_invalid_shape $secret',
      );
      expect(probe.codes, {'boot_finish.invalid_shape': 1});
      final now = DateTime.fromMillisecondsSinceEpoch(0);
      probe.startWait(now.add(const Duration(seconds: 42)), now);
      final snapshot = probe.snapshot(const ManualPairingVerifying());
      expect(snapshot['setupRemainingMs'], 42000);
      expect(
        snapshot['setupDeadlineAtMs'],
        (snapshot['waitStartedMs'] as int) + 42000,
      );
      expect(jsonEncode(snapshot), isNot(contains(secret)));
    },
  );
  test(
    'mailbox select records a TLS handshake EOF without endpoint data',
    () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      final probe = HostedPairingDiagnostics();
      final root = await Directory.systemTemp.createTemp('hosted-mailbox-');
      addTearDown(() => root.delete(recursive: true));
      final relayLog = File('${root.path}/relay.log')
        ..writeAsStringSync('Reloading local server...\n');
      final (mailbox, send) = _hostedBootMailbox(
        probe,
        root.path,
        () async => null,
      );
      addTearDown(() => mailbox.dio.close(force: true));
      const binding = 'fixture-binding';
      final port = server.port;
      final endpoint = 'wss://127.0.0.1:$port/e2e/v1';
      Future<void> serveClientHello() async {
        final socket = await server.first;
        addTearDown(socket.destroy);
        final hello = <int>[];
        final records = <int>[];
        await socket.firstWhere((bytes) {
          records.addAll(bytes);
          while (records.length >= 5) {
            final end = 5 + (records[3] << 8) + records[4];
            if (records.length < end) return false;
            expect(records.first, 22); // TLS handshake record.
            hello.addAll(records.getRange(5, end));
            records.removeRange(0, end);
            if (hello.length < 4) continue;
            expect(hello.first, 1); // ClientHello handshake message.
            final length = (hello[1] << 16) + (hello[2] << 8) + hello[3];
            if (hello.length >= 4 + length) return true;
          }
          return false;
        }, orElse: () => throw StateError('EOF before the full ClientHello'));
        await socket.close();
      }

      await Future.wait<void>([
        serveClientHello(),
        HttpOverrides.runWithHttpOverrides(
          () => expectLater(
            send(endpoint, binding, 'select', {}),
            throwsA(
              predicate<Object>(
                (error) =>
                    bootFailureCode(error) == 'provider_tls_failed' &&
                    bootFailureReason(error) == 'tls_rejected',
                'provider_tls_failed/tls_rejected',
              ),
            ),
          ),
          _LoopbackHttpOverrides(),
        ),
      ], eagerError: true);

      final snapshot = probe.snapshot(const ManualPairingVerifying());
      final failure = snapshot['operations']['select']['lastFailure'];
      expect(
        failure,
        isA<Map<String, dynamic>>(),
        reason: 'select.lastFailure',
      );
      expect(failure, containsPair('exceptionClass', 'handshake_exception'));
      expect(failure, containsPair('errno', null));
      expect(failure, containsPair('stage', 'connect'));
      expect(failure, containsPair('stageSource', 'tls_handshake'));
      expect(failure, containsPair('priorSameRouteOkAgeMs', null));
      expect(
        failure,
        containsPair('relayLogCutoffBytes', relayLog.lengthSync()),
      );
      expect(failure, contains('loadAvg1mAtFailure'));
      final encoded = jsonEncode(snapshot);
      expect(encoded, isNot(contains(binding)));
      expect(encoded, isNot(contains(endpoint)));
      expect(encoded, isNot(contains('$port')));
      final exportedFields = Map<String, dynamic>.of(
        failure as Map<String, dynamic>,
      )..remove('relayLogCutoffBytes');
      stdout.writeln('TLS EOF lastFailure: ${jsonEncode(exportedFields)}');
    },
  );
  test(
    'adapter preserves stream events and observes overlapping requests',
    () async {
      final firstResponse = Completer<ResponseBody>();
      final secondResponse = Completer<ResponseBody>();
      final firstObservation = _MailboxObservation();
      final secondObservation = _MailboxObservation();
      final adapter = _ObservedAdapter(
        _FixtureHttpAdapter({'first': firstResponse, 'second': secondResponse}),
      );
      Future<ResponseBody> fetch(
        String path,
        _MailboxObservation observation,
      ) => runZoned(
        () => adapter.fetch(RequestOptions(path: path), null, null),
        zoneValues: {_ObservedAdapter.requestObservation: observation},
      );

      final paused = Completer<void>();
      final resumed = Completer<void>();
      final cancelled = Completer<void>();
      final firstStream = StreamController<Uint8List>(
        onPause: paused.complete,
        onResume: resumed.complete,
      );
      final secondStream = StreamController<Uint8List>(
        onCancel: cancelled.complete,
      );
      final first = fetch('first', firstObservation);
      final second = fetch('second', secondObservation);
      secondResponse.complete(ResponseBody(secondStream.stream, 200));

      const thrown = SocketException('fixture stream error');
      final trace = StackTrace.fromString('fixture stack');
      final forwarded = Completer<(Object, StackTrace)>();
      (await second).stream.listen(
        (_) {},
        onError: (Object error, StackTrace stack) =>
            forwarded.complete((error, stack)),
        cancelOnError: true,
      );
      secondStream.addError(thrown, trace);
      final (error, stack) = await forwarded.future;
      expect(error, same(thrown));
      expect(stack, same(trace));
      await cancelled.future;
      await secondStream.close();
      expect(secondObservation.failure, containsPair('stage', 'body'));
      expect(
        secondObservation.failure,
        containsPair('stageSource', 'response_stream'),
      );
      expect(firstObservation.failure, isNull);

      firstResponse.complete(ResponseBody(firstStream.stream, 200));
      final data = Completer<Uint8List>();
      final done = Completer<void>();
      final subscription = (await first).stream.listen(
        data.complete,
        onDone: done.complete,
      );
      subscription.pause();
      await paused.future;
      subscription.resume();
      await resumed.future;
      final bytes = Uint8List.fromList([42]);
      firstStream.add(bytes);
      await firstStream.close();
      expect(await data.future, same(bytes));
      await done.future;
      expect(firstObservation.failure, isNull);
      expect(
        secondObservation.failure,
        containsPair('stageSource', 'response_stream'),
      );
    },
  );
  test('upgrade refusals keep only a fixed status bucket', () {
    const canary = 'private-binding-endpoint-sentinel';
    const refused = WebSocketException('wss://relay/e2e/v1?$canary', 401);
    expect(hostedConnectRefusal(refused), 'http_401');
    expect(hostedConnectRefusal(refused), isNot(contains(canary)));
    expect(hostedConnectRefusal(const WebSocketException(canary)), 'no_status');
    expect(hostedConnectRefusal(StateError(canary)), isNull);
    expect(hostedConnectRefusal(const SocketException(canary)), isNull);
    for (final (status, bucket) in [
      (400, 'http_400'),
      (403, 'http_403'),
      (410, 'http_410'),
      (429, 'http_429'),
      (503, 'http_503'),
      (404, 'other_4xx'),
      (500, 'other_5xx'),
      (101, 'not_upgraded'),
      (200, 'not_upgraded'),
    ]) {
      expect(hostedUpgradeRefusal(status), bucket, reason: '$status');
    }
  });

  test('connect failures keep only a fixed network bucket', () {
    const canary = 'private-binding-endpoint-sentinel';
    final address = InternetAddress('192.0.2.115');
    for (final (error, bucket) in <(Object, String?)>[
      (
        const SocketException(canary, osError: OSError(canary, 111)),
        'socket_refused',
      ),
      (
        const SocketException(canary, osError: OSError(canary, 104)),
        'socket_reset',
      ),
      (
        const SocketException(canary, osError: OSError(canary, 110)),
        'socket_timeout',
      ),
      (
        const SocketException(canary, osError: OSError(canary, 61)),
        'socket_other',
      ),
      (SocketException(canary, address: address, port: 443), 'socket_other'),
      (const HandshakeException(canary), 'tls_handshake'),
      (TimeoutException(canary), 'connect_timeout'),
      (HttpException(canary, uri: Uri.parse('wss://$canary')), 'http_error'),
      // Refusal territory: hostedConnectRefusal names these.
      (const WebSocketException(canary, 401), null),
      (const WebSocketException(canary), null),
      (StateError(canary), null),
    ]) {
      expect(hostedConnectFailure(error), bucket, reason: '$bucket');
    }
  });

  test('the catch block fills connect evidence; existing values win', () {
    const canary = 'private-binding-endpoint-sentinel';
    const drop = SocketException(canary, osError: OSError(canary, 111));
    expect(hostedConnectEvidence(drop, {}), {
      'connectFailure': 'socket_refused',
    });
    // A held 401 is refusal territory; the failure word stays unset.
    expect(hostedConnectEvidence(const WebSocketException(canary, 401), {}), {
      'connectRefusal': 'http_401',
    });
    // The re-add wait's worker counter outranks the exception.
    expect(
      hostedConnectEvidence(const WebSocketException(canary, 401), {
        'connectRefusal': 'http_403',
      }),
      {'connectRefusal': 'http_403'},
    );
    expect(hostedConnectEvidence(StateError(canary), {}), isEmpty);
    expect(
      jsonEncode(hostedConnectEvidence(drop, {})),
      isNot(contains(canary)),
    );
  });

  test('re-add refusals split into fixed endpoint classes', () {
    final endpoints = <String, dynamic>{
      'endpoint-a': {'refusals': <String, dynamic>{}},
      'endpoint-connector': {'refusals': <String, dynamic>{}},
      'endpoint-old-b': {
        'refusals': {'401': 3},
      },
      'endpoint-new-b': {
        'refusals': {'401': 1, '429': 1},
      },
      // Blob-only rows carry no refusals.
      'endpoint-blob': {'put': 1},
    };
    final classes = qa205RefusalClasses(
      endpoints,
      endpointA: 'endpoint-a',
      connector: 'endpoint-connector',
      oldB: 'endpoint-old-b',
    );
    expect(classes, {
      'newB': {'401': 1, '429': 1},
      'oldB': {'401': 3},
      'a': <String, int>{},
      'connector': <String, int>{},
    });
    // Before the revoke, old B is unknown: every non-member endpoint is new B.
    expect(
      qa205RefusalClasses(
        endpoints,
        endpointA: 'endpoint-a',
        connector: 'endpoint-connector',
      )['newB'],
      {'401': 4, '429': 1},
    );
    expect(qa205RefusalTotal(classes['newB']!), 2);
    expect(qa205RefusalTotal(classes['newB']!, '401'), 1);
    expect(jsonEncode(classes), isNot(contains('endpoint-')));
  });

  test('re-add reachability allows only a bounded 401 transition', () {
    String? verdict(
      Map<String, int> refusals, {
      bool reachable = false,
      bool expired = false,
    }) => qa205ReachabilityFailure(
      refusals,
      reachable: reachable,
      expired: expired,
    );
    expect(verdict({}), isNull);
    expect(verdict({'401': 3}), isNull);
    expect(verdict({'401': 3}, reachable: true), isNull);
    expect(verdict({'401': 3}, reachable: true, expired: true), isNull);
    expect(
      verdict({'401': 3}, expired: true),
      'qa205_mailbox_refusal_persisted',
    );
    expect(verdict({}, expired: true), 'qa205_mailbox_unreachable');
    for (final status in ['429', '403', '503', '400', '410']) {
      expect(
        verdict({'401': 1, status: 1}, reachable: true),
        'qa205_mailbox_refusal_unexpected',
        reason: status,
      );
    }
    expect(qa205ReachableBound, const Duration(seconds: 40));
    for (final code in qa205FailureCodes) {
      expect(hostedReaddFailureCode(StateError(code)), code);
    }
    expect(
      hostedReaddFailureCode(StateError('private-sentinel')),
      'hosted_assertion_failed',
    );
    expect(
      hostedReaddFailureCode(const WebSocketException('', 401)),
      'hosted_assertion_failed',
    );
  });
  final inputPath = Platform.environment['CROSS_STACK_INPUTS'];
  test('production hosted stack', () async {
    if (inputPath == null) {
      // Ordinary component runs do not claim hosted qualification. The hosted
      // launcher requires every named receipt and rejects missing cases.
      return;
    }
    final configuration = protocolMap(
      jsonDecode(File(inputPath).readAsStringSync()),
    );
    final sharedRoot = configuration['root'] as String;
    final oldHttp = HttpOverrides.current;
    final oldPaths = PathProviderPlatform.instance;
    HttpOverrides.global = null;
    PathProviderPlatform.instance = _Paths(sharedRoot);
    AppDirectories.clearCache();
    final sendEvidence = HostedSendEvidence();
    installFileStorage(
      sharedRoot,
      separateRecords: true,
      onWrite: sendEvidence.observeWrite,
    );
    AppLogger.instance.installSessionSink((line) {
      (Zone.current[#hostedLogs] as List<String>?)?.add(line);
      (Zone.current[#hostedPairingProbe] as HostedPairingDiagnostics?)
          ?.observeLog(line);
    });
    addTearDown(() {
      AppLogger.instance.clearSessionSink();
      HttpOverrides.global = oldHttp;
      PathProviderPlatform.instance = oldPaths;
      AppDirectories.clearCache();
    });
    final worlds = configuration['worlds'] as List? ?? [configuration];
    SecurityContext.defaultContext.setTrustedCertificates(
      "${protocolMap(worlds.first)['root']}/tls.crt",
    );
    await Future.wait([
      for (final (index, value) in worlds.indexed)
        runZoned(
          () => runWorld(protocolMap(value), index),
          zoneValues: {
            #hostedLogs: <String>[],
            #hostedPairingProbe: HostedPairingDiagnostics(),
            #hostedSendEvidence: sendEvidence,
          },
        ),
    ]);
  }, timeout: const Timeout(Duration(minutes: 8)));
}

Future<void> runWorld(Map<String, dynamic> inputs, int index) async {
  final root = inputs['root'] as String;
  final relay = inputs['relay'] as String;
  final selected = List<String>.from(inputs['cases'] as List);
  final receipts = <Map<String, dynamic>>[];
  final progress = <String, Map<String, dynamic>>{};
  void publishProgress(
    String id,
    String phase,
    int elapsedMs,
    Map<String, int> phaseMs,
  ) {
    progress[id] = {
      'phase': phase,
      'elapsedMs': elapsedMs,
      'phaseMs': Map.of(phaseMs),
    };
    File('$root/hosted-progress.new')
      ..writeAsStringSync(jsonEncode(progress), flush: true)
      ..renameSync('$root/hosted-progress.json');
  }

  for (final id in selected) {
    publishProgress(id, 'pairing', 0, {});
  }
  final appLogs = Zone.current[#hostedLogs] as List<String>;
  final pairingProbe =
      Zone.current[#hostedPairingProbe] as HostedPairingDiagnostics;
  final sendEvidence = Zone.current[#hostedSendEvidence] as HostedSendEvidence;
  // Each concurrent world owns a real app partition and binding. Only the
  // native plugin adapter and immutable dependency cache are process shared.
  final guest = selected.contains('H_guest_pair_text');
  final identity = guest
      ? const LocalDataIdentity.guest()
      : LocalDataIdentity.authenticated('hosted-fixture-$index');
  final setupWatch = Stopwatch()..start();
  final setupMs = <String, int>{};
  final registry = HermesE2eGatewayStore(
    identity: identity,
    requireCurrent: () {},
  );
  final (mailbox, sendMailbox) = _hostedBootMailbox(
    pairingProbe,
    root,
    () async => guest ? null : 'synthetic-cross-stack-account',
    admission: guest
        ? BootAdmission(
            keys: DeviceKeyStore(identity: identity),
            origin: Uri.parse(relay),
          )
        : null,
  );
  BootPairingActions? owner;
  final pairing = ManualPairingController(
    mailbox: sendMailbox,
    mailboxUrl: "${relay.replaceFirst('https:', 'wss:')}/e2e/v1",
    releaseBaseUrl: '$relay/connector',
    connectorVersion: '0.0.0-test',
    pollInterval: const Duration(milliseconds: 150),
    ownerForOperation: (operation) {
      final binding = 'gw-byoc-$operation';
      SecureProtocolStore store(ProtocolRecord record) => SecureProtocolStore(
        identity: identity,
        binding: binding,
        record: record,
        requireCurrent: () {},
      );
      return owner = BootPairingActions(
        store: store(ProtocolRecord.state),
        keys: BindingKeys(store(ProtocolRecord.authority)),
        now: () => DateTime.now().millisecondsSinceEpoch,
      );
    },
    onPaired: (value) async {
      final actions = value as BootPairingActions;
      final pending = await actions.pending();
      await registry.paired(
        actions.store,
        url: pending['setup']['url'] as String,
        routing: 'hosted',
      );
    },
  );
  final http = HttpClient();
  String? observerFailureRoute;
  Future<Map<String, dynamic>> getJson(String url) async {
    try {
      final request = await http.getUrl(Uri.parse(url));
      // Crypto can hold this isolate beyond the observer server's idle
      // lifetime. Each snapshot owns its connection; no stale pooled socket.
      request.persistentConnection = false;
      final response = await request.close();
      expect(response.statusCode, 200);
      return protocolMap(jsonDecode(await utf8.decoder.bind(response).join()));
    } on HttpException {
      observerFailureRoute = Uri.parse(url).path;
      rethrow;
    }
  }

  Future<Map<String, dynamic>> control(String path) =>
      getJson('${inputs['control']}$path');
  Future<void> Function()? caseGuard;
  Future<void> waitFor(
    Future<bool> Function() predicate, {
    Duration within = const Duration(seconds: 300),
  }) async {
    final watch = Stopwatch()..start();
    var guardedAt = Duration.zero;
    while (!await predicate()) {
      if (watch.elapsed - guardedAt >= const Duration(seconds: 1)) {
        await caseGuard?.call();
        guardedAt = watch.elapsed;
      }
      if (watch.elapsed > within) {
        throw TimeoutException('hosted_observation_unknown');
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  addTearDown(() {
    pairing.dispose();
    mailbox.retire();
    http.close(force: true);
  });
  final pairWatch = Stopwatch()..start();
  final pairFuture = pairing.start();
  try {
    await waitFor(
      () async =>
          pairing.state is ManualPairingWaitingForServer ||
          pairing.state is ManualPairingFailed,
    );
    expect(pairing.state, isA<ManualPairingWaitingForServer>());
    final command = (pairing.state as ManualPairingWaitingForServer).command;
    final code = RegExp("--pair '([^']+)'").firstMatch(command)!.group(1)!;
    File('$root/pair-code').writeAsStringSync(code, flush: true);
    pairingProbe.startWait(
      (pairing.state as ManualPairingWaitingForServer).expiresAt,
      DateTime.now(),
    );
    await pairFuture.timeout(const Duration(seconds: 70));
  } finally {
    File('$root/pairing-diagnostics.json').writeAsStringSync(
      jsonEncode(pairingProbe.snapshot(pairing.state)),
      flush: true,
    );
  }
  if (pairing.state is! ManualPairingPaired) {
    final invalidShape = appLogs.any(
      (line) => line.contains('relayError=invalid_shape'),
    );
    final selectedLocally = appLogs.any(
      (line) => line.contains('operation=boot_select state=ok'),
    );
    File('$root/hosted-cases.json').writeAsStringSync(
      jsonEncode([
        for (final id in selected)
          {
            'id': id,
            'status': 'failed',
            'phase': selectedLocally ? 'select' : 'pairing',
            if (invalidShape) 'code': 'invalid_shape',
          },
      ]),
    );
  }
  expect(pairing.state, isA<ManualPairingPaired>());
  pairWatch.stop();
  for (final id in selected) {
    publishProgress(id, 'local_setup', setupWatch.elapsedMilliseconds, {});
  }
  final binding = owner!.store.binding;
  final diagnostics = await control('/diagnostics');
  expect(diagnostics['codes'], contains('boot_hosted_routing_enabled'));
  expect(diagnostics['codes'], contains('manual_pairing_waiting'));
  final routes = {binding: (await registry.gateways())[binding]};
  expect(routes[binding]['routing'], 'hosted');
  await SecureDatabaseEncryptionKeyStore().write(
    identity,
    hex(randomBytes(32)),
  );
  AppDatabase openDb() => AppDatabase.forTesting(
    NativeDatabase(File('$root/app.sqlite')),
    localDataIdentity: identity,
  );
  var db = openDb();
  var repository = DriftHermesMessengerRepository(db);
  HermesMediaVaultPort createVault() => repository.createMediaVault(
    identity: identity,
    allowGuestE2e: true,
    admission: LocalDataWorkAdmissionBarrier(identity),
    exports: LocalDataExportOperationBarrier(),
    isCurrent: () => true,
  );
  var vault = createVault();
  HermesE2eRuntime createRuntime() => HermesE2eRuntime(
    identity: identity,
    repository: repository,
    mediaVault: vault,
    requireCurrent: () {},
  );
  var runtime = createRuntime();
  var closed = false;
  Future<void> closeWorld() async {
    if (closed) return;
    closed = true;
    await runtime.close();
    await vault.quiesce();
    await HermesMediaVault.quiescePartition(identity);
    await db.close();
    await HermesMediaVault.releaseClosedPartition(identity);
  }

  addTearDown(closeWorld);
  try {
    setupMs['pairing'] = pairWatch.elapsedMilliseconds;
    setupMs['pairingAndLocalSetup'] = setupWatch.elapsedMilliseconds;
    final activationWatch = Stopwatch()..start();
    for (final id in selected) {
      publishProgress(
        id,
        'runtime_activation',
        setupWatch.elapsedMilliseconds,
        {'pairing': pairWatch.elapsedMilliseconds},
      );
    }
    await runtime.start(routes);
    await runtime.gateway(binding);
    setupMs['runtimeActivation'] = activationWatch.elapsedMilliseconds;
    File('$root/setup-timings.json').writeAsStringSync(jsonEncode(setupMs));
    final requestTimings = <Map<String, dynamic>>[];
    Future<void> message(String content) async {
      final timer = Stopwatch()..start();
      final observed = Completer<void>();
      final subscription = db
          .select(db.messages)
          .watch()
          .listen(
            (rows) {
              final count = rows.where((row) => row.content == content).length;
              if (observed.isCompleted || count == 0) return;
              if (count == 1) {
                observed.complete();
              } else {
                observed.completeError(StateError('hosted_duplicate_reply'));
              }
            },
            onError: (Object error, StackTrace stack) {
              if (!observed.isCompleted) observed.completeError(error, stack);
            },
          );
      var guarding = false;
      final guard = Timer.periodic(const Duration(seconds: 1), (_) async {
        if (guarding || observed.isCompleted) return;
        guarding = true;
        try {
          await caseGuard?.call();
        } on Object catch (error, stack) {
          if (!observed.isCompleted) observed.completeError(error, stack);
        } finally {
          guarding = false;
        }
      });
      try {
        await observed.future.timeout(const Duration(seconds: 300));
      } finally {
        guard.cancel();
        await subscription.cancel();
        requestTimings.add({'waitMs': timer.elapsedMilliseconds});
      }
    }

    Map<String, dynamic> effects() =>
        protocolMap(jsonDecode(File('$root/effects.json').readAsStringSync()));
    int effectCount() => (effects()['counts'] as Map).values.cast<int>().fold(
      0,
      (a, b) => a + b,
    );
    Future<Map<String, dynamic>> relayMetrics({bool app = false}) async {
      final all = await getJson('$relay/__harness/metrics');
      final list = await control('/list');
      final endpoint = app
          ? list['body']['devices'][0]['id']
          : list['body']['connector']['id'];
      return protocolMap(all['endpoints'][endpoint]);
    }

    int metric(Map<String, dynamic> row, String group, String key) =>
        (row[group]?[key] as int?) ?? 0;
    Future<int> draft() async {
      final result = await repository.createConversationDraft(binding);
      expect(result.value, isNotNull);
      return result.value!.localConversationId;
    }

    Future<int> conversation(String name) async {
      final result = await repository.createConversationWithText(binding, name);
      expect(result.value, isNotNull);
      await message('echo:$name');
      return result.value!.localConversationId;
    }

    Future<void> sendNext(int conversation, String text) async {
      await repository.queueText(conversationId: conversation, text: text);
      await message('echo:$text');
    }

    Future<void> upload(
      int conversation,
      List<int> bytes,
      String name,
      HermesMediaKind kind,
      String mime, {
      String caption = '',
    }) async {
      final version = HermesMediaAssetVersion(uuid(), 1);
      final writer = await vault.beginStore(
        HermesMediaStoreIntent(
          version: version,
          direction: HermesMessageDirection.outbound,
          kind: kind,
          mimeType: mime,
          displayName: name,
          size: bytes.length,
        ),
      );
      try {
        await writer.write(Stream.value(bytes));
      } finally {
        await writer.close();
      }
      final queued = await repository.queueMedia(
        conversationId: conversation,
        asset: version,
        caption: caption,
      );
      await message('file-received:${queued.clientMessageId}');
      final verified = (effects()['files'] as List).cast<Map>();
      final digest = hex(await sha256(bytes));
      expect(
        verified.any(
          (row) => row['bytes'] == bytes.length && row['sha256'] == digest,
        ),
        isTrue,
      );
    }

    final png = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVQIHWP4z8DwHwAFgAI/ScLbtAAAAABJRU5ErkJggg==',
    );
    var failed = false;
    for (final id in selected) {
      requestTimings.clear();
      final watch = Stopwatch()..start();
      final beforeEffects = effectCount();
      final beforeState = await control('/state');
      final beforeRelay = await relayMetrics();
      final evidence = <String, dynamic>{
        // Failed split transactions still need their world identity so the
        // coordinator can retain a strict failed receipt for the whole case.
        if (inputs['variant'] != null) 'variant': inputs['variant'],
      };
      final baselineCodes = List<String>.from(
        (await control('/diagnostics'))['codes'] as List,
      );
      Future<List<String>> newCodes() async => List<String>.from(
        (await control('/diagnostics'))['codes'] as List,
      ).skip(baselineCodes.length).toList();
      caseGuard = () async {
        final codes = await newCodes();
        final fatal = switch (id) {
          'H_file_then_text' => const {'stale_epoch'},
          'H_agent_file_to_app' => const {
            'stale_epoch',
            'mailbox_media_failed',
            'hosted_reconnect_receipt_mismatch',
          },
          'H_user_media_echo' => const {
            'mailbox_media_backoff',
            'mailbox_media_failed',
          },
          'H_long_stream_then_next' => const {
            'hosted_reconnect_limit_exceeded',
            'hosted_reconnect_receipt_mismatch',
          },
          'H_relay_rejection_recovers' => const {
            'hosted_reconnect_receipt_mismatch',
          },
          _ => const <String>{},
        };
        if (codes.any(fatal.contains)) {
          evidence['observedRegressionCodes'] = codes
              .where(fatal.contains)
              .toSet()
              .toList();
          throw StateError('hosted_observed_regression');
        }
      };
      var phase = 'started';
      final phaseTimings = <String, int>{};
      var phaseAt = watch.elapsedMilliseconds;
      void markPhase(String next) {
        phaseTimings[phase] = watch.elapsedMilliseconds - phaseAt;
        phaseAt = watch.elapsedMilliseconds;
        phase = next;
        publishProgress(id, phase, phaseAt, phaseTimings);
      }

      publishProgress(id, phase, phaseAt, phaseTimings);

      void wakeClock(String point) {
        final before = DateTime.now().millisecondsSinceEpoch;
        File(
          '$root/wake-$point.clock',
        ).writeAsStringSync('$before', flush: true);
        evidence['wakeClock_$point'] = {
          'beforeMs': before,
          'afterMs': DateTime.now().millisecondsSinceEpoch,
        };
      }

      try {
        if (id == 'H_readd_qa205' || id == 'H_readd_local_remove_qr') {
          await reproduceQa205(
            removeLocallyBeforeRevoke: id == 'H_readd_local_remove_qr',
            root: root,
            relay: relay,
            identityA: identity,
            runtimeA: runtime,
            repositoryA: repository,
            dbA: db,
            registryA: registry,
            binding: binding,
            control: control,
            markPhase: markPhase,
            evidence: evidence,
            appLogs: appLogs,
            sequenceFor: (request) =>
                sendEvidence.findSequence(binding, request),
          );
        } else if (id == 'H_pair_text' || id == 'H_guest_pair_text') {
          markPhase('paired_text');
          await conversation('hosted-first');
          expect(effectCount() - beforeEffects, 1);
          final authFile = File('$root/account-verifications.json');
          if (guest) {
            expect(identity.isGuest, isTrue);
            expect(authFile.existsSync(), isFalse);
            final proofs = appLogs
                .where((line) => line.contains('event=api.boot_admission.ok'))
                .length;
            expect(proofs, greaterThanOrEqualTo(2));
            evidence['guestAdmissionProofs'] = proofs;
            evidence['accountVerifications'] = 0;
          } else {
            final auth = protocolMap(jsonDecode(authFile.readAsStringSync()));
            expect(auth['verified'], greaterThanOrEqualTo(2));
            evidence['accountVerifications'] = auth['verified'];
          }
          evidence['pairDurationMs'] = pairWatch.elapsedMilliseconds;
        } else if (id == 'H_wake_latency') {
          wakeClock('start');
          final codes = (await control('/diagnostics'))['codes'] as List;
          evidence['wakeNegotiation'] =
              codes.contains('mailbox_wake_negotiated')
              ? 'negotiated'
              : codes.contains('mailbox_wake_unsupported')
              ? 'unsupported'
              : 'missing';
          markPhase('wake_negotiation');
          expect(evidence['wakeNegotiation'], 'negotiated');
          final chat = await draft();
          final samples = <Map<String, dynamic>>[];
          evidence['wakeLatencies'] = samples;
          final burst = <Map<String, dynamic>>[];
          evidence['wakeBurst'] = burst;
          final connects = (await relayMetrics())['connects'] as int;
          evidence['workBudgetProfile'] = (await control(
            '/wake-observation',
          ))['profile'];
          markPhase('wake_profile');
          expect(evidence['workBudgetProfile'], 'connected_connector');
          // Observe actual spare allowance once. Sequential requests below do
          // not wait for another quota window or shorten production polling.
          await waitFor(() async {
            final observation = await control('/wake-observation');
            return (observation['fetches'] as List).any(
                  (row) => row['completedMs'] != null,
                ) &&
                observation['budgetDelayMs'] == 0;
          });
          Future<Map<String, dynamic>> requestSample(
            String label, {
            int? completedFetchMs,
          }) async {
            final before = await control('/wake-observation');
            final completed =
                completedFetchMs ??
                (before['fetches'] as List).cast<Map>().lastWhere(
                      (row) => row['completedMs'] != null,
                    )['completedMs']
                    as int;
            final queued = await repository.queueText(
              conversationId: chat,
              text: label,
            );
            final request = await repository.e2eTextRequestId(
              queued.clientMessageId,
            );
            // Entry, rather than reply rendering, is the latency seam. The
            // next request is queued only after this one enters stock Hermes.
            evidence['wakePendingObservation'] = 'delivery';
            await waitFor(
              () async => (effects()['entries'] as Map).containsKey(
                queued.clientMessageId,
              ),
            );
            final snapshot = await owner!.store.readSnapshot();
            final seq = sendEvidence.sequence(snapshot, request);
            final app = await relayMetrics(app: true);
            final publications = (app['publications'] as List).cast<Map>();
            final published =
                publications.firstWhere((row) => row['seq'] == seq)['at']
                    as int;
            final accepted =
                (app['storedPublications'] as List)
                        .cast<Map>()
                        .where((row) => row['seq'] == seq)
                        .firstOrNull?['acceptedMs']
                    as int?;
            evidence['wakePendingObservation'] = 'fetch';
            evidence['wakePendingSequence'] = seq;
            final fetchTiming = await waitForHostedWakeFetch(
              readFetches: () async =>
                  ((await control('/wake-observation'))['fetches'] as List)
                      .cast<Map>(),
              waitFor: (predicate) => waitFor(predicate),
              sequence: seq,
              publishedMs: published,
            );
            evidence.remove('wakePendingObservation');
            evidence.remove('wakePendingSequence');
            final entries =
                effects()['entries'][queued.clientMessageId] as List;
            expect(entries, hasLength(1));
            final entered = entries.single as int;
            return {
              // Reuse the existing pre-queue read. No new work or awaits in
              // the relay-ingress-to-engine-entry measurement interval.
              'budgetBefore': {
                for (final key in [
                  'budgetDelayMs',
                  'windowRemainingMs',
                  'fetchesUsed',
                ])
                  key: before[key],
              },
              'completedFetchMs': completed,
              'publishMs': published,
              ...fetchTiming,
              if (accepted != null) ...{
                'relayAcceptedMs': accepted,
                'publishToRelayAcceptMs': accepted - published,
                // Fetch can overlap the Stored receipt's return trip.
                'relayAcceptToFetchStartMs':
                    (fetchTiming['fetchStartMs'] as int) - accepted,
              },
              'fetchStartToEngineMs':
                  entered - (fetchTiming['fetchStartMs'] as int),
              'fetchStartToCompletedMs':
                  (fetchTiming['fetchCompletedMs'] as int) -
                  (fetchTiming['fetchStartMs'] as int),
              'fetchCompletedToEngineMs':
                  entered - (fetchTiming['fetchCompletedMs'] as int),
              'engineEntryMs': entered,
              'publishToEngineMs': entered - published,
              'effects': (effects()['counts'] as Map)[queued.clientMessageId],
            };
          }

          var previousCompleted = 0;
          for (final delay in [0, 300, 900]) {
            markPhase('observe_fetch_$delay');
            var completed = 0;
            await waitFor(() async {
              final observation = await control('/wake-observation');
              final done = (observation['fetches'] as List).cast<Map>().where(
                (row) => row['completedMs'] != null,
              );
              if (done.isEmpty) return false;
              completed = done.last['completedMs'] as int;
              final limit = observation['profile'] == 'connected_connector'
                  ? 28
                  : 2;
              return completed > previousCompleted &&
                  observation['budgetDelayMs'] == 0 &&
                  (observation['fetchesUsed'] as int) <= limit;
            });
            if (delay > 0) {
              await Future<void>.delayed(Duration(milliseconds: delay));
            }
            markPhase('latency_request_$delay');
            final sample = await requestSample(
              'wake-phase-$delay',
              completedFetchMs: completed,
            );
            samples.add({'phaseDelayMs': delay, ...sample});
            previousCompleted = sample['fetchCompletedMs'] as int;
            await message('echo:wake-phase-$delay');
          }
          markPhase('burst_window');
          // The phase probes and the burst are separate workloads. Observe a
          // naturally available window once, without resetting persisted state.
          await waitFor(() async {
            final observation = await control('/wake-observation');
            return observation['budgetDelayMs'] == 0 &&
                (observation['windowRemainingMs'] == 0 ||
                    ((observation['fetchesUsed'] as int) <= 1 &&
                        (observation['windowRemainingMs'] as int) >= 55000));
          });
          evidence['burstStartFetches'] = (await control(
            '/wake-observation',
          ))['fetchesUsed'];
          for (var index = 0; index < 10; index++) {
            markPhase('burst_request_$index');
            burst.add({
              'index': index,
              ...await requestSample('wake-burst-$index'),
            });
          }
          for (var index = 0; index < 10; index++) {
            await message('echo:wake-burst-$index');
          }
          evidence['eventualDelivery'] = true;
          evidence['burstDurationMs'] =
              (burst.last['engineEntryMs'] as int) -
              (burst.first['publishMs'] as int);
          expect(effectCount() - beforeEffects, 13);
          expect((await relayMetrics())['connects'], connects);
        } else if (id == 'H_file_then_text') {
          final chat = await draft();
          final variant = inputs['variant'] as String?;
          if (variant != 'png') {
            markPhase('document');
            await upload(
              chat,
              utf8.encode('cross-stack-private-long-text-' * 240),
              'message.txt',
              HermesMediaKind.document,
              'text/plain',
            );
          }
          if (variant != 'document') {
            markPhase('png');
            await upload(
              chat,
              png,
              'pixel.png',
              HermesMediaKind.image,
              'image/png',
            );
          }
          markPhase('following_text');
          await sendNext(chat, 'after-files');
          expect(effectCount() - beforeEffects, variant == null ? 3 : 2);
          evidence['verifiedFiles'] = variant == null ? 2 : 1;
        } else if (id == 'H_user_media_echo') {
          final chat = await draft();
          final before = await relayMetrics();
          markPhase('durable_user_media');
          await upload(
            chat,
            utf8.encode('cross-stack-private-user-file'),
            'message.txt',
            HermesMediaKind.document,
            'text/plain',
            caption: 'echo-user-media',
          );
          markPhase('following_text');
          await sendNext(chat, 'after-user-echo');
          final after = await relayMetrics();
          expect(
            metric(after, 'input', 'blob_reserve') -
                metric(before, 'input', 'blob_reserve'),
            0,
          );
          expect((after['put'] as int) - (before['put'] as int), 0);
          expect(
            (await control('/diagnostics'))['codes'],
            contains('media_echo_inbound'),
          );
          expect(effectCount() - beforeEffects, 2);
          evidence.addAll({'connectorBlobReserves': 0, 'connectorBlobPuts': 0});
        } else if (id == 'H_long_stream_then_next') {
          final chat = await draft();
          final before = await relayMetrics();
          markPhase('long_stream');
          await repository.queueText(conversationId: chat, text: 'long-stream');
          await message('stream:complete');
          final after = await relayMetrics();
          final stored =
              metric(after, 'output', 'stored') -
              metric(before, 'output', 'stored');
          evidence['storedReceipts'] = stored;
          expect(stored, greaterThan(128));
          markPhase('following_text');
          await sendNext(chat, 'after-stream');
          expect(effectCount() - beforeEffects, 2);
          final connects = (await relayMetrics())['connects'] as int;
          final renewals = (await newCodes())
              .where((code) => code == 'hosted_reconnect_session_renewal')
              .length;
          expect(
            connects - (before['connects'] as int),
            lessThanOrEqualTo(renewals),
          );
          expect(renewals, lessThanOrEqualTo(1));
        } else if (id == 'H_relay_rejection_recovers') {
          final chat = await conversation('hosted-reject');
          final list = await control('/list');
          final endpoint = list['body']['connector']['id'];
          final before = await relayMetrics();
          markPhase('real_rejection');
          await getJson('$relay/__harness/reject?endpoint=$endpoint');
          await sendNext(chat, 'rejected-then-retried');
          final diagnostics = List<String>.from(
            (await control('/diagnostics'))['codes'] as List,
          );
          final after = await relayMetrics();
          expect(diagnostics, contains('mailbox_relay_invalid_envelope'));
          expect(
            diagnostics,
            isNot(contains('hosted_reconnect_receipt_mismatch')),
          );
          final renewals = (await newCodes())
              .where((code) => code == 'hosted_reconnect_session_renewal')
              .length;
          expect(
            (after['connects'] as int) - (before['connects'] as int),
            lessThanOrEqualTo(renewals),
          );
          expect(renewals, lessThanOrEqualTo(1));
          expect(
            metric(after, 'errors', 'invalid_envelope') -
                metric(before, 'errors', 'invalid_envelope'),
            1,
          );
          markPhase('following_text');
          await sendNext(chat, 'after-rejection');
          expect(effectCount() - beforeEffects, 3);
          evidence['relayCode'] = 'invalid_envelope';
        } else if (id == 'H_agent_file_to_app') {
          final chat = await draft();
          final before = await relayMetrics();
          final appBefore = await relayMetrics(app: true);
          markPhase('agent_file');
          await repository.queueText(conversationId: chat, text: 'agent-file');
          await message('agent-file-reply');
          final row = (await db.select(db.messages).get()).singleWhere(
            (row) => row.content == 'agent-file-reply',
          );
          final asset = await repository.watchMessageMedia(row.id).first;
          expect(asset, isNotNull);
          final bytes = utf8.encode('cross-stack-private-agent-file');
          expect(await vault.readVerifiedBytes(asset!.version), bytes);
          final after = await relayMetrics();
          evidence.addAll({
            'blobReserveBefore': metric(before, 'input', 'blob_reserve'),
            'blobReserveAfter': metric(after, 'input', 'blob_reserve'),
            'blobReservedBefore': metric(before, 'output', 'blob_reserved'),
            'blobReservedAfter': metric(after, 'output', 'blob_reserved'),
            'relayErrorCodes': [
              for (final code in protocolMap(after['errors']).keys)
                if (metric(after, 'errors', code) >
                    metric(before, 'errors', code))
                  code,
            ]..sort(),
          });
          expect(
            metric(after, 'input', 'blob_reserve') -
                metric(before, 'input', 'blob_reserve'),
            1,
          );
          expect((await control('/diagnostics'))['reservationReceiptsRead'], 1);
          expect(
            metric(after, 'output', 'blob_reserved') -
                metric(before, 'output', 'blob_reserved'),
            1,
          );
          expect((after['put'] as int) - (before['put'] as int), 1);
          final downloads =
              ((await relayMetrics(app: true))['get'] as int) -
              (appBefore['get'] as int);
          expect(downloads, greaterThanOrEqualTo(1));
          markPhase('following_text');
          await sendNext(chat, 'after-agent-file');
          expect(effectCount() - beforeEffects, 2);
          expect((await relayMetrics())['connects'], before['connects']);
          evidence.addAll({
            'downloadGets': downloads,
            'reservationReceipts': 1,
            'vaultBytes': bytes.length,
            'vaultSha256': hex(await sha256(bytes)),
          });
        } else if (id == 'H_reconnect') {
          final chat = await conversation('hosted-reconnect');
          markPhase('observed_socket_cut');
          final before = await relayMetrics();
          final beforeCursor = (await owner!.store.readSnapshot())['streams'];
          final endpoint = (await control('/list'))['body']['connector']['id'];
          // The ingress closes the actual connector WSS after its next fetch
          // batch has reached it. No clock, transport or cursor is substituted.
          await getJson('$relay/__harness/cut?endpoint=$endpoint');
          await waitFor(
            () async => ((await relayMetrics())['cuts'] as int? ?? 0) == 1,
          );
          await waitFor(
            () async =>
                ((await relayMetrics())['connects'] as int) ==
                (before['connects'] as int) + 1,
          );
          markPhase('following_text');
          final queued = await repository.queueText(
            conversationId: chat,
            text: 'after-reconnect',
          );
          await message('echo:after-reconnect');
          expect(effectCount() - beforeEffects, 2);
          final after = await relayMetrics();
          expect((after['connects'] as int) - (before['connects'] as int), 1);
          final state = await control('/state');
          expect(
            (state['inbox'] as List).every((row) => row['state'] == 'complete'),
            isTrue,
          );
          final snapshot = await owner!.store.readSnapshot();
          final request = await repository.e2eTextRequestId(
            queued.clientMessageId,
          );
          final sentSequence = sendEvidence.sequence(snapshot, request);
          await waitFor(() async {
            final current = await owner!.store.readSnapshot();
            return (current['acked']?[endpoint] as int? ?? 0) >= sentSequence;
          });
          final cursor =
              (await owner!.store
                      .readSnapshot())['streams'][endpoint]['through']
                  as int;
          expect(cursor, greaterThan(beforeCursor[endpoint]['through'] as int));
          evidence['appConnectorThrough'] = cursor;
          evidence['acknowledgedSendSequence'] = sentSequence;
          evidence.addAll({
            'observedCuts': after['cuts'],
            'cursorReconciled': true,
            'duplicateEffects': 0,
          });
        } else if (id == 'H_restart_pending_send') {
          final chat = await conversation('hosted-restart');
          markPhase('durable_pending_send');
          await runtime.close();
          final queued = await repository.queueText(
            conversationId: chat,
            text: 'pending-before-restart',
          );
          final pending = (await db.select(db.hermesOutboxItems).get()).single;
          expect(pending.state.name, 'queued');
          expect(effectCount() - beforeEffects, 1);
          // Persist the other crash window too: the app has claimed the durable
          // send and sealed its exact request, but died before publishing it.
          // This is the same real journal transaction as the production actor.
          final attempt = (await repository.claimEligibleOutboxAttempts(
            binding,
            maxAttempts: 1,
          )).attempts.single;
          final state = await owner!.store.readSnapshot();
          final keys = owner!.keys;
          final endpoint = (await keys.publicDevice())['id'] as String;
          final connector = state['list']['body']['connector']['id'] as String;
          final protocol = ProtocolClient(
            store: owner!.store,
            keys: keys,
            endpoint: endpoint,
            recipientKey: await keys.recipient(),
            sign: keys.sign,
            validatePayload: (p, sender) => validateHermesE2ePayload(
              p,
              sender: sender,
              endpoint: endpoint,
              connector: connector,
              binding: binding,
            ),
          );
          final request = await repository.e2eTextRequestId(
            attempt.clientMessageId,
          );
          await protocol.queue({
            'kind': 'app_v3',
            'operation': 'actions',
            'request_id': request,
            'scope': state['appScope'],
            'body': {
              'type': 'send_text',
              'channelId': attempt.rootChannelId,
              'conversationId': attempt.channelId,
              'clientMessageId': attempt.clientMessageId,
              'text': attempt.text,
            },
            'preview': null,
          }, now: DateTime.now().millisecondsSinceEpoch);
          expect((await owner!.store.readSnapshot())['outbox'], isNotEmpty);
          evidence['durableOrphanRequest'] = true;
          await vault.quiesce();
          await db.close();
          await HermesMediaVault.releaseClosedPartition(identity);
          db = openDb();
          repository = DriftHermesMessengerRepository(db);
          vault = createVault();
          runtime = createRuntime();
          markPhase('startup_delivery');
          // start alone must activate the durable route and send the queue;
          // no gateway(), navigation, tick() or conversation lookup wakes it.
          final startupAt = appLogs.length;
          await runtime.start(await registry.gateways());
          final startupLogs = appLogs.skip(startupAt).toList();
          evidence['startupActivated'] = startupLogs.any(
            (line) =>
                line.contains('operation=e2e_runtime_open') &&
                line.contains('state=ok'),
          );
          evidence['orphanSettlement'] = startupLogs.any(
            (line) => line.contains('outboxSettlement=settled_orphaned'),
          );
          expect(
            evidence['startupActivated'],
            isTrue,
            reason: 'hosted_startup_activation_missing',
          );
          expect(
            evidence['orphanSettlement'],
            isTrue,
            reason: 'hosted_orphan_settlement_missing',
          );
          await message('echo:pending-before-restart');
          await waitFor(
            () async => (await db.select(db.hermesOutboxItems).get()).isEmpty,
          );
          expect(effectCount() - beforeEffects, 2);
          expect((effects()['counts'] as Map)[queued.clientMessageId], 1);
          evidence.addAll({
            'queuedBeforeRestart': true,
            'databaseReopened': true,
            'navigationCalls': 0,
            'deliveryCount': 1,
          });
        } else if (id == 'H_title_then_text') {
          final chat = await conversation('hosted-title');
          markPhase('rename');
          // Same repository transaction used by the app's Rename control:
          // metadata mutation, then one /title command in the durable outbox.
          // Capture the real actor's request diagnostics, including an attempt
          // rejected by the durable outgoing journal before it reaches WSS.
          final titleStart = appLogs.length;
          await repository.renameConversation(chat, title: 'New name');
          String? requestRef(String operation) {
            final matches = appLogs
                .skip(titleStart)
                .where(
                  (line) =>
                      line.contains('stage=request ') &&
                      line.contains('state=started') &&
                      line.contains('operation=$operation '),
                );
            if (matches.isEmpty) return null;
            return RegExp(
              r'requestId=([a-zA-Z0-9]+)',
            ).firstMatch(matches.first)?.group(1);
          }

          await waitFor(
            () async =>
                requestRef('patch_conversation') != null &&
                requestRef('actions') != null,
          );
          markPhase('distinct_request_ids');
          final patch = requestRef('patch_conversation')!;
          final actions = requestRef('actions')!;
          evidence['distinctRequestIds'] = patch != actions;
          evidence['requestCount'] = 2;
          evidence['pendingOutboxCount'] =
              (await db.select(db.hermesOutboxItems).get()).length;
          expect(patch, isNot(actions));
          await message('echo:/title New name');
          markPhase('journals_settled');
          final outbox = await db.select(db.hermesOutboxItems).get();
          expect(outbox, isEmpty);
          final mutations = await db
              .select(db.hermesConversationMutations)
              .get();
          expect(
            mutations.where((row) => row.conversationId == chat).single.stage,
            'submitted',
          );
          markPhase('following_text');
          await sendNext(chat, 'after-title');
          expect(effectCount() - beforeEffects, 3);
        }
        expect(
          (effects()['counts'] as Map).values.every((count) => count == 1),
          isTrue,
        );
        expect(effects()['errors'], isEmpty);
        final after = await relayMetrics();
        final state = await control('/state');
        markPhase('complete');
        receipts.add({
          'id': id,
          'status': 'passed',
          'operationCount':
              (state['inbox'] as List).length -
              (beforeState['inbox'] as List).length,
          'effectCount': effectCount() - beforeEffects,
          'reconnectCount':
              (after['connects'] as int) - (beforeRelay['connects'] as int),
          'durationMs': watch.elapsedMilliseconds,
          'phaseMs': phaseTimings,
          'requestWaits': List.of(requestTimings),
          ...evidence,
        });
      } on Object catch (error, stack) {
        if (id == 'H_wake_latency' &&
            !evidence.containsKey('wakeClock_failure')) {
          wakeClock('failure');
        }
        phaseTimings[phase] = watch.elapsedMilliseconds - phaseAt;
        failed = true;
        evidence['failureLocations'] = RegExp(r'([a-zA-Z0-9_]+\.dart):([0-9]+)')
            .allMatches(stack.toString())
            .take(6)
            .map((match) => '${match[1]}:${match[2]}')
            .toList();
        if (error is HttpException) {
          evidence['observerFailureRoute'] = observerFailureRoute;
          evidence['observerConnectionClosed'] = error.message.contains(
            'Connection closed',
          );
        }
        evidence.addAll(hostedConnectEvidence(error, evidence));
        final after = await relayMetrics();
        final state = await control('/state');
        evidence['productionCodes'] = (await newCodes()).toSet().toList();
        evidence['storedReceipts'] =
            metric(after, 'output', 'stored') -
            metric(beforeRelay, 'output', 'stored');
        evidence['connectorBlobReserves'] =
            metric(after, 'input', 'blob_reserve') -
            metric(beforeRelay, 'input', 'blob_reserve');
        evidence['connectorBlobPuts'] =
            (after['put'] as int) - (beforeRelay['put'] as int);
        receipts.add({
          'id': id,
          'status': error is TimeoutException ? 'unknown' : 'failed',
          'errorType': error.runtimeType.toString(),
          'code': switch (id) {
            'H_wake_latency' => hostedWakeFailureCode(
              error,
              evidence['wakePendingObservation'],
            ),
            'H_readd_qa205' ||
            'H_readd_local_remove_qr' => hostedReaddFailureCode(error),
            _ => 'hosted_assertion_failed',
          },
          'phase': phase,
          'operationCount':
              (state['inbox'] as List).length -
              (beforeState['inbox'] as List).length,
          'effectCount': effectCount() - beforeEffects,
          'reconnectCount':
              (after['connects'] as int) - (beforeRelay['connects'] as int),
          'durationMs': watch.elapsedMilliseconds,
          'phaseMs': phaseTimings,
          'requestWaits': List.of(requestTimings),
          ...evidence,
        });
      }
      caseGuard = null;
      File('$root/hosted-cases.new')
        ..writeAsStringSync(jsonEncode(receipts), flush: true)
        ..renameSync('$root/hosted-cases.json');
    }
    expect(failed, isFalse, reason: 'hosted_cases_red');
  } finally {
    await closeWorld();
  }
}
