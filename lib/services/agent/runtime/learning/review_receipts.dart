// SPDX-License-Identifier: MIT
import 'dart:convert';

import '../../trace/agent_fault_classifier.dart';

import '../../../../features/agent/data/repositories/agent_memory_store_repository.dart';
import '../../../../features/agent/domain/memory_store/memory_store.dart';
import '../../../../features/agent/domain/runtime/learning_receipt.dart';
import '../../../../features/agent/domain/runtime/session_message.dart';
import '../../../../features/agent/domain/skills/skill_operation.dart';
import '../../../logging/app_logger.dart';
import '../../../logging/log_events.dart';
import '../../../logging/log_fields.dart';

/// One memory batch the review's applier evaluated, captured inside the
/// repository transaction so its before/after lists are exact.
class MemoryApplyRecord {
  const MemoryApplyRecord({
    required this.callId,
    required this.target,
    required this.operations,
    required this.before,
    required this.after,
    required this.success,
  });
  final String callId;
  final HermesMemoryTarget target;
  final List<MemoryOperation> operations;
  final List<String> before;
  final List<String> after;
  final bool success;

  /// The repository refuses a batch whose entries exceed the `summary`
  /// column (D14) after the applier accepted it.
  bool get persistable =>
      success && after.every((entry) => entry.runes.length <= 2000);

  bool get stagesUnattended => operations.any(
    (operation) =>
        operation is ReplaceMemoryOperation ||
        operation is RemoveMemoryOperation,
  );
}

/// The review fork's per-turn memory applier. The memory tool returns only
/// Hermes' response text, so the undo token (the exact before/after entries)
/// is captured here, where the repository evaluates each batch.
class RecordingMemoryBatchApplier extends MemoryBatchApplier {
  RecordingMemoryBatchApplier();

  final records = <MemoryApplyRecord>[];
  final _pending = <String, MemoryApplyRecord>{};

  /// Publish undo evidence only after the owning SQL transaction settles.
  Future<MemoryWriteOutcome> recordCommit(
    Future<MemoryWriteOutcome> Function() commit,
  ) async {
    final id = AgentToolCapture.current?.callId;
    try {
      final outcome = await commit();
      final record = _pending[id];
      if (outcome.response['success'] == true &&
          record != null &&
          record.persistable) {
        records.add(record);
      }
      return outcome;
    } finally {
      // The capability gateway owns reporting any propagated write failure.
      _pending.remove(id);
    }
  }

  @override
  MemoryApplyResult applyRequest(
    MemoryStoreState state,
    MemoryToolRequest request,
  ) {
    final result = super.applyRequest(state, request);
    final id = AgentToolCapture.current?.callId;
    if (id != null) {
      _pending[id] = MemoryApplyRecord(
        callId: id,
        target: request.target,
        operations: request.operations,
        before: List.unmodifiable(state.entriesFor(request.target)),
        after: List.unmodifiable(result.state.entriesFor(request.target)),
        success: result.response['success'] == true,
      );
    }
    return result;
  }
}

/// Actions and undo bookkeeping gathered from one review's rows.
class ReviewActions {
  const ReviewActions({required this.actions, required this.skillBase});
  final List<LearningAction> actions;

  /// Skill name → the version before this review's first change (0 = the
  /// review created it). Undo restores this version.
  final Map<String, int> skillBase;

  static const empty = ReviewActions(actions: [], skillBase: {});
}

const _notifyTools = {'memory', 'skill_manage'};

