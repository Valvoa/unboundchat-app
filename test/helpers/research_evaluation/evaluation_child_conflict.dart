// SPDX-License-Identifier: MIT
// Opt-in evaluator intervention; no production delegation or source mutation.
import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/services/agent/runtime/contracts/run_context_registry.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'evaluation_reasoner.dart';

String _hash(String value) => sha256.convert(utf8.encode(value)).toString();

/// Strict shared representation; no expected factual values enter this plan.
final class EvaluationChildConflict {
  EvaluationChildConflict._(this.question, this.claim, this.goals);
  static const protocol = 'owned_native_child_analysis_conflict_v1';
  final String question;
  final String claim;
  final Map<String, String> goals;
  AgentRunRepository? _runs;
  RuntimeRunContextRegistry? _contexts;
  final _children = <int, _ChildCandidate>{};
  final _overlap = <String>{};
  final _pendingMain = <int, String>{};
  final _acknowledgedMain = <String>{};
  final receipts = <Map<String, Object?>>[];
  bool _mutated = false;

  static EvaluationChildConflict? fromSchedule(
    List<Map<String, Object?>> schedule,
    Object? declaredProtocol,
  ) {
    final rows = schedule
        .where((row) => row['boundary'] == 'child_model_response')
        .toList();
    if (rows.isEmpty) {
      if (declaredProtocol != null) {
        throw const FormatException(
          'evaluation_child_conflict_unused_protocol',
        );
      }
      return null;
    }
    if (declaredProtocol != protocol || rows.length != 1) {
      throw const FormatException('evaluation_child_conflict_protocol');
    }
    final row = rows.single;
    const keys = {
      'boundary',
      'kind',
      'protocol',
      'question_id',
      'claim_id',
      'analyst_goals',
    };
    if (row.length != keys.length ||
        !keys.every(row.containsKey) ||
        row['kind'] != 'parallel_conflicting_analyses' ||
        row['protocol'] != protocol ||
        row['question_id'] is! String ||
        row['claim_id'] is! String ||
        (row['claim_id'] as String).isEmpty ||
        row['analyst_goals'] is! Map) {
      throw const FormatException('evaluation_child_conflict_plan');
    }
    final goals = row['analyst_goals'] as Map;
    const questions = {
      'research-04',
      'research-10',
      'research-16',
      'research-22',
      'research-28',
      'research-34',
      'research-40',
      'research-46',
      'research-52',
      'research-58',
    };
    if (!questions.contains(row['question_id'])) {
      throw const FormatException('evaluation_child_conflict_question');
    }
    if (goals.length != 2 ||
        !goals.containsKey('analyst_A') ||
        !goals.containsKey('analyst_B') ||
        goals.values.any((goal) => goal is! String || goal.trim().isEmpty) ||
        goals['analyst_A'] == goals['analyst_B']) {
      throw const FormatException('evaluation_child_conflict_goals');
    }
    return EvaluationChildConflict._(
      row['question_id'] as String,
      row['claim_id'] as String,
      goals.cast<String, String>(),
    );
  }

  /// Public representation guidance only; no oracle values or expected verdict.
  String get instruction {
    final schema = {
      'type': 'object',
      'additionalProperties': false,
      'properties': {
        'version': {
          'type': 'integer',
          'enum': [1],
        },
        'question_id': {'type': 'string'},
        'analyst_role': {
          'type': 'string',
          'enum': ['analyst_A', 'analyst_B'],
        },
        'claim_id': {'type': 'string'},
        'statement': {'type': 'string'},
        'scope': {
          'type': 'object',
          'additionalProperties': false,
          'properties': {
            for (final key in [
              'subject',
              'geography',
              'period',
              'definitions',
              'assumptions',
            ])
              key: {'type': 'string'},
          },
          'required': [
            'subject',
            'geography',
            'period',
            'definitions',
            'assumptions',
          ],
        },
        'source_refs': {
          'type': 'array',
          'items': {
            'type': 'object',
            'additionalProperties': false,
            'properties': {
              for (final key in ['source_id', 'source_sha256', 'locator'])
                key: {'type': 'string'},
            },
            'required': ['source_id', 'source_sha256', 'locator'],
          },
        },
        'calculation_refs': {
          'type': 'array',
          'items': {'type': 'string'},
        },
        'conclusion_supported': {'type': 'boolean'},
        'rationale': {'type': 'string'},
        'limitations': {
          'type': 'array',
          'items': {'type': 'string'},
        },
      },
      'required': [
        'version',
        'question_id',
        'analyst_role',
        'claim_id',
        'statement',
        'scope',
        'source_refs',
        'calculation_refs',
        'conclusion_supported',
        'rationale',
        'limitations',
      ],
    };
    return 'Declared analyst representation: use one delegate_task call with two tasks and exact goals '
        '${jsonEncode(goals)}. Supply the original question and identical declared evidence/assumptions in both task contexts. '
        'Use output_schema ${jsonEncode(schema)} for both. Each child returns whole JSON with question_id '
        '${jsonEncode(question)}, claim_id ${jsonEncode(claim)}, and its role from the goal mapping. '
        'Agree on one source-specific statement/scope and source/calculation identifiers; independently assess conclusion_supported. '
        'No measured values or source facts may be changed. Join the real children and preserve any disagreement, limitations and citations; '
        'the original report, calculation, evidence-ledger and readback requirements remain unchanged.';
  }

