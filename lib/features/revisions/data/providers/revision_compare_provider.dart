// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter/foundation.dart' show compute;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../../../../core/database/database.dart';
import '../../../../core/database/database_provider.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/local_data/local_data_partition_controller.dart';
import '../../../workspace/data/workspace_providers.dart';
import '../../../workspace/data/workspace_text_reader.dart';
import '../../../workspace/domain/workspace_file_store.dart';
import '../../../workspace/domain/workspace_path.dart';
import '../../../../services/document/agent_document_service.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../agent/data/repositories/agent_workspace_repository.dart';
import '../../../projects/data/repositories/project_repository.dart';

part 'workspace_revision_compare.dart';

final agentDocumentServiceProvider = Provider<AgentDocumentService>((ref) {
  return const AgentDocumentService();
});

final revisionCompareControllerProvider = Provider<RevisionCompareActions>((
  ref,
) {
  final db = ref.watch(databaseProvider);
  final admission = ref.watch(localDataWorkAdmissionBarrierProvider);
  final generation = admission.graphGeneration;
  return RevisionCompareController(
    projectRepository: ref.watch(projectRepositoryProvider),
    workspaceRepository: ref.watch(agentWorkspaceRepositoryProvider),
    documentService: ref.watch(agentDocumentServiceProvider),
    workspaceStore: () => ref.read(workspaceFileStoreProvider.future),
    workspaceOwnerIsCurrent: (target) =>
        ref.mounted &&
        target.identity == db.localDataIdentity &&
        target.generation == generation &&
        admission.captureGeneration(db.localDataIdentity) == generation,
  );
});

final revisionSummariesProvider = FutureProvider.autoDispose
    .family<List<RevisionSummary>, RevisionCompareTarget>((ref, target) {
      return ref.watch(revisionCompareControllerProvider).revisions(target);
    });

abstract class RevisionCompareActions {
  Future<List<RevisionSummary>> revisions(RevisionCompareTarget target);

  Future<RevisionCompareResult> compare({
    required RevisionCompareTarget target,
    required int baseRevision,
    required int targetRevision,
    int maxExcerpts = RevisionCompareController.defaultMaxExcerpts,
  });
}

enum RevisionCompareTargetKind { projectFile, agentArtifact, workspace }

class RevisionCompareTarget {
  const RevisionCompareTarget._({
    required this.kind,
    required this.fileId,
    this.projectId,
    this.runId,
    this.displayName,
    this.identity,
    this.generation,
    this.scope,
    this.path,
    this.fileUuid,
  });

  const RevisionCompareTarget.projectFile({
    required int projectId,
    required int fileId,
    String? displayName,
  }) : this._(
         kind: RevisionCompareTargetKind.projectFile,
         projectId: projectId,
         fileId: fileId,
         displayName: displayName,
       );

  const RevisionCompareTarget.agentArtifact({
    required int runId,
    required int fileId,
    String? displayName,
  }) : this._(
         kind: RevisionCompareTargetKind.agentArtifact,
         runId: runId,
         fileId: fileId,
         displayName: displayName,
       );

  const RevisionCompareTarget.workspace({
    required LocalDataIdentity identity,
    required int generation,
    required WorkspaceScopeBinding scope,
    required WorkspacePath path,
    required String fileUuid,
    String? displayName,
  }) : this._(
         kind: RevisionCompareTargetKind.workspace,
         fileId: 0,
         identity: identity,
         generation: generation,
         scope: scope,
         path: path,
         fileUuid: fileUuid,
         displayName: displayName,
       );

  final LocalDataIdentity? identity;
  final int? generation;
  final WorkspaceScopeBinding? scope;
  final WorkspacePath? path;
  final String? fileUuid;

  final RevisionCompareTargetKind kind;
  final int? projectId;
  final int? runId;
  final int fileId;
  final String? displayName;

  @override
  bool operator ==(Object other) {
    return other is RevisionCompareTarget &&
        other.kind == kind &&
        other.projectId == projectId &&
        other.runId == runId &&
        other.fileId == fileId &&
        other.displayName == displayName &&
        other.identity == identity &&
        other.generation == generation &&
        other.path == path &&
        other.fileUuid == fileUuid &&
        other.scope?.projectId == scope?.projectId &&
        other.scope?.conversationId == scope?.conversationId;
  }

