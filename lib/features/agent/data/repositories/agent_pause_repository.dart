// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;
import 'package:drift/drift.dart';

import '../../../../core/database/database.dart';
import '../../../../core/database/tables.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../services/tools/tool_models.dart';
import '../../../../services/agent/agent_run_lifecycle.dart';
import '../../../../services/agent/runtime/loop/compound_tool_call_id.dart';
import '../../domain/agent_failure_taxonomy.dart';
import '../../domain/agent_permission.dart';
import 'agent_run_repository.dart';

/// The saved approval expired while its claim transaction was in flight.
final class AgentPauseClaimExpiredException implements Exception {
  const AgentPauseClaimExpiredException();
}

/// Private, device-local description of the one tool call awaiting approval.
final class AgentPauseRecord {
  const AgentPauseRecord({
    required this.runId,
    required this.accountNamespace,
    required this.capability,
    required this.arguments,
    required this.argumentsDigest,
    required this.payloadDigest,
    required this.permissionCategory,
    required this.permissionScope,
    required this.deadline,
    required this.stepId,
    required this.toolCallId,
    this.continuation,
    this.claimedAt,
  });

  final int runId;
  final String accountNamespace;
  final String capability;
  final Map<String, dynamic> arguments;
  final String argumentsDigest;
  final String payloadDigest;
  final String permissionCategory;
  final String? permissionScope;
  final DateTime deadline;
  final int stepId;
  final String toolCallId;
  final Map<String, dynamic>? continuation;
  final DateTime? claimedAt;

  bool belongsTo(LocalDataIdentity identity) =>
      accountNamespace == AgentPauseRepository.namespaceFor(identity);

  /// Exact saved intent, excluding the claim marker installed by its owner.
  /// A refreshed pause with the same arguments is a different resume lifetime.
  bool sameResumeIntent(AgentPauseRecord other) =>
      runId == other.runId &&
      accountNamespace == other.accountNamespace &&
      capability == other.capability &&
      argumentsDigest == other.argumentsDigest &&
      payloadDigest == other.payloadDigest &&
      permissionCategory == other.permissionCategory &&
      permissionScope == other.permissionScope &&
      deadline.toUtc() == other.deadline.toUtc() &&
      stepId == other.stepId &&
      toolCallId == other.toolCallId &&
      AgentPauseRepository._canonicalJson(arguments) ==
          AgentPauseRepository._canonicalJson(other.arguments) &&
      AgentPauseRepository._canonicalJson(continuation) ==
          AgentPauseRepository._canonicalJson(other.continuation);

  bool get hasValidArguments =>
      argumentsDigest == AgentPauseRepository.digestArguments(arguments);

  /// A denied output still needs a public result for its already-run code cell.
  /// Other saved denials keep their existing terminal cancellation behavior.
  bool get isCodeOutputWrite {
    final saved = continuation;
    final callId = saved?['toolCallId'];
    final index = saved?['invocationIndex'];
    return saved?['version'] == 2 &&
        saved?['runtime'] == 'agent_v2' &&
        saved?['toolName'] == 'write_file' &&
        (capability == 'v2_write_file' ||
            capability == 'v2_project_write_file') &&
        callId is String &&
        index is int &&
        index >= 0 &&
        toolCallId == '$callId#$index' &&
        CompoundToolCallId.codeParent(callId) != null &&
        CompoundToolCallId.isOutputChild(callId);
  }

  bool get isStructurallyValid {
    final boundPayloadDigest =
        permissionScope != null &&
            RegExp(r'^[0-9a-f]{64}$').hasMatch(permissionScope!)
        ? permissionScope
        : argumentsDigest;
    if (!hasValidArguments ||
        payloadDigest != boundPayloadDigest ||
        !{1, 2}.contains(continuation?['version'])) {
      return false;
    }
    final pending = continuation?['pendingTools'];
    if (pending is! List || pending.isEmpty || pending.first is! Map) {
      return false;
    }
    try {
      final call = ToolCall.fromJson(
        (pending.first as Map).cast<String, dynamic>(),
      );
      return call.id == toolCallId &&
          call.name == capability &&
          AgentPauseRepository.digestArguments(call.arguments) ==
              argumentsDigest;
      // log-hygiene: ignore the caller settles the run as permission_payload_changed
    } on FormatException {
      return false;
      // log-hygiene: ignore the caller settles the run as permission_payload_changed
    } on TypeError {
      return false;
    }
  }
}