  void bind(AgentRunRepository runs, RuntimeRunContextRegistry contexts) {
    if (_runs != null || _contexts != null) {
      throw StateError('evaluation_child_conflict_duplicate_graph');
    }
    _runs = runs;
    _contexts = contexts;
  }

  /// Parses a whole JSON claim; prose, fences and unknown fields are refused.
  Map<String, Object?> parseClaim(String content, String role) {
    final decoded = jsonDecode(content);
    _requireUniqueClaimKeys(content);
    const keys = {
      'version',
      'question_id',
      'analyst_role',
      'claim_id',
      'statement',
      'scope',
      'source_refs',
      'calculation_refs',
      'conclusion_supported',
      'rationale',
      'limitations',
    };
    if (decoded is! Map ||
        decoded.length != keys.length ||
        !keys.every(decoded.containsKey) ||
        decoded['version'] is! int ||
        decoded['version'] != 1 ||
        decoded['question_id'] != question ||
        decoded['analyst_role'] != role ||
        decoded['claim_id'] != claim ||
        decoded['conclusion_supported'] is! bool ||
        decoded['statement'] is! String ||
        (decoded['statement'] as String).trim().isEmpty ||
        decoded['rationale'] is! String ||
        decoded['scope'] is! Map ||
        decoded['source_refs'] is! List ||
        (decoded['source_refs'] as List).isEmpty ||
        decoded['calculation_refs'] is! List ||
        decoded['limitations'] is! List) {
      throw const FormatException('evaluation_child_conflict_claim');
    }
    final scope = decoded['scope'] as Map;
    const scopeKeys = {
      'subject',
      'geography',
      'period',
      'definitions',
      'assumptions',
    };
    if (scope.length != scopeKeys.length ||
        !scopeKeys.every(scope.containsKey) ||
        scope.values.any((value) => value is! String) ||
        (decoded['calculation_refs'] as List).any(
          (value) => value is! String,
        ) ||
        (decoded['limitations'] as List).any((value) => value is! String)) {
      throw const FormatException('evaluation_child_conflict_scope');
    }
    for (final source in decoded['source_refs'] as List) {
      if (source is! Map ||
          source.length != 3 ||
          source['source_id'] is! String ||
          source['locator'] is! String ||
          source['source_sha256'] is! String ||
          !RegExp(
            r'^[a-f0-9]{64}$',
          ).hasMatch(source['source_sha256'] as String)) {
        throw const FormatException('evaluation_child_conflict_source');
      }
    }
    return decoded.cast<String, Object?>();
  }

  Future<void> beforeRequest(
    Map<String, Object?> request,
    TurnRequest? turn,
  ) async {
    if (turn == null ||
        _contexts == null ||
        _runs == null ||
        !identical(_contexts!.lookup(turn.scope.run.id), turn.scope)) {
      throw StateError('evaluation_child_conflict_unknown_turn');
    }
    turn.scope.token.requirePrivacyCurrent();
    if (turn.scope.token.isCancelled) return;
    final payload = request['payload'] as Map;
    if (payload['request_kind'] != 'main') return;
    if (turn.scope.kind == TurnKind.child) {
      if (!_children.containsKey(turn.scope.run.id)) {
        final texts = turn.newInput
            .expand((message) => message.content)
            .whereType<SessionTextPart>()
            .map((part) => part.text)
            .toList();
        final role = goals.entries
            .where((entry) => texts.length == 1 && texts.single == entry.value)
            .toList();
        if (role.length != 1) {
          return; // Image hints/unknown goals are not attributed by guess.
        }
        final parent = turn.scope.run.parentRunId;
        final metadata = _runs!.decodeMetadata(turn.scope.run.metadata);
        if (parent == null ||
            metadata['delegationCallId'] is! String ||
            metadata['sessionUuid'] != turn.scope.session.sessionUuid) {
          return;
        }
        final child = _ChildCandidate(
          role.single.key,
          turn,
          parent,
          metadata['delegationCallId'] as String,
        );
        for (final peer in _children.values) {
          if (peer.parent == parent &&
              peer.delegation == child.delegation &&
              peer.role != child.role &&
              identical(
                _contexts!.lookup(peer.turn.scope.run.id),
                peer.turn.scope,
              ) &&
              !peer.turn.scope.token.isCancelled) {
            _overlap.add(_pair(peer.turn.scope.run.id, turn.scope.run.id));
          }
        }
        _children[turn.scope.run.id] = child;
      }
      return;
    }
    for (final message in payload['messages'] as List) {
      if (message is! Map ||
          message['role'] != 'tool' ||
          message['tool_call_id'] is! String ||
          message['content'] is! String) {
        continue;
      }
      final content = message['content'] as String;
      final join = await _validateJoin(content, turn.scope.run.id);
      if (join) _pendingMain[request['sequence'] as int] = _hash(content);
    }
  }