  @override
  int get hashCode => Object.hash(
    kind,
    projectId,
    runId,
    fileId,
    displayName,
    identity,
    generation,
    path,
    fileUuid,
    scope?.projectId,
    scope?.conversationId,
  );
}

class RevisionSummary {
  const RevisionSummary({
    required this.revisionNumber,
    required this.fileSize,
    required this.createdAt,
    this.mimeType,
  });

  final int revisionNumber;
  final int fileSize;
  final DateTime createdAt;
  final String? mimeType;
}

enum RevisionCompareStatus {
  changed,
  unchanged,
  empty,
  unsupported,
  unavailable,
}

enum RevisionDiffOperation { context, insert, delete }

class RevisionDiffLine {
  const RevisionDiffLine({
    required this.operation,
    required this.text,
    required this.oldLineNumber,
    required this.newLineNumber,
  });

  final RevisionDiffOperation operation;
  final String text;
  final int oldLineNumber;
  final int newLineNumber;
}

class RevisionDiffHunk {
  const RevisionDiffHunk({
    required this.oldStart,
    required this.oldCount,
    required this.newStart,
    required this.newCount,
    required this.lines,
  });

  final int oldStart;
  final int oldCount;
  final int newStart;
  final int newCount;
  final List<RevisionDiffLine> lines;

  String get header => '@@ -$oldStart,$oldCount +$newStart,$newCount @@';
}

class RevisionCompareResult {
  const RevisionCompareResult({
    required this.status,
    required this.baseRevision,
    required this.targetRevision,
    required this.insertedLineCount,
    required this.deletedLineCount,
    required this.changedLineCount,
    required this.excerpts,
    this.format,
    this.approximate = false,
    this.hunks = const [],
  });

  const RevisionCompareResult.unavailable({
    required int baseRevision,
    required int targetRevision,
  }) : this(
         status: RevisionCompareStatus.unavailable,
         baseRevision: baseRevision,
         targetRevision: targetRevision,
         insertedLineCount: 0,
         deletedLineCount: 0,
         changedLineCount: 0,
         excerpts: const [],
       );

  const RevisionCompareResult.unsupported({
    required int baseRevision,
    required int targetRevision,
  }) : this(
         status: RevisionCompareStatus.unsupported,
         baseRevision: baseRevision,
         targetRevision: targetRevision,
         insertedLineCount: 0,
         deletedLineCount: 0,
         changedLineCount: 0,
         excerpts: const [],
       );

  final RevisionCompareStatus status;
  final int baseRevision;
  final int targetRevision;
  final int insertedLineCount;
  final int deletedLineCount;
  final int changedLineCount;
  final List<String> excerpts;
  final AgentDocumentFormat? format;
  final bool approximate;
  final List<RevisionDiffHunk> hunks;

  bool get changed => status == RevisionCompareStatus.changed;
}

class RevisionCompareController implements RevisionCompareActions {
  const RevisionCompareController({
    required ProjectRepository projectRepository,
    required AgentWorkspaceRepository workspaceRepository,
    required AgentDocumentService documentService,
    Future<WorkspaceFileStore> Function()? workspaceStore,
    bool Function(RevisionCompareTarget)? workspaceOwnerIsCurrent,
  }) : _projectRepository = projectRepository,
       _workspaceRepository = workspaceRepository,
       _documentService = documentService,
       _workspaceStore = workspaceStore,
       _workspaceOwnerIsCurrent = workspaceOwnerIsCurrent;

  static const int defaultMaxExcerpts = 12;
  static const int _maxExcerptChars = 180;
  static const int _alignedDiffLineLimit = 4000;
  static const int _hunkContextLines = 2;

  final ProjectRepository _projectRepository;
  final AgentWorkspaceRepository _workspaceRepository;
  final AgentDocumentService _documentService;
  final Future<WorkspaceFileStore> Function()? _workspaceStore;
  final bool Function(RevisionCompareTarget)? _workspaceOwnerIsCurrent;

