// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:ui' show Rect;
import 'dart:convert';

import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/providers/agent_artifacts_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_history_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_workspace_files_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_state_provider.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_calendar_event_draft.dart';
import 'package:unboundchat/features/agent/domain/agent_email_draft.dart';
import 'package:unboundchat/features/agent/domain/agent_failure_taxonomy.dart';
import 'package:unboundchat/features/agent/domain/agent_live_trace.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/services/file/file_picker_service.dart';

List<Override> scenarioTimelineOverrides(
  AgentRunTimelineState state, {
  List<AgentRunSource> sources = const [],
  List<AgentWorkspaceFile> files = const [],
  Stream<AgentRunTimelineState>? timelineStream,
  Stream<AgentRunLiveTraceSnapshot>? liveTraceStream,
}) {
  return [
    agentRunTimelineProvider.overrideWith(
      (_, _) => timelineStream ?? Stream.value(state),
    ),
    agentRunSourcesProvider.overrideWith((_, _) => Stream.value(sources)),
    agentRunWorkspaceFilesProvider.overrideWith((_, _) => Stream.value(files)),
    agentRunLiveTraceProvider.overrideWith(
      (_, syncId) =>
          liveTraceStream ??
          Stream.value(AgentRunLiveTraceSnapshot.empty(syncId)),
    ),
    agentArtifactEntriesProvider.overrideWith((_, _) {
      return Stream.value(
        files
            .where((file) => file.kind == AgentWorkspaceFileKind.artifact)
            .map(
              (file) => AgentArtifactEntry.fromFile(
                file,
                extractionStatus: file.extractedText == null
                    ? AgentWorkspaceExtractionStatus.unsupported
                    : AgentWorkspaceExtractionStatus.extracted,
                metadata: const {},
              ),
            )
            .toList(growable: false),
      );
    }),
    agentWorkspaceFileEntriesProvider.overrideWith((_, _) {
      return Stream.value(
        files
            .where((file) => file.kind != AgentWorkspaceFileKind.artifact)
            .map(
              (file) => AgentWorkspaceFileEntry.fromFile(
                file,
                extractionStatus: file.extractedText == null
                    ? AgentWorkspaceExtractionStatus.unsupported
                    : AgentWorkspaceExtractionStatus.extracted,
              ),
            )
            .toList(growable: false),
      );
    }),
  ];
}

AgentRunTimelineState scenarioTimelineState(
  AgentRunFeatureStatus status, {
  List<AgentRunStep> steps = const [],
  AgentPermissionState permissionState = AgentPermissionState.empty,
  String? resultMarkdown,
  String? errorMessage,
  AgentFailureCategory? failureCategory,
}) {
  return AgentRunTimelineState(
    syncId: 'run-1',
    status: status,
    run: scenarioRun(
      status: switch (status) {
        AgentRunFeatureStatus.queued => AgentRunStatus.queued,
        AgentRunFeatureStatus.running ||
        AgentRunFeatureStatus.retrying ||
        AgentRunFeatureStatus.cancelling ||
        AgentRunFeatureStatus.waitingForPermission ||
        AgentRunFeatureStatus.waitingForFeedback ||
        AgentRunFeatureStatus.browserRecoveryNeeded ||
        AgentRunFeatureStatus.confirmationNeeded => AgentRunStatus.running,
        AgentRunFeatureStatus.completed => AgentRunStatus.completed,
        AgentRunFeatureStatus.failed ||
        AgentRunFeatureStatus.interruptedRecoverable ||
        AgentRunFeatureStatus.missing => AgentRunStatus.failed,
        AgentRunFeatureStatus.cancelled => AgentRunStatus.cancelled,
      },
      resultMarkdown: resultMarkdown,
      errorMessage: errorMessage,
      metadata: failureCategory == null
          ? null
          : jsonEncode({'failureCategory': failureCategory.jsonName}),
    ),
    steps: steps,
    permissionState: permissionState,
    failureCategory: failureCategory,
  );
}

AgentRun scenarioRun({
  int id = 1,
  String? syncId,
  String title = 'Agent run',
  String query = 'Agent request (24 bytes)',
  String runType = 'agent_orchestrator',
  AgentRunStatus status = AgentRunStatus.running,
  String? resultMarkdown,
  String? errorMessage,
  String? metadata,
}) {
  final now = DateTime(2026, 6, 8, 12);
  return AgentRun(
    id: id,
    title: title,
    query: query,
    runType: runType,
    status: status,
    resultMarkdown: resultMarkdown,
    errorMessage: errorMessage,
    metadata: metadata,
    createdAt: now,
    updatedAt: now,
    completedAt:
        status == AgentRunStatus.running || status == AgentRunStatus.queued
        ? null
        : now.add(const Duration(seconds: 5)),
    syncId: syncId ?? 'run-$id',
    localRevision: 0,
    pendingSync: false,
    isDeleted: false,
  );
}

AgentRunStep scenarioStep({
  required int id,
  required String title,
  AgentRunStepStatus status = AgentRunStepStatus.completed,
  String? inputJson,
}) {
  final now = DateTime(2026, 6, 8, 12);
  return AgentRunStep(
    id: id,
    runId: 1,
    stepIndex: id,
    title: title,
    status: status,
    inputJson: inputJson,
    createdAt: now,
    updatedAt: now,
  );
}