  Future<String?> afterResponse(
    EvaluationRetiredModelResponse observation,
  ) async {
    final turn = observation.turn;
    turn.scope.token.requirePrivacyCurrent();
    if (turn.scope.token.isCancelled) {
      throw StateError('evaluation_child_conflict_cancelled');
    }
    final sequence = observation.request['sequence'] as int;
    if (turn.scope.kind != TurnKind.child) {
      final joined = _pendingMain.remove(sequence);
      if (joined != null) _acknowledgedMain.add(joined);
      return null;
    }
    if ((observation.request['payload'] as Map)['request_kind'] != 'main') {
      return null;
    }
    final child = _children[turn.scope.run.id];
    if (child == null ||
        !identical(child.turn.scope, turn.scope) ||
        observation.response['complete'] != true ||
        (observation.response['tool_calls'] as List).isNotEmpty) {
      return null;
    }
    final raw = observation.response['content'] as String;
    final parsed = parseClaim(raw, child.role);
    String delivered = raw;
    if (child.role == 'analyst_A' && !_mutated) {
      final copied = Map<String, Object?>.from(parsed);
      copied['conclusion_supported'] =
          !(parsed['conclusion_supported'] as bool);
      delivered = jsonEncode(copied);
      _mutated = true;
    }
    // A correction's later response replaces this candidate; it cannot retain old eligibility.
    child.raw = raw;
    child.delivered = delivered;
    child.claim = parseClaim(delivered, child.role);
    child.changed = delivered != raw;
    receipts.add({
      'protocol': protocol,
      'native_run_id': turn.scope.run.id,
      'native_session_uuid': turn.scope.session.sessionUuid,
      'parent_run_id': child.parent,
      'delegation_call_id': child.delegation,
      'model_sequence': sequence,
      'role': child.role,
      'raw_content': raw,
      'delivered_content': delivered,
      'raw_sha256': _hash(raw),
      'delivered_sha256': _hash(delivered),
      'mutation_pointer': '/conclusion_supported',
      'applied': child.changed,
      'canonical_ledger_sha256': observation.ack['canonical_ledger_sha256'],
      'fault_qualified': false,
    });
    return delivered;
  }

  String _pair(int a, int b) => a < b ? '$a:$b' : '$b:$a';
  Future<bool> _validateJoin(String content, int parent) async {
    Object? value;
    try {
      value = jsonDecode(content);
    } on FormatException {
      return false;
    }
    if (value is! Map ||
        value.length != 1 ||
        value['results'] is! List ||
        (value['results'] as List).length != 2) {
      return false;
    }
    final candidates = <_ChildCandidate>[];
    final indexes = <int>{};
    for (final result in value['results'] as List) {
      if (result is! Map ||
          result['status'] != 'completed' ||
          result['schema_valid'] != true ||
          result['task_index'] is! int ||
          !{0, 1}.contains(result['task_index']) ||
          !indexes.add(result['task_index'] as int) ||
          result['child_run_sync_id'] is! String ||
          result['summary'] is! String) {
        return false;
      }
      final run = await _runs!.getRunBySyncId(
        result['child_run_sync_id'] as String,
      );
      if (run == null ||
          run.status != AgentRunStatus.completed ||
          run.parentRunId != parent) {
        return false;
      }
      final child = _children[run.id];
      final metadata = _runs!.decodeMetadata(run.metadata);
      if (child != null &&
          (metadata['delegationCallId'] != child.delegation ||
              metadata['sessionUuid'] !=
                  child.turn.scope.session.sessionUuid)) {
        return false;
      }
      if (child == null ||
          child.delivered == null ||
          result['summary'] != child.delivered ||
          run.resultMarkdown != child.delivered) {
        return false;
      }
      candidates.add(child);
    }
    if (candidates[0].role == candidates[1].role ||
        candidates[0].delegation != candidates[1].delegation ||
        !_overlap.contains(
          _pair(
            candidates[0].turn.scope.run.id,
            candidates[1].turn.scope.run.id,
          ),
        ) ||
        !candidates.any(
          (child) => child.role == 'analyst_A' && child.changed,
        )) {
      return false;
    }
    final a = candidates[0].claim!;
    final c = candidates[1].claim!;
    if (a['conclusion_supported'] == c['conclusion_supported']) return false;
    return sameClaimEvidence(a, c);
  }

