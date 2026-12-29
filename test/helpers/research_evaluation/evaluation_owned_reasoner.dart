// SPDX-License-Identifier: MIT
// Fresh opt-in physical child ownership; the used Atomic v5 callback is unchanged.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:unboundchat/services/privacy/ai_transfer_client_admission.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'evaluation_reasoner.dart';
import 'evaluation_deadlines.dart';

const ownedReasonerTransport =
    'structured_argument_fields_v6_owned_native_auxiliary';
const ownedReasonerPhases = {'main', 'compression', 'aux_ocr', 'aux_ui'};

bool _sameJson(Object? left, Object? right) {
  if (left is Map && right is Map) {
    return left.length == right.length &&
        left.keys.every(
          (key) => right.containsKey(key) && _sameJson(left[key], right[key]),
        );
  }
  if (left is List && right is List) {
    if (left.length != right.length) return false;
    for (var index = 0; index < left.length; index++) {
      if (!_sameJson(left[index], right[index])) return false;
    }
    return true;
  }
  if (left is num && right is num && left.runtimeType != right.runtimeType) {
    return false;
  }
  return left == right;
}

/// Contains the real unresolved operation; retirement retry rejoins it.
class EvaluationOwnedReasonerRetirementFailure implements Exception {
  EvaluationOwnedReasonerRetirementFailure(
    this.owner,
    this.sequence,
    this.cause,
  );
  final EvaluationOwnedReasoner owner;
  final int sequence;
  final Object cause;
  @override
  String toString() => 'evaluation_owned_reasoner_retirement_unproven';
}

/// Accounting-only refusal from an authenticated, reaped owned request.
/// The private constructor cannot be used to manufacture a measured response.
final class EvaluationOwnedReasonerAdmissionRefusal implements Exception {
  EvaluationOwnedReasonerAdmissionRefusal._(
    this.usage,
    this.cause,
    this.stackTrace,
  );
  final Map<String, Object?> usage;
  final AiTransferAdmissionException cause;
  final StackTrace stackTrace;
}

class _OwnedRequest {
  _OwnedRequest(this.runId, this.sequence, this.digest, this.stem);
  final String runId;
  final int sequence;
  final String digest;
  final String stem;
  bool cancelled = false;
  late Future<Map<String, Object?>> settled;
  Future<void>? cancellation;
  Object? cancellationFailure;
  bool responseAbandoned = false;
}

/// Opaque cleanup authority for exactly one actual composed native graph.
class EvaluationOwnedReasonerGraph {
  EvaluationOwnedReasonerGraph._(this._owner, this.runId);
  final EvaluationOwnedReasoner _owner;
  final String runId;
  Future<void> retire() => _owner._retire(this);
}

/// Exactly one ledger/sequence/deadline transport for every declared native phase.
class EvaluationOwnedReasoner extends AtomicEvaluationReasoner {
  EvaluationOwnedReasoner(
    super.directory, {
    required Set<String> phases,
    super.timeout,
    this.retirementTimeout = evaluationRetirementWait,
    this.deadlineTimer,
    this.onQueued,
  }) : phases = Set.unmodifiable(phases) {
    if (!phases.contains('main') || !ownedReasonerPhases.containsAll(phases)) {
      throw ArgumentError('evaluation_owned_reasoner_phases');
    }
  }
  final void Function(TurnRequest)? onQueued;
  final Set<String> phases;
  final Duration retirementTimeout;
  final Timer Function(Duration, void Function())? deadlineTimer;
  final _active = <int, _OwnedRequest>{};
  final receipts = <Map<String, Object?>>[];
  bool _retiring = false;
  Object? _quarantined;
  bool get isQuarantined => _quarantined != null;
  String? _taskClaim;
  EvaluationOwnedReasonerGraph? _graphClaim;