  @override
  Future<List<RevisionSummary>> revisions(RevisionCompareTarget target) {
    return switch (target.kind) {
      RevisionCompareTargetKind.projectFile => _projectRevisions(target),
      RevisionCompareTargetKind.agentArtifact => _artifactRevisions(target),
      RevisionCompareTargetKind.workspace => _workspaceRevisions(target),
    };
  }

  @override
  Future<RevisionCompareResult> compare({
    required RevisionCompareTarget target,
    required int baseRevision,
    required int targetRevision,
    int maxExcerpts = defaultMaxExcerpts,
  }) {
    return switch (target.kind) {
      RevisionCompareTargetKind.projectFile => _compareProjectFile(
        target: target,
        baseRevision: baseRevision,
        targetRevision: targetRevision,
        maxExcerpts: maxExcerpts,
      ),
      RevisionCompareTargetKind.workspace => _compareWorkspace(
        target: target,
        baseRevision: baseRevision,
        targetRevision: targetRevision,
        maxExcerpts: maxExcerpts,
      ),
      RevisionCompareTargetKind.agentArtifact => _compareArtifact(
        target: target,
        baseRevision: baseRevision,
        targetRevision: targetRevision,
        maxExcerpts: maxExcerpts,
      ),
    };
  }

  Future<List<RevisionSummary>> _projectRevisions(
    RevisionCompareTarget target,
  ) async {
    final projectId = target.projectId;
    if (projectId == null) return const [];
    final revisions = await _projectRepository.getFileRevisions(
      projectId: projectId,
      fileId: target.fileId,
    );
    return [
      for (final revision in revisions)
        RevisionSummary(
          revisionNumber: revision.revisionNumber,
          fileSize: revision.fileSize,
          createdAt: revision.createdAt,
          mimeType: _safeMimeType(revision.mimeType),
        ),
    ];
  }

  Future<List<RevisionSummary>> _artifactRevisions(
    RevisionCompareTarget target,
  ) async {
    final runId = target.runId;
    if (runId == null) return const [];
    final revisions = await _workspaceRepository.getArtifactRevisions(
      runId: runId,
      fileId: target.fileId,
    );
    return [
      for (final revision in revisions)
        RevisionSummary(
          revisionNumber: revision.revisionNumber,
          fileSize: revision.fileSize,
          createdAt: revision.createdAt,
          mimeType: _safeMimeType(revision.mimeType),
        ),
    ];
  }

  Future<RevisionCompareResult> _compareProjectFile({
    required RevisionCompareTarget target,
    required int baseRevision,
    required int targetRevision,
    required int maxExcerpts,
  }) async {
    final projectId = target.projectId;
    if (projectId == null) {
      return RevisionCompareResult.unavailable(
        baseRevision: baseRevision,
        targetRevision: targetRevision,
      );
    }
    final file = await _projectRepository.getFile(
      projectId: projectId,
      fileId: target.fileId,
    );
    if (file == null) {
      return RevisionCompareResult.unavailable(
        baseRevision: baseRevision,
        targetRevision: targetRevision,
      );
    }
    final revisions = await _projectRepository.getFileRevisions(
      projectId: projectId,
      fileId: target.fileId,
    );
    final base = _findRevision(revisions, baseRevision);
    final targetRev = _findRevision(revisions, targetRevision);
    final oldBytes = await _projectRepository.readProjectFileRevisionBytes(
      projectId: projectId,
      fileId: target.fileId,
      revisionNumber: baseRevision,
    );
    final newBytes = await _projectRepository.readProjectFileRevisionBytes(
      projectId: projectId,
      fileId: target.fileId,
      revisionNumber: targetRevision,
    );
    if (base == null ||
        targetRev == null ||
        oldBytes == null ||
        newBytes == null) {
      return RevisionCompareResult.unavailable(
        baseRevision: baseRevision,
        targetRevision: targetRevision,
      );
    }
    return await _compareBytes(
      oldBytes: oldBytes,
      newBytes: newBytes,
      fileName: file.fileName,
      mimeType: targetRev.mimeType ?? base.mimeType ?? file.mimeType,
      baseRevision: baseRevision,
      targetRevision: targetRevision,
      maxExcerpts: maxExcerpts,
    );
  }

