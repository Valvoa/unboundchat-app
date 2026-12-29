// SPDX-License-Identifier: MIT
enum LearningActionKind {
  skillCreated,
  skillPatched,
  skillFileWritten,
  skillFileRemoved,
  skillDeleted,
  memoryAdded,
  userProfileAdded,
  memoryProposalStaged,
  skillMarkedStale,
  skillArchived,
}

class LearningAction {
  const LearningAction({
    required this.kind,
    this.skillName,
    this.versionNumber,
    this.priorSkillState,
    this.memoryUndoJson,
    this.proposalJson,
    required this.label,
  });
  final LearningActionKind kind;
  final String? skillName;
  final int? versionNumber;
  final String? priorSkillState;
  final Map<String, Object?>? memoryUndoJson;
  final Map<String, Object?>? proposalJson;
  final String label;
  Map<String, Object?> toJson() => {
    'kind': kind.name,
    'label': label,
    if (skillName != null) 'skillName': skillName,
    if (versionNumber != null) 'versionNumber': versionNumber,
    if (priorSkillState != null) 'priorSkillState': priorSkillState,
    if (memoryUndoJson != null) 'memoryUndoJson': memoryUndoJson,
    if (proposalJson != null) 'proposalJson': proposalJson,
  };
  factory LearningAction.fromJson(Map<String, Object?> json) => LearningAction(
    kind: LearningActionKind.values.byName(json['kind'] as String),
    label: json['label'] as String,
    skillName: json['skillName'] as String?,
    versionNumber: json['versionNumber'] as int?,
    priorSkillState: json['priorSkillState'] as String?,
    memoryUndoJson: (json['memoryUndoJson'] as Map?)?.cast<String, Object?>(),
    proposalJson: (json['proposalJson'] as Map?)?.cast<String, Object?>(),
  );
}

class MemoryProposal {
  const MemoryProposal({
    required this.target,
    required this.operations,
    required this.summary,
  });
  final String target;
  final List<Map<String, Object?>> operations;
  final String summary;
  Map<String, Object?> toJson() => {
    'target': target,
    'operations': operations,
    'summary': summary,
  };
  factory MemoryProposal.fromJson(Map<String, Object?> json) => MemoryProposal(
    target: json['target'] as String,
    summary: json['summary'] as String,
    operations: (json['operations'] as List)
        .map((operation) => (operation as Map).cast<String, Object?>())
        .toList(),
  );
}

class LearningReceipt {
  const LearningReceipt({
    required this.jobUuid,
    required this.conversationId,
    required this.turnRunId,
    required this.status,
    required this.actions,
    required this.createdAt,
  });
  final String jobUuid;
  final int conversationId;
  final int turnRunId;
  final String status;
  final List<LearningAction> actions;
  final DateTime createdAt;
  Map<String, Object?> toJson() => {
    'jobUuid': jobUuid,
    'conversationId': conversationId,
    'turnRunId': turnRunId,
    'status': status,
    'actions': actions.map((action) => action.toJson()).toList(),
    'createdAt': createdAt.toIso8601String(),
  };
  factory LearningReceipt.fromJson(
    Map<String, Object?> json,
  ) => LearningReceipt(
    jobUuid: json['jobUuid'] as String,
    conversationId: json['conversationId'] as int,
    turnRunId: json['turnRunId'] as int,
    status: json['status'] as String,
    actions: (json['actions'] as List)
        .map(
          (action) =>
              LearningAction.fromJson((action as Map).cast<String, Object?>()),
        )
        .toList(),
    createdAt: DateTime.parse(json['createdAt'] as String),
  );
}
