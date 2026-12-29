// SPDX-License-Identifier: MIT
import '../../../../core/errors/exceptions.dart';
import '../../../../features/workspace/domain/workspace_file_store.dart';
import '../../../../features/workspace/domain/workspace_path.dart';

/// One immutable selection, with any old authored preview explicitly separate.
/// Preview selection does not change the snapshot's byte provenance or text.
final class RuntimeWorkspaceText {
  /// Selects one derivation without changing the original byte authority.
  RuntimeWorkspaceText(this.snapshot) {
    final preview = snapshot.storedPreview;
    if (preview != null &&
        snapshot.source != WorkspaceSnapshotSource.privateAuthenticated) {
      text = preview.text;
      derivation = WorkspaceTextDerivation.legacyStoredPreview;
    } else {
      if (!snapshot.extractionAvailable) {
        throw WorkspaceException(snapshot.extractionFailureCode!);
      }
      text = snapshot.text;
      derivation = WorkspaceTextDerivation.actualBytes;
    }
    var count = 1;
    for (var i = 0; i < text.length; i++) {
      if (text.codeUnitAt(i) == 10) {
        count++;
      }
    }
    totalLines = count;
  }

  /// Original immutable selection; choosing a preview never relabels it.
  final WorkspaceTextRevision snapshot;

  /// Actual extracted text, or the explicitly selected legacy authored preview.
  late final String text;

  /// Distinguishes actual extraction from the unproved legacy preview.
  late final WorkspaceTextDerivation derivation;

  /// Line count of the same selected text, including blank and trailing lines.
  late final int totalLines;

  /// Pure pages never exceed the existing 2,000-line workspace page limit.
  String prefix(int maximumLines) {
    if (maximumLines < 1) throw ArgumentError.value(maximumLines);
    final parts = <String>[];
    var cursor = 0;
    var remaining = maximumLines;
    var complete = false;
    while (remaining > 0 && !complete) {
      final limit = remaining < 2000 ? remaining : 2000;
      final pageStart = cursor;
      var pageEnd = cursor;
      for (var line = 0; line < limit; line++) {
        final end = text.indexOf('\n', cursor);
        pageEnd = end < 0 ? text.length : end;
        remaining--;
        if (end < 0) {
          complete = true;
          break;
        }
        cursor = end + 1;
      }
      parts.add(text.substring(pageStart, pageEnd));
    }
    return parts.join('\n');
  }
}

/// Selects actual immutable bytes once. The optional guard can only deny.
/// Shipped current legacy previews require the explicit compatible capability.
Future<RuntimeWorkspaceText> readRuntimeWorkspaceText(
  WorkspaceFileStore files,
  WorkspaceScopeBinding scope,
  WorkspacePath path, {
  String? expectedFileUuid,
  int? expectedRevision,
  void Function()? checkCurrent,
}) async {
  checkCurrent?.call();
  final WorkspaceTextRevision snapshot;
  if (files case final WorkspaceLegacyTextSnapshots reader) {
    snapshot = await reader.readLegacyCompatibleTextSnapshot(
      scope,
      path,
      expectedFileUuid: expectedFileUuid,
      expectedRevision: expectedRevision,
      checkCurrent: checkCurrent,
    );
  } else if (files case final WorkspaceSnapshotReader reader) {
    snapshot = await reader.readTextSnapshot(
      scope,
      path,
      expectedFileUuid: expectedFileUuid,
      expectedRevision: expectedRevision,
      checkCurrent: checkCurrent,
    );
  } else {
    throw const WorkspaceException(AppErrorCode.workspaceMountUnavailable);
  }
  checkCurrent?.call();
  return RuntimeWorkspaceText(snapshot);
}

/// Reads at most 10,000 lines from one immutable prompt context selection.
Future<String> readRuntimeContextFile(
  WorkspaceFileStore files,
  WorkspaceScopeBinding scope,
  WorkspacePath path, {
  void Function()? checkCurrent,
}) async => (await readRuntimeWorkspaceText(
  files,
  scope,
  path,
  checkCurrent: checkCurrent,
)).prefix(10000);