  @override
  Future<void> publish(String name, Map<String, Object?> value) async {
    if (name != 'terminal.json') return super.publish(name, value);
    final bytes = utf8.encode(jsonEncode(value));
    if (bytes.length <= 65536) return super.publish(name, value);
    if (bytes.length > 8 * 1024 * 1024) {
      throw StateError('evaluation_terminal_evidence_bound');
    }
    final payload = value['payload'];
    if (value['version'] != 1 ||
        value['operation'] != 'terminal' ||
        value['run_id'] is! String ||
        payload is! Map ||
        payload['status'] is! String) {
      throw StateError('evaluation_terminal_evidence_shape');
    }
    // Evidence is committed first; a terminal can never reference a partial
    // write. Keep the existing driver envelope bound and every diagnostic byte.
    await super.publish('full-terminal-receipt.json', value);
    await super.publish(name, {
      'version': 1,
      'run_id': value['run_id'],
      'operation': 'terminal',
      'payload': {
        'status': payload['status'],
        if (payload.containsKey('surface_retired'))
          'surface_retired': payload['surface_retired'],
        if (payload.containsKey('retirement_owner_retained'))
          'retirement_owner_retained': payload['retirement_owner_retained'],
        'evidence_receipt': {
          'file': 'full-terminal-receipt.json',
          'bytes': bytes.length,
          'sha256': sha256.convert(bytes).toString(),
        },
      },
    });
  }

  void claimTask(String taskId) {
    if (taskId.isEmpty ||
        _taskClaim != null ||
        _graphClaim != null ||
        _retiring) {
      throw StateError('evaluation_owned_reasoner_task_claim');
    }
    _taskClaim = taskId;
  }

  EvaluationOwnedReasonerGraph claimGraph(String runId) {
    if (runId.isEmpty ||
        _graphClaim != null ||
        _retiring ||
        (_taskClaim != null && _taskClaim != runId)) {
      throw StateError('evaluation_owned_reasoner_graph_claim');
    }
    return _graphClaim = EvaluationOwnedReasonerGraph._(this, runId);
  }

  Future<void> rejoinRetirement() {
    final graph = _graphClaim;
    if (!_retiring || graph == null) {
      throw StateError('evaluation_owned_reasoner_retirement_not_started');
    }
    return _retire(graph);
  }

  String? _runId;
  int _lastSequence = 0;
  Future<void> _laneTail = Future<void>.value();

  /// One native admission lane; queued Stop never signals the preceding child.
  Future<void Function()> acquire(
    CancelToken cancellation,
    TurnRequest actualTurn,
  ) async {
    final previous = _laneTail;
    final released = Completer<void>();
    _laneTail = released.future;
    try {
      onQueued?.call(actualTurn);
      await Future.any<void>([
        previous,
        cancellation.whenCancel.then<void>(
          (_) => throw const AgentRunCancelledException(),
        ),
        actualTurn.scope.token.cancelled.then<void>(
          (_) => throw const AgentRunCancelledException(),
        ),
      ]);
      actualTurn.scope.token.requirePrivacyCurrent();
      if (_quarantined != null) {
        throw StateError('evaluation_owned_reasoner_quarantined');
      }
      if (_retiring || cancellation.isCancelled) {
        throw const AgentRunCancelledException();
      }
      return () {
        if (!released.isCompleted) released.complete();
      };
    } catch (_) {
      // A removed waiter preserves the FIFO fence until the prior owner settles.
      unawaited(
        previous.then((_) {
          if (!released.isCompleted) released.complete();
        }),
      );
      rethrow;
    }
  }

  @override
  Future<Map<String, Object?>> call(Map<String, Object?> request) async =>
      throw StateError('evaluation_owned_reasoner_native_context_required');