/// This table is outside every sync pipeline and has no sync identity.
final class AgentPauseRepository {
  AgentPauseRepository(this._db);

  final AppDatabase _db;

  static String namespaceFor(LocalDataIdentity identity) =>
      identity.namespace ?? 'guest';

  static String digestArguments(Map<String, dynamic> arguments) =>
      sha256.convert(utf8.encode(_canonicalJson(arguments))).toString();

  static String _canonicalJson(Object? value) {
    if (value is Map) {
      final keys = value.keys.map((key) => key.toString()).toList()..sort();
      return '{${keys.map((key) => '${jsonEncode(key)}:${_canonicalJson(value[key])}').join(',')}}';
    }
    if (value is List) {
      return '[${value.map(_canonicalJson).join(',')}]';
    }
    return jsonEncode(value);
  }

  Future<void> save(AgentPauseRecord pause) async {
    if (!pause.belongsTo(_db.localDataIdentity) || !pause.hasValidArguments) {
      throw ArgumentError('Pause identity or arguments digest changed');
    }
    await _db
        .into(_db.agentPermissionPauses)
        .insertOnConflictUpdate(
          AgentPermissionPausesCompanion.insert(
            runId: Value(pause.runId),
            accountNamespace: pause.accountNamespace,
            capability: pause.capability,
            argumentsJson: jsonEncode(pause.arguments),
            argumentsDigest: pause.argumentsDigest,
            payloadDigest: pause.payloadDigest,
            permissionCategory: pause.permissionCategory,
            permissionScope: Value(pause.permissionScope),
            deadlineMicros: pause.deadline.toUtc().microsecondsSinceEpoch,
            stepId: pause.stepId,
            toolCallId: pause.toolCallId,
            continuationJson: Value(
              pause.continuation == null
                  ? null
                  : jsonEncode(pause.continuation),
            ),
            claimedAt: Value(pause.claimedAt),
          ),
        );
  }

  /// Null expected ownership admits only an empty slot. SQLite's write lock
  /// makes the comparison atomic across repository and connection instances.
  Future<bool> saveIfOwned(
    AgentPauseRecord pause, {
    required AgentPauseRecord? expected,
    required bool Function() canWrite,
  }) => _db.transaction(() async {
    await _db.customStatement(
      'UPDATE agent_permission_pauses SET run_id = run_id WHERE 0',
    );
    final occupied = await (_db.select(
      _db.agentPermissionPauses,
    )..where((table) => table.runId.equals(pause.runId))).getSingleOrNull();
    final current = await get(pause.runId);
    if (!canWrite() ||
        current?.claimedAt != null ||
        (expected == null
            ? occupied != null
            : current == null ||
                  !current.sameResumeIntent(expected) ||
                  current.claimedAt?.toUtc() != expected.claimedAt?.toUtc())) {
      return false;
    }
    final run = await (_db.select(
      _db.agentRuns,
    )..where((table) => table.id.equals(pause.runId))).getSingleOrNull();
    if (run == null ||
        run.isDeleted ||
        (run.status != AgentRunStatus.running &&
            run.status != AgentRunStatus.queued)) {
      return false;
    }
    await save(pause);
    if (!canWrite()) throw const AgentRunCancelledException();
    return true;
  });