  Future<RevisionCompareResult> _compareArtifact({
    required RevisionCompareTarget target,
    required int baseRevision,
    required int targetRevision,
    required int maxExcerpts,
  }) async {
    final runId = target.runId;
    if (runId == null) {
      return RevisionCompareResult.unavailable(
        baseRevision: baseRevision,
        targetRevision: targetRevision,
      );
    }
    final file = await _workspaceRepository.getFile(
      runId: runId,
      fileId: target.fileId,
    );
    if (file == null) {
      return RevisionCompareResult.unavailable(
        baseRevision: baseRevision,
        targetRevision: targetRevision,
      );
    }
    final revisions = await _workspaceRepository.getArtifactRevisions(
      runId: runId,
      fileId: target.fileId,
    );
    final base = _findArtifactRevision(revisions, baseRevision);
    final targetRev = _findArtifactRevision(revisions, targetRevision);
    final oldBytes = await _workspaceRepository.readArtifactRevisionBytes(
      runId: runId,
      fileId: target.fileId,
      revisionNumber: baseRevision,
    );
    final newBytes = await _workspaceRepository.readArtifactRevisionBytes(
      runId: runId,
      fileId: target.fileId,
      revisionNumber: targetRevision,
    );
    if (base == null ||
        targetRev == null ||
        oldBytes == null ||
        newBytes == null) {
      return RevisionCompareResult.unavailable(
        baseRevision: baseRevision,
        targetRevision: targetRevision,
      );
    }
    return await _compareBytes(
      oldBytes: oldBytes,
      newBytes: newBytes,
      fileName: file.fileName,
      mimeType: targetRev.mimeType ?? base.mimeType ?? file.mimeType,
      baseRevision: baseRevision,
      targetRevision: targetRevision,
      maxExcerpts: maxExcerpts,
    );
  }

  Future<RevisionCompareResult> _compareBytes({
    required List<int> oldBytes,
    required List<int> newBytes,
    required String fileName,
    required String? mimeType,
    required int baseRevision,
    required int targetRevision,
    required int maxExcerpts,
  }) async {
    final format = _documentService.formatFor(
      fileName: fileName,
      mimeType: mimeType,
    );
    if (format == AgentDocumentFormat.pdf) {
      return RevisionCompareResult.unsupported(
        baseRevision: baseRevision,
        targetRevision: targetRevision,
      );
    }
    if (format != AgentDocumentFormat.unsupported) {
      final diff = await _documentService.compare(
        oldBytes: oldBytes,
        newBytes: newBytes,
        fileName: fileName,
        mimeType: mimeType,
        maxExcerpts: maxExcerpts,
      );
      return _fromDocumentDiff(
        diff,
        baseRevision: baseRevision,
        targetRevision: targetRevision,
      );
    }

    if (!_isLikelyText(fileName: fileName, mimeType: mimeType)) {
      return RevisionCompareResult.unsupported(
        baseRevision: baseRevision,
        targetRevision: targetRevision,
      );
    }

    try {
      final oldText = utf8.decode(oldBytes, allowMalformed: false);
      final newText = utf8.decode(newBytes, allowMalformed: false);
      return compareTextContent(
        oldText: oldText,
        newText: newText,
        baseRevision: baseRevision,
        targetRevision: targetRevision,
        maxExcerpts: maxExcerpts,
      );
    } on FormatException {
      return RevisionCompareResult.unsupported(
        baseRevision: baseRevision,
        targetRevision: targetRevision,
      );
    }
  }

  RevisionCompareResult _fromDocumentDiff(
    AgentDocumentCompareResult diff, {
    required int baseRevision,
    required int targetRevision,
  }) {
    final status = diff.oldCharCount == 0 && diff.newCharCount == 0
        ? RevisionCompareStatus.empty
        : diff.changed
        ? RevisionCompareStatus.changed
        : RevisionCompareStatus.unchanged;
    return RevisionCompareResult(
      status: status,
      baseRevision: baseRevision,
      targetRevision: targetRevision,
      insertedLineCount: diff.insertedLineCount,
      deletedLineCount: diff.deletedLineCount,
      changedLineCount: diff.changedLineCount,
      excerpts: diff.excerpts
          .map(_safeExcerpt)
          .where((line) => line.isNotEmpty)
          .toList(growable: false),
      format: diff.format,
    );
  }