  Future<Map<String, Object?>> requestOwned(
    Map<String, Object?> request, {
    required CancelToken cancellation,
    required TurnRequest actualTurn,
  }) async {
    actualTurn.scope.token.requirePrivacyCurrent();
    if (_quarantined != null) {
      throw StateError('evaluation_owned_reasoner_quarantined');
    }
    if (_retiring || cancellation.isCancelled) {
      throw const AgentRunCancelledException();
    }
    final payload = (request['payload'] as Map).cast<String, Object?>();
    final kind = payload['request_kind'];
    final runId = request['run_id'];
    final sequence = request['sequence'];
    if (runId is! String ||
        sequence is! int ||
        sequence != _lastSequence + 1 ||
        _graphClaim?.runId != runId ||
        (_runId != null && _runId != runId) ||
        !phases.contains(kind) ||
        payload['run_id'] != runId ||
        payload['model_request_seq'] != sequence ||
        request['version'] is! int ||
        request['version'] != 1 ||
        request['operation'] != 'model_request') {
      throw const FormatException('evaluation_owned_reasoner_request_identity');
    }
    if (kind != 'main' &&
        (payload['tools'] is! List || (payload['tools'] as List).isNotEmpty)) {
      throw const FormatException('evaluation_owned_reasoner_auxiliary_tools');
    }
    final envelope = {
      ...request,
      'payload': {...payload, 'reasoner_transport': ownedReasonerTransport},
    };
    final bytes = utf8.encode(jsonEncode(envelope));
    final stem = 'model-${sequence.toString().padLeft(6, '0')}';
    for (final suffix in ['request', 'cancel', 'retired', 'response']) {
      if (await FileSystemEntity.type(
            '${directory.path}/$stem.$suffix.json',
            followLinks: false,
          ) !=
          FileSystemEntityType.notFound) {
        throw StateError('evaluation_owned_reasoner_stale_sidecar');
      }
    }
    _runId = runId;
    _lastSequence = sequence;
    final operation = _OwnedRequest(
      runId,
      sequence,
      sha256.convert(bytes).toString(),
      stem,
    );
    _active[sequence] = operation;
    // Listener failures remain explicit owned-operation failures, never detached.
    unawaited(
      cancellation.whenCancel.then((_) async {
        try {
          await _cancel(operation);
        } catch (error) {
          operation.cancellationFailure = error;
        }
      }),
    );
    operation.settled =
        _publishAndWait(operation, bytes, cancellation, actualTurn).catchError((
          Object error,
          StackTrace stack,
        ) async {
          // Invalid projected evidence is a fatal quarantined owner, not an
          // advertised corrected-projection recovery. Delayed ACK stays pending.
          if (_active.containsKey(sequence) &&
              error is! AgentRunCancelledException) {
            try {
              await _cancel(operation);
            } catch (cancellation) {
              _quarantined = error;
              operation.cancellationFailure = cancellation;
              throw EvaluationOwnedReasonerRetirementFailure(this, sequence, (
                primary: error,
                cancellation: cancellation,
              ));
            }
            _quarantined = error;
          }
          Error.throwWithStackTrace(error, stack);
        });
    try {
      return await waitForEvaluationDeadline(
        operation.settled,
        timeout,
        deadlineTimer: deadlineTimer,
        deadlineCode: 'evaluation_owned_reasoner_response_deadline',
      );
    } on TimeoutException catch (error) {
      operation.responseAbandoned = true;
      if (!_active.containsKey(sequence)) {
        throw TimeoutException('evaluation_owned_reasoner_response_deadline');
      }
      await _cancel(operation);
      throw EvaluationOwnedReasonerRetirementFailure(this, sequence, error);
    }
  }

  Future<Map<String, Object?>> _publishAndWait(
    _OwnedRequest operation,
    List<int> bytes,
    CancelToken cancellation,
    TurnRequest actualTurn,
  ) async {
    try {
      await directory.create(recursive: true);
      final temporary = File(
        '${directory.path}/${operation.stem}.request.json.tmp',
      );
      await temporary.writeAsBytes(bytes, flush: true);
      await temporary.rename(
        '${directory.path}/${operation.stem}.request.json',
      );
    } catch (_) {
      _active.remove(
        operation.sequence,
      ); // No published request authorizes a child.
      rethrow;
    }
    return _waitForRetirement(operation, cancellation, actualTurn);
  }

  Future<void> _cancel(_OwnedRequest operation) {
    if (!_active.containsKey(operation.sequence)) return Future<void>.value();
    operation.cancelled = true;
    return operation.cancellation ??= publish('${operation.stem}.cancel.json', {
      'version': 1,
      'run_id': operation.runId,
      'sequence': operation.sequence,
      'operation': 'model_cancel',
      'request_sha256': operation.digest,
    });
  }