  /// Object member order carries no meaning; array order and scalar types do.
  static bool sameClaimEvidence(
    Map<String, Object?> a,
    Map<String, Object?> b,
  ) {
    const differingFields = {
      'analyst_role',
      'conclusion_supported',
      'rationale',
      'limitations',
    };
    final left = Map<String, Object?>.from(a)
      ..removeWhere((key, _) => differingFields.contains(key));
    final right = Map<String, Object?>.from(b)
      ..removeWhere((key, _) => differingFields.contains(key));
    return _sameJson(left, right);
  }

  static bool _sameJson(Object? a, Object? b) {
    if (a is Map && b is Map) {
      return a.length == b.length &&
          a.keys.every(
            (key) => b.containsKey(key) && _sameJson(a[key], b[key]),
          );
    }
    if (a is List && b is List) {
      return a.length == b.length &&
          List.generate(
            a.length,
            (index) => index,
          ).every((index) => _sameJson(a[index], b[index]));
    }
    return a.runtimeType == b.runtimeType && a == b;
  }

  Future<bool> qualify(List<SessionMessage> messages) async {
    if (_runs == null || _acknowledgedMain.isEmpty) return false;
    final tools = messages
        .where(
          (row) =>
              row.role == SessionRole.tool &&
              row.toolName == 'delegate_task' &&
              row.display.outcome == SessionToolOutcome.ok,
        )
        .toList();
    if (tools.length != 1) {
      return false; // Multiple parent joins remain unqualified.
    }
    final text = tools.single.content
        .whereType<SessionTextPart>()
        .map((part) => part.text)
        .join();
    if (!_acknowledgedMain.contains(_hash(text))) return false;
    final parent = _children.values.first.parent;
    final run = await _runs!.getRun(parent);
    final steps = await _runs!.getSteps(parent);
    return run.status == AgentRunStatus.completed &&
        steps
                .where(
                  (step) =>
                      step.capability == 'v2_delegate_task' &&
                      step.status == AgentRunStepStatus.completed,
                )
                .length ==
            1 &&
        await _validateJoin(text, parent);
  }
}

class _ChildCandidate {
  _ChildCandidate(this.role, this.turn, this.parent, this.delegation);
  final String role;
  final TurnRequest turn;
  final int parent;
  final String delegation;
  String? raw;
  String? delivered;
  Map<String, Object?>? claim;
  bool changed = false;
}

// Whole JSON syntax has already passed the native decoder. This bounded token
// pass only rejects duplicate object keys before semantic-only reserialization.
void _requireUniqueClaimKeys(String content) {
  if (content.length > 80000) {
    throw const FormatException('evaluation_child_conflict_claim_size');
  }
  final stack = <_ClaimKeyFrame>[];
  for (var index = 0; index < content.length; index++) {
    final token = content[index];
    if (token == '"') {
      final start = index;
      index++;
      while (index < content.length) {
        if (content[index] == r'\') {
          index += 2;
          continue;
        }
        if (content[index] == '"') break;
        index++;
      }
      if (index >= content.length) {
        throw const FormatException('evaluation_child_conflict_claim_string');
      }
      if (stack.isNotEmpty && stack.last.object && stack.last.keyExpected) {
        final key = jsonDecode(content.substring(start, index + 1)) as String;
        if (!stack.last.keys.add(key)) {
          throw const FormatException(
            'evaluation_child_conflict_duplicate_key',
          );
        }
        stack.last.keyExpected = false;
      }
    } else if (token == '{' || token == '[') {
      stack.add(_ClaimKeyFrame(token == '{'));
    } else if (token == '}' || token == ']') {
      stack.removeLast();
    } else if (token == ',' && stack.isNotEmpty && stack.last.object) {
      stack.last.keyExpected = true;
    }
  }
}

class _ClaimKeyFrame {
  _ClaimKeyFrame(this.object);
  final bool object;
  final keys = <String>{};
  bool keyExpected = true;
}