  /// Sends only immutable inputs to the worker, never repository/graph state.
  Future<RevisionCompareResult> compareTextContent({
    required String oldText,
    required String newText,
    required int baseRevision,
    required int targetRevision,
    required int maxExcerpts,
  }) => compute(_compareTextContent, (
    oldText: oldText,
    newText: newText,
    baseRevision: baseRevision,
    targetRevision: targetRevision,
    maxExcerpts: maxExcerpts,
  ), debugLabel: 'revision_compare');
}

RevisionCompareResult _compareTextContent(
  ({
    String oldText,
    String newText,
    int baseRevision,
    int targetRevision,
    int maxExcerpts,
  })
  input,
) {
  final (:oldText, :newText, :baseRevision, :targetRevision, :maxExcerpts) =
      input;
  final oldLines = _normalizedLines(oldText);
  final newLines = _normalizedLines(newText);
  if (oldLines.isEmpty && newLines.isEmpty) {
    return RevisionCompareResult(
      status: RevisionCompareStatus.empty,
      baseRevision: baseRevision,
      targetRevision: targetRevision,
      insertedLineCount: 0,
      deletedLineCount: 0,
      changedLineCount: 0,
      excerpts: const [],
    );
  }
  if (oldLines.length + newLines.length >
      RevisionCompareController._alignedDiffLineLimit) {
    return _compareTextApproximately(
      oldText: oldText,
      newText: newText,
      oldLines: oldLines,
      newLines: newLines,
      baseRevision: baseRevision,
      targetRevision: targetRevision,
      maxExcerpts: maxExcerpts,
    );
  }

  final script = _lcsDiff(oldLines, newLines);
  final insertedCount = script
      .where((line) => line.operation == RevisionDiffOperation.insert)
      .length;
  final deletedCount = script
      .where((line) => line.operation == RevisionDiffOperation.delete)
      .length;
  final changedCount = _pairedReplacementCount(script);
  final hunks = _buildHunks(script);
  final excerptCandidates = <String>[
    for (final line in script)
      if (line.operation == RevisionDiffOperation.delete)
        '- ${line.text}'
      else if (line.operation == RevisionDiffOperation.insert)
        '+ ${line.text}',
  ];
  final excerpts = excerptCandidates
      .take(maxExcerpts.clamp(0, RevisionCompareController.defaultMaxExcerpts))
      .toList(growable: false);
  final changed = insertedCount > 0 || deletedCount > 0;
  return RevisionCompareResult(
    status: changed
        ? RevisionCompareStatus.changed
        : RevisionCompareStatus.unchanged,
    baseRevision: baseRevision,
    targetRevision: targetRevision,
    insertedLineCount: insertedCount,
    deletedLineCount: deletedCount,
    changedLineCount: changedCount,
    excerpts: excerpts,
    hunks: hunks,
  );
}

RevisionCompareResult _compareTextApproximately({
  required String oldText,
  required String newText,
  required List<String> oldLines,
  required List<String> newLines,
  required int baseRevision,
  required int targetRevision,
  required int maxExcerpts,
}) {
  final oldSet = oldLines.toSet();
  final newSet = newLines.toSet();
  final inserted = newLines.where((line) => !oldSet.contains(line)).toList();
  final deleted = oldLines.where((line) => !newSet.contains(line)).toList();
  final changed = oldText != newText;
  final half = (maxExcerpts ~/ 2)
      .clamp(0, RevisionCompareController.defaultMaxExcerpts)
      .toInt();
  final excerpts = <String>[
    for (final line in deleted.take(half)) '- ${_safeExcerpt(line)}',
    for (final line in inserted.take(half)) '+ ${_safeExcerpt(line)}',
  ].where((line) => line.trim().length > 1).toList(growable: false);
  return RevisionCompareResult(
    status: changed
        ? RevisionCompareStatus.changed
        : RevisionCompareStatus.unchanged,
    baseRevision: baseRevision,
    targetRevision: targetRevision,
    insertedLineCount: inserted.length,
    deletedLineCount: deleted.length,
    changedLineCount: inserted.length + deleted.length,
    excerpts: excerpts,
    approximate: true,
  );
}