/// Port of Hermes `summarize_background_review_actions`
/// (agent/background_review.py): successful `memory`/`skill_manage` results
/// of the review become receipts that carry their own undo data. Results
/// inherited from the parent snapshot are excluded.
ReviewActions collectReviewActions({
  required List<SessionMessage> reviewRows,
  required List<SessionMessage> prefix,
  List<MemoryApplyRecord>? memoryRecords,
}) {
  final priorIds = <String>{
    for (final row in prefix)
      if (row.role == SessionRole.tool && row.toolCallId != null)
        row.toolCallId!,
  };
  final priorContents = <String>{
    for (final row in prefix)
      if (row.role == SessionRole.tool && row.toolCallId == null) row.text,
  };
  final allIds = <String>{};
  final details = <String, (String, Map<String, Object?>)>{};
  for (final row in reviewRows) {
    if (row.role != SessionRole.assistant) continue;
    for (final call in row.toolCalls) {
      allIds.add(call.id);
      if (!_notifyTools.contains(call.name)) continue;
      details[call.id] = (call.name, _decodeArgs(call.argumentsJson));
    }
  }
  final applied = <String, List<MemoryApplyRecord>>{};
  for (final record in memoryRecords ?? const <MemoryApplyRecord>[]) {
    if (record.persistable) {
      applied.putIfAbsent(record.callId, () => []).add(record);
    }
  }
  var missingRecords = 0;
  final actions = <LearningAction>[];
  final skillVersions = <String, List<int>>{};
  final skillKinds = <String, (LearningActionKind, String?)>{};
  for (final row in reviewRows) {
    if (row.role != SessionRole.tool) continue;
    final id = row.toolCallId;
    if (id != null) {
      if (priorIds.contains(id) ||
          (allIds.isNotEmpty && !details.containsKey(id))) {
        continue;
      }
    } else if (priorContents.contains(row.text)) {
      continue;
    }
    final data = _decodeObject(row.text);
    if (data == null || data['success'] != true) continue;
    final (tool, args) =
        details[id] ?? (row.toolName ?? '', const <String, Object?>{});
    if (tool == 'memory') {
      final matching = applied[id];
      final record = matching == null || matching.isEmpty
          ? null
          : matching.removeAt(0);
      if (record == null) {
        missingRecords++;
        continue;
      }
      if (data['staged'] == true) {
        if (data['proposal_staged'] != true) continue;
        actions.add(
          LearningAction(
            kind: LearningActionKind.memoryProposalStaged,
            label: data['message'] as String? ?? 'Memory change staged',
            proposalJson: MemoryProposal(
              target: record.target.name,
              operations: pinMemoryOperations(record.before, record.operations),
              summary: 'Background review memory change',
            ).toJson(),
          ),
        );
        continue;
      }
      _addMemoryAction(actions, record);
    } else if (tool == 'skill_manage') {
      final versions = data['versions'];
      if (versions is! Map) continue;
      final ops = _decodeSkillOps(args);
      for (final entry in versions.entries) {
        final name = entry.key;
        final version = entry.value;
        if (name is! String || version is! int) continue;
        skillVersions.putIfAbsent(name, () => []).add(version);
        final kind = _skillKind(ops.where((op) => op.name == name));
        final previous = skillKinds[name];
        if (previous == null || _rank(kind.$1) > _rank(previous.$1)) {
          skillKinds[name] = kind;
        }
      }
    }
  }
  if (missingRecords > 0) {
    AppLogger.instance.event(
      LogEvents.agentRuntimeLearningReceiptDegraded,
      fields: {
        'phase': LogValue.token('memory_record_missing'),
        'count': LogValue.count(missingRecords),
      },
    );
  }
  final skillBase = <String, int>{};
  for (final entry in skillVersions.entries) {
    final versions = entry.value..sort();
    final (kind, filePath) = skillKinds[entry.key]!;
    skillBase[entry.key] = versions.first - 1;
    actions.add(
      LearningAction(
        kind: kind,
        skillName: entry.key,
        versionNumber: versions.last,
        label: skillActionLabel(kind, entry.key, filePath: filePath),
      ),
    );
  }
  return ReviewActions(actions: actions, skillBase: skillBase);
}

/// Hermes-style action line (`summarize_background_review_actions`).
String skillActionLabel(
  LearningActionKind kind,
  String name, {
  String? filePath,
}) => switch (kind) {
  LearningActionKind.skillCreated => 'Created skill: $name',
  LearningActionKind.skillDeleted => 'Archived skill: $name',
  LearningActionKind.skillFileWritten =>
    'Updated skill: $name${filePath == null ? '' : ' ($filePath)'}',
  LearningActionKind.skillFileRemoved =>
    'Removed file from skill: $name${filePath == null ? '' : ' ($filePath)'}',
  LearningActionKind.skillMarkedStale => 'Marked skill stale: $name',
  LearningActionKind.skillArchived => 'Archived stale skill: $name',
  _ => 'Updated skill: $name',
};

String memoryActionLabel(HermesMemoryTarget target) =>
    target == HermesMemoryTarget.memory
    ? 'Memory updated'
    : 'User profile updated';