  /// A completed sibling or a stale cleanup cannot erase a newer pause.
  Future<bool> deleteIfOwned(
    AgentPauseRecord expected, {
    required bool Function() canWrite,
  }) => _db.transaction(() async {
    await _db.customStatement(
      'UPDATE agent_permission_pauses SET run_id = run_id WHERE 0',
    );
    final current = await get(expected.runId);
    if (!canWrite() ||
        current == null ||
        !current.sameResumeIntent(expected) ||
        current.claimedAt?.toUtc() != expected.claimedAt?.toUtc()) {
      return false;
    }
    await delete(expected.runId);
    if (!canWrite()) throw const AgentRunCancelledException();
    return true;
  });

  Future<AgentPauseRecord?> get(int runId) async {
    final row = await (_db.select(
      _db.agentPermissionPauses,
    )..where((table) => table.runId.equals(runId))).getSingleOrNull();
    if (row == null) return null;
    try {
      final arguments = jsonDecode(row.argumentsJson);
      final continuation = row.continuationJson == null
          ? null
          : jsonDecode(row.continuationJson!);
      if (arguments is! Map<String, dynamic> ||
          (continuation != null && continuation is! Map<String, dynamic>)) {
        return null;
      }
      return AgentPauseRecord(
        runId: row.runId,
        accountNamespace: row.accountNamespace,
        capability: row.capability,
        arguments: arguments,
        argumentsDigest: row.argumentsDigest,
        payloadDigest: row.payloadDigest,
        permissionCategory: row.permissionCategory,
        permissionScope: row.permissionScope,
        deadline: DateTime.fromMicrosecondsSinceEpoch(
          row.deadlineMicros,
          isUtc: true,
        ),
        stepId: row.stepId,
        toolCallId: row.toolCallId,
        continuation: continuation,
        claimedAt: row.claimedAt,
      );
      // log-hygiene: ignore startup reconciliation marks an unreadable pause interrupted
    } on FormatException {
      return null;
    }
  }

  Future<void> delete(int runId) async {
    await (_db.delete(
      _db.agentPermissionPauses,
    )..where((table) => table.runId.equals(runId))).go();
  }

  /// Claims only the observed run and pause in their current owner lifetime.
  /// A restart after an uncertain external call may not send it again.
  Future<bool> claimForResume({
    required AgentRun expectedRun,
    required AgentPauseRecord expectedPause,
    required DateTime now,
    required DateTime Function() clock,
    required bool Function() canWrite,
  }) => _db.transaction(() async {
    final run = await (_db.select(
      _db.agentRuns,
    )..where((table) => table.id.equals(expectedRun.id))).getSingleOrNull();
    final pause = await get(expectedRun.id);
    if (!canWrite() ||
        run == null ||
        run.isDeleted ||
        (expectedRun.syncId?.isEmpty ?? true) ||
        run.syncId != expectedRun.syncId ||
        run.metadata != expectedRun.metadata ||
        (run.status != AgentRunStatus.running &&
            run.status != AgentRunStatus.queued) ||
        pause == null ||
        !pause.belongsTo(_db.localDataIdentity) ||
        !pause.isStructurallyValid ||
        !pause.sameResumeIntent(expectedPause) ||
        pause.claimedAt != null ||
        !clock().toUtc().isBefore(pause.deadline.toUtc())) {
      return false;
    }
    final count =
        await (_db.update(_db.agentPermissionPauses)..where(
              (table) => table.runId.equals(run.id) & table.claimedAt.isNull(),
            ))
            .write(AgentPermissionPausesCompanion(claimedAt: Value(now)));
    // Revocation during the write rolls the transaction back before commit.
    if (!canWrite()) throw const AgentRunCancelledException();
    if (!clock().toUtc().isBefore(pause.deadline.toUtc())) {
      throw const AgentPauseClaimExpiredException();
    }
    return count == 1;
  });