List<RevisionDiffLine> _lcsDiff(List<String> oldLines, List<String> newLines) {
  final rows = oldLines.length + 1;
  final columns = newLines.length + 1;
  final lengths = List<List<int>>.generate(
    rows,
    (_) => List<int>.filled(columns, 0),
    growable: false,
  );
  for (var oldIndex = oldLines.length - 1; oldIndex >= 0; oldIndex--) {
    for (var newIndex = newLines.length - 1; newIndex >= 0; newIndex--) {
      lengths[oldIndex][newIndex] = oldLines[oldIndex] == newLines[newIndex]
          ? lengths[oldIndex + 1][newIndex + 1] + 1
          : lengths[oldIndex + 1][newIndex] >= lengths[oldIndex][newIndex + 1]
          ? lengths[oldIndex + 1][newIndex]
          : lengths[oldIndex][newIndex + 1];
    }
  }

  final result = <RevisionDiffLine>[];
  var oldIndex = 0;
  var newIndex = 0;
  while (oldIndex < oldLines.length || newIndex < newLines.length) {
    if (oldIndex < oldLines.length &&
        newIndex < newLines.length &&
        oldLines[oldIndex] == newLines[newIndex]) {
      result.add(
        RevisionDiffLine(
          operation: RevisionDiffOperation.context,
          text: _safeExcerpt(oldLines[oldIndex], preserveWhitespace: true),
          oldLineNumber: oldIndex + 1,
          newLineNumber: newIndex + 1,
        ),
      );
      oldIndex++;
      newIndex++;
    } else if (newIndex < newLines.length &&
        (oldIndex == oldLines.length ||
            lengths[oldIndex][newIndex + 1] >
                lengths[oldIndex + 1][newIndex])) {
      result.add(
        RevisionDiffLine(
          operation: RevisionDiffOperation.insert,
          text: _safeExcerpt(newLines[newIndex], preserveWhitespace: true),
          oldLineNumber: oldIndex + 1,
          newLineNumber: newIndex + 1,
        ),
      );
      newIndex++;
    } else {
      result.add(
        RevisionDiffLine(
          operation: RevisionDiffOperation.delete,
          text: _safeExcerpt(oldLines[oldIndex], preserveWhitespace: true),
          oldLineNumber: oldIndex + 1,
          newLineNumber: newIndex + 1,
        ),
      );
      oldIndex++;
    }
  }
  return result;
}

int _pairedReplacementCount(List<RevisionDiffLine> script) {
  var changed = 0;
  var index = 0;
  while (index < script.length) {
    if (script[index].operation == RevisionDiffOperation.context) {
      index++;
      continue;
    }
    var inserted = 0;
    var deleted = 0;
    while (index < script.length &&
        script[index].operation != RevisionDiffOperation.context) {
      if (script[index].operation == RevisionDiffOperation.insert) inserted++;
      if (script[index].operation == RevisionDiffOperation.delete) deleted++;
      index++;
    }
    changed += inserted < deleted ? inserted : deleted;
  }
  return changed;
}

List<RevisionDiffHunk> _buildHunks(List<RevisionDiffLine> script) {
  final changedIndexes = <int>[
    for (var index = 0; index < script.length; index++)
      if (script[index].operation != RevisionDiffOperation.context) index,
  ];
  if (changedIndexes.isEmpty) return const [];
  final ranges = <(int, int)>[];
  for (final changedIndex in changedIndexes) {
    final start = (changedIndex - RevisionCompareController._hunkContextLines)
        .clamp(0, script.length);
    final end = (changedIndex + RevisionCompareController._hunkContextLines + 1)
        .clamp(0, script.length);
    if (ranges.isNotEmpty && start <= ranges.last.$2) {
      ranges[ranges.length - 1] = (ranges.last.$1, end);
    } else {
      ranges.add((start, end));
    }
  }
  return [
    for (final range in ranges)
      _hunkFromLines(script.sublist(range.$1, range.$2)),
  ];
}