AgentWorkspaceFile scenarioWorkspaceFile({
  required int id,
  String fileName = 'notes.txt',
  AgentWorkspaceFileKind kind = AgentWorkspaceFileKind.document,
  String? mimeType = 'text/plain',
  String? extractedText,
}) {
  final now = DateTime(2026, 6, 8, 12);
  return AgentWorkspaceFile(
    id: id,
    runId: 1,
    filePath: 'workspace/$fileName',
    fileName: fileName,
    kind: kind,
    mimeType: mimeType,
    fileSize: extractedText?.length ?? 128,
    extractedText: extractedText,
    createdAt: now,
    updatedAt: now,
    localRevision: 0,
    pendingSync: false,
    isDeleted: false,
  );
}

AgentWorkspaceFileEntry scenarioWorkspaceEntry({
  required int id,
  String fileName = 'notes.txt',
  AgentWorkspaceFileKind kind = AgentWorkspaceFileKind.document,
  String? mimeType = 'text/plain',
  int fileSize = 2048,
  AgentWorkspaceExtractionStatus status =
      AgentWorkspaceExtractionStatus.extracted,
  bool hasPreview = true,
}) {
  return AgentWorkspaceFileEntry(
    id: id,
    fileName: fileName,
    kind: kind,
    mimeType: mimeType,
    fileSize: fileSize,
    createdAt: DateTime(2026, 6, 8, 12),
    extractionStatus: status,
    hasPreview: hasPreview,
  );
}

AgentArtifactEntry scenarioArtifactEntry({
  required int id,
  String fileName = 'artifact.md',
  String? mimeType = 'text/markdown',
  int fileSize = 2048,
  bool isGenerated = false,
  bool canPreview = true,
  AgentArtifactPreviewKind previewKind = AgentArtifactPreviewKind.markdown,
}) {
  return AgentArtifactEntry(
    id: id,
    fileName: fileName,
    mimeType: mimeType,
    fileSize: fileSize,
    createdAt: DateTime(2026, 6, 8, 12),
    extractionStatus: AgentWorkspaceExtractionStatus.extracted,
    previewKind: previewKind,
    isGenerated: isGenerated,
    canPreview: canPreview,
  );
}

AgentArtifactPreview scenarioArtifactPreview(
  AgentArtifactEntry entry, {
  String? text = 'Artifact preview text',
}) {
  return AgentArtifactPreview(
    entry: entry,
    previewKind: entry.previewKind,
    text: text,
    isTruncated: false,
  );
}

AgentRunHistoryEntry scenarioHistoryEntry(
  int id,
  AgentRunFeatureStatus status,
) {
  return AgentRunHistoryEntry(
    run: scenarioRun(id: id, status: _runStatusFor(status)),
    status: status,
    permissionState: AgentPermissionState.empty,
    querySummary: 'Agent request ($id bytes)',
    queryByteCount: id,
    safeError: null,
    parentRunSyncId: null,
    continuationKind: null,
    continuationSummary: null,
    refinementSummary: null,
    continuationState: null,
    continuationTextByteCount: null,
    copiedWorkspaceFileCount: null,
    copiedSourceCount: null,
  );
}

AgentRunStatus _runStatusFor(AgentRunFeatureStatus status) {
  return switch (status) {
    AgentRunFeatureStatus.queued => AgentRunStatus.queued,
    AgentRunFeatureStatus.running ||
    AgentRunFeatureStatus.retrying ||
    AgentRunFeatureStatus.cancelling ||
    AgentRunFeatureStatus.waitingForPermission ||
    AgentRunFeatureStatus.waitingForFeedback ||
    AgentRunFeatureStatus.browserRecoveryNeeded ||
    AgentRunFeatureStatus.confirmationNeeded => AgentRunStatus.running,
    AgentRunFeatureStatus.completed => AgentRunStatus.completed,
    AgentRunFeatureStatus.failed ||
    AgentRunFeatureStatus.interruptedRecoverable ||
    AgentRunFeatureStatus.missing => AgentRunStatus.failed,
    AgentRunFeatureStatus.cancelled => AgentRunStatus.cancelled,
  };
}

class ScenarioPermissionActions extends AgentRunPermissionActions {
  ScenarioPermissionActions(super.permissionService);

  final allowed = <String>[];
  final denied = <String>[];

  @override
  Future<void> allowOnceForRun({
    required int runId,
    required AgentPermissionCategory category,
    String? scope,
  }) async {
    allowed.add('$runId:${category.jsonName}${scope == null ? '' : ':$scope'}');
  }

  @override
  Future<void> denyForRun({
    required int runId,
    required AgentPermissionCategory category,
    String? scope,
  }) async {
    denied.add('$runId:${category.jsonName}${scope == null ? '' : ':$scope'}');
  }
}