  /// null means no local pause; zero keeps the wait; one settles it.
  Future<int?> _reconcileSavedPause(
    AgentRunRepository runs,
    AgentRun run,
    DateTime now,
  ) async {
    final pause = await get(run.id);
    if (pause != null) {
      if (pause.claimedAt != null) {
        await runs.markRunTerminalIfActive(
          id: run.id,
          status: AgentRunStatus.failed,
          metadataPatch: const {
            AgentRunLifecycle.statusReason: 'permission_resume_unknown',
            agentFailureCategoryMetadataKey: 'interrupted',
          },
        );
        return 1;
      }
      if (!pause.belongsTo(_db.localDataIdentity)) {
        await runs.markRunTerminalIfActive(
          id: run.id,
          status: AgentRunStatus.failed,
          metadataPatch: const {
            AgentRunLifecycle.statusReason: 'permission_account_changed',
            agentFailureCategoryMetadataKey: 'permission_denied',
          },
        );
        return 1;
      }
      if (!now.toUtc().isBefore(pause.deadline.toUtc())) {
        await runs.markRunTerminalIfActive(
          id: run.id,
          status: AgentRunStatus.cancelled,
          metadataPatch: const {
            AgentRunLifecycle.statusReason:
                AgentRunLifecycle.permissionWaitExpired,
          },
        );
        return 1;
      }
      final permissions = AgentPermissionState.fromRunMetadata(
        runs.decodeMetadata(run.metadata),
      );
      final category = AgentPermissionCategory.values
          .where((value) => value.jsonName == pause.permissionCategory)
          .firstOrNull;
      final pending = category == null
          ? null
          : permissions.pendingFor(category, scope: pause.permissionScope);
      final decision = category == null
          ? AgentPermissionDecision.deny
          : pause.permissionScope == null
          ? permissions.decisionFor(category)
          : permissions.decisionForScope(category, pause.permissionScope!);
      final valid =
          pause.isStructurallyValid &&
          RegExp(r'^[0-9a-f]{64}$').hasMatch(pause.payloadDigest) &&
          category != null &&
          (decision != AgentPermissionDecision.needsConfirmation ||
              pending != null) &&
          (pending == null ||
              (pending.capabilityName == pause.capability &&
                  pending.expiresAt.toUtc() == pause.deadline.toUtc()));
      if (valid &&
          (decision != AgentPermissionDecision.deny ||
              pause.isCodeOutputWrite)) {
        return 0;
      }
      if (valid && decision == AgentPermissionDecision.deny) {
        await runs.markRunTerminalIfActive(
          id: run.id,
          status: AgentRunStatus.cancelled,
          metadataPatch: const {
            AgentRunLifecycle.statusReason: 'permission_denied',
            agentFailureCategoryMetadataKey: 'permission_denied',
          },
        );
        return 1;
      }
      if (!valid) {
        await runs.markRunTerminalIfActive(
          id: run.id,
          status: AgentRunStatus.failed,
          metadataPatch: const {
            AgentRunLifecycle.statusReason: 'permission_payload_changed',
            agentFailureCategoryMetadataKey: 'permission_denied',
          },
        );
        return 1;
      }
    }
    return null;
  }

  Future<int> reconcileInterruptedActiveRuns(
    AgentRunRepository runs, {
    required String safeMessage,
    DateTime Function()? clock,
  }) async {
    for (final run in await runs.getActiveRuns()) {
      await runs.withRetiredExecutionOwner(
        run,
        () => runs.expirePermissionWaitIfActive(id: run.id, clock: clock),
      );
    }
    final activeRuns = await runs.getActiveRuns();
    var updated = 0;
    for (final run in activeRuns) {
      updated +=
          await runs.withRetiredExecutionOwner<int>(run, () async {
            final pauseOutcome = await _reconcileSavedPause(
              runs,
              run,
              (clock ?? DateTime.now)(),
            );
            if (pauseOutcome != null) {
              return pauseOutcome;
            }
            final didUpdate = await runs.markRunTerminalIfActive(
              id: run.id,
              status: AgentRunStatus.failed,
              errorMessage: safeMessage,
              metadataPatch: {
                'statusReason': 'interrupted',
                'recoverable': true,
                'safeMessage': safeMessage,
                agentFailureCategoryMetadataKey:
                    AgentFailureCategory.interrupted.jsonName,
              },
            );
            return didUpdate ? 1 : 0;
          }) ??
          0;
    }
    return updated;
  }
}