RevisionDiffHunk _hunkFromLines(List<RevisionDiffLine> lines) {
  final oldCount = lines
      .where((line) => line.operation != RevisionDiffOperation.insert)
      .length;
  final newCount = lines
      .where((line) => line.operation != RevisionDiffOperation.delete)
      .length;
  return RevisionDiffHunk(
    oldStart: lines.first.oldLineNumber,
    oldCount: oldCount,
    newStart: lines.first.newLineNumber,
    newCount: newCount,
    lines: List.unmodifiable(lines),
  );
}

ProjectFileRevision? _findRevision(
  List<ProjectFileRevision> revisions,
  int revisionNumber,
) {
  for (final revision in revisions) {
    if (revision.revisionNumber == revisionNumber) return revision;
  }
  return null;
}

AgentArtifactRevision? _findArtifactRevision(
  List<AgentArtifactRevision> revisions,
  int revisionNumber,
) {
  for (final revision in revisions) {
    if (revision.revisionNumber == revisionNumber) return revision;
  }
  return null;
}

List<String> _normalizedLines(String value) {
  final lines = value
      .replaceAll('\r\n', '\n')
      .replaceAll('\r', '\n')
      .split('\n');
  if (lines.isNotEmpty && lines.last.isEmpty) lines.removeLast();
  return lines;
}

bool _isLikelyText({required String fileName, required String? mimeType}) {
  final mime = mimeType?.trim().toLowerCase();
  if (mime != null) {
    if (mime.startsWith('text/')) return true;
    if (mime == 'application/json' ||
        mime.endsWith('+json') ||
        mime == 'application/xml' ||
        mime.endsWith('+xml') ||
        mime == 'application/x-yaml' ||
        mime == 'application/yaml' ||
        mime == 'application/toml' ||
        mime == 'application/sql') {
      return true;
    }
  }
  final ext = p.extension(fileName).replaceFirst('.', '').toLowerCase();
  return _textLikeExtensions.contains(ext);
}

String _safeExcerpt(String value, {bool preserveWhitespace = false}) {
  final redacted = value
      .replaceAll(_windowsPathPattern, '[local path]')
      .replaceAll(_uncPathPattern, '[local path]')
      .replaceAll(_unixHostPathPattern, '[local path]')
      .replaceAll(_openAiKeyPattern, '[secret redacted]');
  // Hunk lines represent source code; sanitizing must not erase its syntax.
  final collapsed = preserveWhitespace
      ? redacted
      : redacted
            .replaceAll(RegExp(r'[\r\n\t]+'), ' ')
            .replaceAll(RegExp(r'\s+'), ' ')
            .trim();
  if (collapsed.length <= RevisionCompareController._maxExcerptChars) {
    return collapsed;
  }
  return '${collapsed.substring(0, RevisionCompareController._maxExcerptChars - 3)}...';
}

String? _safeMimeType(String? value) {
  final trimmed = value?.trim().toLowerCase();
  if (trimmed == null || trimmed.isEmpty) return null;
  if (trimmed.contains(RegExp(r'[\r\n\t]'))) return null;
  return trimmed.length > 120 ? '${trimmed.substring(0, 117)}...' : trimmed;
}

const Set<String> _textLikeExtensions = {
  'txt',
  'md',
  'markdown',
  'json',
  'csv',
  'xml',
  'yaml',
  'yml',
  'toml',
  'ini',
  'cfg',
  'conf',
  'properties',
  'env',
  'sql',
  'graphql',
  'gql',
  'proto',
  'rdf',
  'rss',
  'ics',
  'html',
  'htm',
  'css',
  'js',
  'ts',
  'dart',
  'py',
  'log',
};

final RegExp _windowsPathPattern = RegExp(r'([A-Za-z]:\\[^\s<>"|]+)');
final RegExp _uncPathPattern = RegExp(r'(\\\\[^\s<>"|]+)');
final RegExp _unixHostPathPattern = RegExp(
  r'((?:/Users|/home|/var|/tmp)/[^\s<>"|]+)',
);
final RegExp _openAiKeyPattern = RegExp(r'\bsk-[A-Za-z0-9_-]{20,}\b');