/// A consecutive run of writes to one store becomes one receipt line with
/// one undo token, so undo never has to unwind them in reverse order.
void _addMemoryAction(List<LearningAction> actions, MemoryApplyRecord record) {
  if (_same(record.before, record.after)) return;
  final kind = record.target == HermesMemoryTarget.memory
      ? LearningActionKind.memoryAdded
      : LearningActionKind.userProfileAdded;
  final lastIndex = actions.lastIndexWhere(
    (action) => action.kind == kind && action.memoryUndoJson != null,
  );
  if (lastIndex >= 0) {
    final previous = MemoryUndoToken.fromJson(
      actions[lastIndex].memoryUndoJson!,
    );
    if (_same(previous.after, record.before)) {
      actions[lastIndex] = LearningAction(
        kind: kind,
        label: memoryActionLabel(record.target),
        memoryUndoJson: MemoryUndoToken(
          target: record.target,
          before: previous.before,
          after: record.after,
        ).toJson(),
      );
      return;
    }
  }
  actions.add(
    LearningAction(
      kind: kind,
      label: memoryActionLabel(record.target),
      memoryUndoJson: MemoryUndoToken(
        target: record.target,
        before: record.before,
        after: record.after,
      ).toJson(),
    ),
  );
}

/// Pins each replace/remove to the entry it matched when it was staged, so an
/// approval later applies only to the exact entry the user saw (D23).
List<Map<String, Object?>> pinMemoryOperations(
  List<String> before,
  List<MemoryOperation> operations,
) {
  final working = [...before];
  final pinned = <Map<String, Object?>>[];
  for (final operation in operations) {
    switch (operation) {
      case AddMemoryOperation(:final content):
        pinned.add({'action': 'add', 'content': content});
        if (!working.contains(content.trim())) working.add(content.trim());
      case ReplaceMemoryOperation(:final oldText, :final content):
        final match = _matched(working, oldText.trim());
        pinned.add({
          'action': 'replace',
          'old_text': oldText,
          'content': content,
          'matched_entry': match,
        });
        if (match != null) working[working.indexOf(match)] = content.trim();
      case RemoveMemoryOperation(:final oldText):
        final match = _matched(working, oldText.trim());
        pinned.add({
          'action': 'remove',
          'old_text': oldText,
          'matched_entry': match,
        });
        if (match != null) working.remove(match);
    }
  }
  return pinned;
}

String? _matched(List<String> entries, String oldText) {
  final exact = entries.where((entry) => entry == oldText).toList();
  if (exact.isNotEmpty) return exact.first;
  final partial = entries.where((entry) => entry.contains(oldText)).toList();
  return partial.length == 1 ? partial.first : null;
}

bool _same(List<String> a, List<String> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

List<SkillOperation> _decodeSkillOps(Map<String, Object?> args) {
  try {
    return decodeSkillOperations(args);
    // log-hygiene: ignore a committed batch always decoded; unknown
    // shape falls back to "Updated skill"
  } on FormatException {
    return const [];
  }
}

(LearningActionKind, String?) _skillKind(Iterable<SkillOperation> ops) {
  var best = (LearningActionKind.skillPatched, null as String?);
  var bestRank = -1;
  for (final op in ops) {
    final kind = switch (op) {
      SkillCreate() => (LearningActionKind.skillCreated, null),
      SkillDelete() => (LearningActionKind.skillDeleted, null),
      SkillPatchReplace(:final filePath)
          when filePath != null && filePath != 'SKILL.md' =>
        (LearningActionKind.skillFileWritten, filePath),
      SkillPatchReplace() ||
      SkillPatchRewrite() => (LearningActionKind.skillPatched, null),
      SkillWriteFile(:final filePath) => (
        LearningActionKind.skillFileWritten,
        filePath,
      ),
      SkillRemoveFile(:final filePath) => (
        LearningActionKind.skillFileRemoved,
        filePath,
      ),
    };
    if (_rank(kind.$1) > bestRank) {
      best = kind;
      bestRank = _rank(kind.$1);
    }
  }
  return best;
}

int _rank(LearningActionKind kind) => switch (kind) {
  LearningActionKind.skillCreated => 5,
  LearningActionKind.skillDeleted => 4,
  LearningActionKind.skillPatched => 3,
  LearningActionKind.skillFileWritten => 2,
  LearningActionKind.skillFileRemoved => 1,
  _ => 0,
};

Map<String, Object?> _decodeArgs(String raw) =>
    _decodeObject(raw) ?? const <String, Object?>{};

Map<String, Object?>? _decodeObject(String raw) {
  try {
    final decoded = jsonDecode(raw);
    return decoded is Map ? decoded.cast<String, Object?>() : null;
    // log-hygiene: ignore non-JSON tool text is not a notify-tool
    // success (Hermes skips it too)
  } on FormatException {
    return null;
  }
}