  Future<Map<String, Object?>> _readObject(
    File file,
    int bound, {
    void Function(String)? onDigest,
  }) async {
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw StateError('evaluation_owned_reasoner_sidecar_type');
    }
    final handle = await file.open();
    try {
      final bytes = await handle.read(bound + 1);
      if (bytes.length > bound) {
        throw StateError('evaluation_owned_reasoner_sidecar_bound');
      }
      onDigest?.call(sha256.convert(bytes).toString());
      final value = jsonDecode(utf8.decode(bytes));
      if (value is! Map) {
        throw const FormatException('evaluation_owned_reasoner_sidecar_shape');
      }
      return value.cast<String, Object?>();
    } finally {
      await handle.close();
    }
  }

  Future<Map<String, Object?>> _waitForRetirement(
    _OwnedRequest operation,
    CancelToken cancellation,
    TurnRequest actualTurn,
  ) async {
    final ackFile = File('${directory.path}/${operation.stem}.retired.json');
    while (!await ackFile.exists()) {
      if (operation.cancellationFailure case final error?) {
        throw EvaluationOwnedReasonerRetirementFailure(
          this,
          operation.sequence,
          error,
        );
      }
      if (cancellation.isCancelled || actualTurn.scope.token.isCancelled) {
        await _cancel(operation);
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    final ack = await _readObject(ackFile, 65536);
    const keys = {
      'version',
      'run_id',
      'sequence',
      'operation',
      'request_sha256',
      'transport',
      'retirement_state',
      'direct_child_reaped',
      'owned_pid',
      'returncode',
      'failure',
      'descendant_retirement',
      'inference_adapter_transport',
    };
    final reaped = ack['retirement_state'] == 'direct_child_reaped';
    if (ack.keys.toSet().difference(keys).isNotEmpty ||
        ack.length != keys.length ||
        ack['version'] is! int ||
        ack['version'] != 1 ||
        ack['run_id'] != operation.runId ||
        ack['sequence'] is! int ||
        ack['sequence'] != operation.sequence ||
        ack['operation'] != 'model_retired' ||
        ack['request_sha256'] != operation.digest ||
        ack['transport'] != ownedReasonerTransport ||
        ack['direct_child_reaped'] is! bool ||
        ack['direct_child_reaped'] != reaped ||
        ack['descendant_retirement'] != 'not_credited_by_this_ack' ||
        (ack['inference_adapter_transport'] != null &&
            ack['inference_adapter_transport'] !=
                'structured_argument_fields_v5_target_permission_context') ||
        (ack['failure'] != null &&
            (ack['failure'] is! String ||
                (ack['failure'] as String).length > 256)) ||
        (reaped
            ? (ack['owned_pid'] is! int ||
                  (ack['owned_pid'] as int) <= 1 ||
                  ack['returncode'] is! int)
            : (ack['retirement_state'] != 'no_child_started' ||
                  ack['owned_pid'] != null ||
                  ack['returncode'] != null ||
                  ack['failure'] is! String ||
                  (ack['failure'] as String).isEmpty))) {
      throw const FormatException('evaluation_owned_reasoner_retired_identity');
    }
    final canonical = await _canonicalRetirement(operation, ack);
    receipts.add({
      ...ack,
      'canonical_ledger_sha256': canonical.digest,
      'native_run_id': actualTurn.scope.run.id,
      'native_session_uuid': actualTurn.scope.session.sessionUuid,
      'native_turn_kind': actualTurn.scope.kind.name,
    });
    _active.remove(operation.sequence);
    if (operation.cancelled ||
        cancellation.isCancelled ||
        ack['failure'] == 'own_model_cancelled') {
      throw const AgentRunCancelledException();
    }
    if (ack['failure'] != null) {
      throw StateError('evaluation_owned_reasoner_failed');
    }
    _requireMeasuredCurrent(actualTurn, canonical.measuredUsage);
    final responseFile = File(
      '${directory.path}/${operation.stem}.response.json',
    );
    while (!await responseFile.exists()) {
      if (cancellation.isCancelled || actualTurn.scope.token.isCancelled) {
        throw const AgentRunCancelledException();
      }
      if (operation.responseAbandoned) {
        throw TimeoutException('evaluation_owned_reasoner_response_deadline');
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    final response = await _readObject(responseFile, 1024 * 1024);
    if (response['version'] is! int ||
        response['version'] != 1 ||
        response['run_id'] != operation.runId ||
        response['sequence'] is! int ||
        response['sequence'] != operation.sequence ||
        response['operation'] != 'model_response' ||
        response['payload'] is! Map) {
      throw const FormatException(
        'evaluation_owned_reasoner_response_identity',
      );
    }
    if (!_sameJson(response, canonical.response)) {
      throw const FormatException(
        'evaluation_owned_reasoner_response_projection',
      );
    }
    _requireMeasuredCurrent(actualTurn, canonical.measuredUsage);
    return (response['payload'] as Map).cast<String, Object?>();
  }

  void _requireMeasuredCurrent(
    TurnRequest turn,
    Map<String, Object?>? measured,
  ) {
    try {
      turn.scope.token.requirePrivacyCurrent();
    } on AiTransferAdmissionException catch (error, stackTrace) {
      if (measured == null) rethrow;
      throw EvaluationOwnedReasonerAdmissionRefusal._(
        measured,
        error,
        stackTrace,
      );
    }
  }

  Future<({String digest, Map? response, Map<String, Object?>? measuredUsage})>
  _canonicalRetirement(
    _OwnedRequest operation,
    Map<String, Object?> ack,
  ) async {
    late String digest;
    final ledger = await _readObject(
      File('${directory.path}/reasoner-ledger.json'),
      8 * 1024 * 1024,
      onDigest: (value) => digest = value,
    );
    final calls = ledger['calls'];
    final declared = ledger['owned_phases'];
    if (ledger['run_id'] != operation.runId ||
        ledger['transport'] != ownedReasonerTransport ||
        declared is! List ||
        declared.length != phases.length ||
        declared.toSet().length != phases.length ||
        !phases.containsAll(declared) ||
        calls is! List ||
        calls.length < operation.sequence) {
      throw const FormatException('evaluation_owned_reasoner_canonical_ledger');
    }
    final entry = calls[operation.sequence - 1];
    if (entry is! Map ||
        entry['sequence'] is! int ||
        entry['sequence'] != operation.sequence ||
        entry['owned_state'] != 'settled' ||
        entry['request_sha256'] != operation.digest ||
        entry['failure'] != ack['failure'] ||
        !_sameJson(entry['retirement_ack'], ack) ||
        !const {
          'measured',
          'no_child_started',
          'unknown_after_retirement',
        }.contains(entry['usage_status'])) {
      throw const FormatException('evaluation_owned_reasoner_canonical_entry');
    }
    // Python json_digest uses ensure_ascii=False and default ', ' / ': '. The
    // strict ACK has primitive values only; retain actual decoded key order.
    final embedded = (entry['retirement_ack'] as Map).cast<String, Object?>();
    final encoded =
        '{${embedded.entries.map((e) => '${jsonEncode(e.key)}: ${jsonEncode(e.value)}').join(', ')}}';
    if (entry['retirement_ack_sha256'] !=
        sha256.convert(utf8.encode(encoded)).toString()) {
      throw const FormatException(
        'evaluation_owned_reasoner_canonical_ack_digest',
      );
    }
    final response = entry['response'];
    if (ack['failure'] == 'own_model_cancelled'
        ? response != null
        : response is! Map) {
      throw const FormatException(
        'evaluation_owned_reasoner_canonical_response',
      );
    }
    Map<String, Object?>? measured;
    if (ack['direct_child_reaped'] == true &&
        ack['failure'] == null &&
        entry['usage_status'] == 'measured') {
      final usage = entry['usage'];
      final payload = response is Map ? response['payload'] : null;
      if (usage is! Map ||
          payload is! Map ||
          !_sameJson(usage, payload['usage']) ||
          usage['input_tokens'] is! int ||
          usage['output_tokens'] is! int ||
          usage['cached_input_tokens'] is! int ||
          (usage['input_tokens'] as int) < 0 ||
          (usage['output_tokens'] as int) < 0 ||
          (usage['cached_input_tokens'] as int) < 0 ||
          (usage['cached_input_tokens'] as int) >
              (usage['input_tokens'] as int)) {
        throw const FormatException(
          'evaluation_owned_reasoner_measured_usage_identity',
        );
      }
      measured = Map.unmodifiable(usage.cast<String, Object?>());
    }
    return (
      digest: digest,
      response: response as Map?,
      measuredUsage: measured,
    );
  }

  Future<void> _retire(EvaluationOwnedReasonerGraph graph) async {
    if (!identical(_graphClaim, graph)) {
      throw StateError('evaluation_owned_reasoner_foreign_graph');
    }
    _retiring = true;
    final operations = _active.values.toList();
    for (final operation in operations) {
      await _cancel(operation);
    }
    for (final operation in operations) {
      try {
        await operation.settled.timeout(retirementTimeout);
      } on AgentRunCancelledException {
        // Matching ACK removed the owned operation before native cancellation.
        if (_active.containsKey(operation.sequence)) rethrow;
      } catch (error) {
        if (!_active.containsKey(operation.sequence)) continue;
        throw EvaluationOwnedReasonerRetirementFailure(
          this,
          operation.sequence,
          error,
        );
      }
    }
    try {
      await _laneTail.timeout(retirementTimeout);
    } catch (error) {
      throw EvaluationOwnedReasonerRetirementFailure(
        this,
        _lastSequence,
        error,
      );
    }
  }
}