class ScenarioWorkspaceActions implements AgentWorkspaceFilesActions {
  ScenarioWorkspaceActions(
    List<AgentWorkspaceFileEntry> initialEntries, {
    AgentWorkspaceFileEntry? uploadEntry,
    Map<int, AgentWorkspaceFilePreview> previews = const {},
  }) : _entries = [...initialEntries],
       _uploadEntry = uploadEntry,
       _previews = previews;

  final _controller = StreamController<List<AgentWorkspaceFileEntry>>();
  final List<AgentWorkspaceFileEntry> _entries;
  final AgentWorkspaceFileEntry? _uploadEntry;
  final Map<int, AgentWorkspaceFilePreview> _previews;
  final deletedIds = <int>[];

  Stream<List<AgentWorkspaceFileEntry>> watch() async* {
    yield List<AgentWorkspaceFileEntry>.unmodifiable(_entries);
    yield* _controller.stream;
  }

  void dispose() {
    _controller.close();
  }

  void _emit() {
    if (!_controller.isClosed) {
      _controller.add(List<AgentWorkspaceFileEntry>.unmodifiable(_entries));
    }
  }

  @override
  Future<AgentWorkspaceAddResult> pickAndAddFiles({
    required AgentRun run,
  }) async {
    final upload = _uploadEntry;
    if (upload == null) {
      return const AgentWorkspaceAddResult(addedCount: 0, rejectedCount: 0);
    }
    _entries.add(upload);
    _emit();
    return const AgentWorkspaceAddResult(addedCount: 1, rejectedCount: 0);
  }

  @override
  Future<AgentWorkspaceAddResult> addPickedAttachments({
    required AgentRun run,
    required List<PickedAttachment> attachments,
  }) async {
    return const AgentWorkspaceAddResult(addedCount: 0, rejectedCount: 0);
  }

  @override
  Future<AgentWorkspaceFilePreview?> preview({
    required int runId,
    required int fileId,
    int maxChars = AgentWorkspaceFilesController.previewMaxChars,
  }) async {
    return _previews[fileId];
  }

  @override
  Future<bool> softDelete({required int runId, required int fileId}) async {
    deletedIds.add(fileId);
    _entries.removeWhere((entry) => entry.id == fileId);
    _emit();
    return true;
  }

  @override
  Future<AgentWorkspaceFile?> workspaceFile({
    required int runId,
    required int fileId,
  }) async {
    return null;
  }

  @override
  AgentWorkspaceFileKind classifyAttachment(PickedAttachment attachment) {
    return AgentWorkspaceFileKind.document;
  }
}

class ScenarioArtifactActions implements AgentArtifactActions {
  ScenarioArtifactActions(
    List<AgentArtifactEntry> entries, {
    Map<int, AgentArtifactPreview> previews = const {},
  }) : _entries = entries,
       _previews = previews;

  final _controller = StreamController<List<AgentArtifactEntry>>();
  final List<AgentArtifactEntry> _entries;
  final Map<int, AgentArtifactPreview> _previews;
  final exportedIds = <int>[];
  final copiedIds = <int>[];

  Stream<List<AgentArtifactEntry>> watch() async* {
    yield List<AgentArtifactEntry>.unmodifiable(_entries);
    yield* _controller.stream;
  }

  void dispose() {
    _controller.close();
  }

  @override
  Future<AgentWorkspaceFile?> artifactFile({
    required int runId,
    required int fileId,
  }) async {
    return null;
  }

  @override
  Future<AgentArtifactDraft<AgentEmailDraft>?> emailDraft({
    required int runId,
    required int fileId,
  }) async {
    return null;
  }

  @override
  Future<AgentArtifactDraft<AgentCalendarEventDraft>?> calendarEventDraft({
    required int runId,
    required int fileId,
  }) async {
    return null;
  }

  @override
  Future<AgentEmailDraftSaveResult> saveEmailDraft({
    required int runId,
    required int fileId,
    required AgentEmailDraft draft,
    required int expectedRevision,
  }) async {
    return const AgentEmailDraftSaveResult(
      status: AgentEmailDraftSaveStatus.unavailable,
    );
  }

  @override
  Future<AgentCalendarEventDraftSaveResult> saveCalendarEventDraft({
    required int runId,
    required int fileId,
    required AgentCalendarEventDraft draft,
    required int expectedRevision,
  }) async {
    return const AgentCalendarEventDraftSaveResult(
      status: AgentCalendarEventDraftSaveStatus.unavailable,
    );
  }

  @override
  Future<bool> copyPreviewText({
    required int runId,
    required int fileId,
    int maxChars = AgentArtifactsController.previewMaxChars,
  }) async {
    copiedIds.add(fileId);
    return true;
  }

  @override
  Future<AgentArtifactTransferResult> exportArtifact({
    required int runId,
    required int fileId,
    required String dialogTitle,
    Rect? sharePositionOrigin,
  }) async {
    exportedIds.add(fileId);
    return const AgentArtifactTransferResult(
      status: AgentArtifactTransferStatus.completed,
    );
  }

  @override
  Future<AgentArtifactPreview?> preview({
    required int runId,
    required int fileId,
    int maxChars = AgentArtifactsController.previewMaxChars,
  }) async {
    return _previews[fileId];
  }
}
