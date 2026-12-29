// SPDX-License-Identifier: MIT
import 'dart:collection';
import 'dart:typed_data';

import '../../../core/errors/exceptions.dart';
import 'workspace_path.dart';

enum WorkspaceEntryKind { file, directory }

class WorkspaceEntry {
  const WorkspaceEntry({
    required this.fileUuid,
    required this.path,
    required this.kind,
    this.mimeType,
    required this.sizeBytes,
    required this.revision,
    this.contentHash,
    required this.updatedAt,
    this.lastWriter,
  });
  final String fileUuid;
  final WorkspacePath path;
  final WorkspaceEntryKind kind;
  final String? mimeType;
  final int sizeBytes;
  final int revision;
  final String? contentHash;
  final DateTime updatedAt;
  final WorkspaceActor? lastWriter;
}

/// Equality of visible file identity, content revision, and listing metadata.
/// Device-local sync acknowledgements are deliberately absent from the stamp.
bool sameWorkspaceEntries(List<WorkspaceEntry> a, List<WorkspaceEntry> b) {
  if (a.length != b.length) return false;
  for (var index = 0; index < a.length; index++) {
    final left = a[index];
    final right = b[index];
    if (left.fileUuid != right.fileUuid ||
        left.path != right.path ||
        left.kind != right.kind ||
        left.revision != right.revision ||
        left.contentHash != right.contentHash ||
        left.sizeBytes != right.sizeBytes ||
        left.mimeType != right.mimeType ||
        left.updatedAt != right.updatedAt ||
        left.lastWriter != right.lastWriter) {
      return false;
    }
  }
  return true;
}

class WorkspaceTextPage {
  const WorkspaceTextPage({
    required this.entry,
    required this.text,
    required this.startLine,
    required this.endLine,
    required this.totalLines,
    required this.truncated,
    this.extractionNote,
  });
  final WorkspaceEntry entry;
  final String text;
  final int startLine;
  final int endLine;
  final int totalLines;
  final bool truncated;
  final String? extractionNote;
}

/// Stable keyset position in a folder's directories-first, case-insensitive order.
final class WorkspaceFolderCursor {
  const WorkspaceFolderCursor({
    required this.directory,
    required this.name,
    required this.path,
  });
  final bool directory;
  final String name;
  final String path;
}

/// One bounded folder query, including whether another page exists.
final class WorkspaceFolderPage {
  const WorkspaceFolderPage({required this.entries, this.next});
  final List<WorkspaceEntry> entries;
  final WorkspaceFolderCursor? next;
}

/// Preserve the browser's Dart Unicode case-folding and deterministic ties.
int compareWorkspaceFolderEntries(WorkspaceEntry a, WorkspaceEntry b) {
  if (a.kind != b.kind) return a.kind == WorkspaceEntryKind.directory ? -1 : 1;
  final folded = a.path.name.toLowerCase().compareTo(b.path.name.toLowerCase());
  return folded != 0 ? folded : a.path.relative.compareTo(b.path.relative);
}

/// SQLite NOCASE folds ASCII only. For Unicode folders, select the next page
/// from bounded binary-keyset chunks, retaining at most limit+1 candidates.
/// No schema/connection collation change or unbounded metadata list is needed.
Future<WorkspaceFolderPage> selectUnicodeWorkspaceFolderPage({
  required WorkspaceFolderCursor? after,
  required int limit,
  required Future<List<WorkspaceEntry>> Function(String? afterPath) readChunk,
}) async {
  final candidates = SplayTreeSet<WorkspaceEntry>(
    compareWorkspaceFolderEntries,
  );
  String? scanned;
  while (true) {
    final chunk = await readChunk(scanned);
    for (final entry in chunk) {
      if (after != null) {
        final kind = entry.kind == WorkspaceEntryKind.directory ? 0 : 1;
        final cursorKind = after.directory ? 0 : 1;
        final folded = entry.path.name.toLowerCase().compareTo(
          after.name.toLowerCase(),
        );
        if (kind < cursorKind ||
            kind == cursorKind &&
                (folded < 0 ||
                    folded == 0 &&
                        entry.path.relative.compareTo(after.path) <= 0)) {
          continue;
        }
      }
      candidates.add(entry);
      if (candidates.length > limit + 1) candidates.remove(candidates.last);
    }
    if (chunk.length < 500) break;
    scanned = chunk.last.path.relative;
  }
  final entries = candidates.take(limit).toList();
  final last = entries.lastOrNull;
  return WorkspaceFolderPage(
    entries: entries,
    next: candidates.length > limit && last != null
        ? WorkspaceFolderCursor(
            directory: last.kind == WorkspaceEntryKind.directory,
            name: last.path.name,
            path: last.path.relative,
          )
        : null,
  );
}

/// Optional bounded browsing API; runtime/tool listing limits stay unchanged.
abstract interface class WorkspaceFolderPaging {
  Future<WorkspaceFolderPage> listFolderPage(
    WorkspaceScopeBinding scope,
    WorkspacePath dir, {
    WorkspaceFolderCursor? after,
    int limit = 500,
  });

  /// Invalidates on scoped metadata changes even beyond the first page.
  Stream<void> watchFolderChanges(
    WorkspaceScopeBinding scope,
    WorkspacePath dir,
  );
}

/// Optional turn-owned paging cache. The store alone chooses the source text.
abstract interface class WorkspaceTextPageCache {
  Future<WorkspaceTextPage> read({
    required WorkspaceEntry entry,
    required int offset,
    required int limit,
    required Future<({String text, String? note})> Function() load,
    required void Function() checkCurrent,
  });
}

/// Stores that can reuse a selected revision without repeating source selection.
abstract interface class WorkspaceCachedTextReader {
  Future<WorkspaceTextPage> readText(
    WorkspaceScopeBinding scope,
    WorkspacePath path, {
    int offset = 1,
    int limit = 500,
    Future<void>? cancellationSignal,
    void Function()? checkCurrent,
    WorkspaceTextPageCache? cache,
  });
}

class WorkspaceSearchQuery {
  const WorkspaceSearchQuery({
    required this.root,
    this.pattern,
    this.fileGlob,
    this.target = WorkspaceSearchTarget.content,
    this.limit = 50,
    this.offset = 0,
    this.contextLines = 0,
    this.caseSensitive = false,
  });
  final WorkspacePath root;
  final String? pattern;
  final String? fileGlob;
  final WorkspaceSearchTarget target;
  final int limit;
  final int offset;
  final int contextLines;
  final bool caseSensitive;
}

enum WorkspaceSearchTarget { content, files }

class WorkspaceSearchHit {
  const WorkspaceSearchHit({
    required this.path,
    this.line,
    this.preview,
    this.previewTruncated = false,
  });
  final WorkspacePath path;
  final int? line;
  final String? preview;
  final bool previewTruncated;
}

/// Bounded search results from one captured file/revision cohort.
/// [truncated] means the caller must narrow the query before claiming a total.
class WorkspaceSearchScan {
  const WorkspaceSearchScan({required this.hits, required this.truncated});
  final List<WorkspaceSearchHit> hits;
  final bool truncated;
}

/// Search consumers that group hits can scan once instead of replaying pages.
abstract interface class WorkspaceSearchScanner {
  Future<WorkspaceSearchScan> scan(
    WorkspaceScopeBinding scope,
    WorkspaceSearchQuery query, {
    int maxHits = 5001,
    void Function()? checkCurrent,
  });
}

/// Scoped immutable metadata for consumers that depend on descendant content.
abstract interface class WorkspaceFileSnapshots {
  Stream<List<WorkspaceEntry>> watchFiles(
    WorkspaceScopeBinding scope,
    WorkspacePath root, {
    int limit = 5001,
  });
}

/// Cryptographic authentication and legacy physical verification are distinct.
enum WorkspaceSnapshotSource {
  privateAuthenticated,
  physicalVerified,

  /// An owned legacy descriptor observed without a stored content checksum.
  /// Its digest describes the returned bytes, not authenticated provenance.
  legacyObserved,
}

/// One immutable selected revision, returned after the actual input closes.
/// Ordinary returned bytes are not a new file permission or a live lease.
final class WorkspaceByteSnapshot {
  WorkspaceByteSnapshot({
    required this.entry,
    required this.headRevision,
    required this.source,
    required Uint8List bytes,
    this.observedByteSha256,
  }) : bytes = Uint8List.fromList(bytes).asUnmodifiableView();
  final WorkspaceEntry entry;
  final int headRevision;
  final WorkspaceSnapshotSource source;

  /// Observed legacy bytes only; never substitutes for [entry.contentHash].
  final String? observedByteSha256;
  final Uint8List bytes;
}

/// Text provenance is independent of the authority used to read source bytes.
enum WorkspaceTextDerivation { actualBytes, legacyStoredPreview }

/// A bounded authored preview whose relationship to source bytes is unproved.
/// It never stands in for authenticated extraction or historical content.
final class WorkspaceStoredPreview {
  const WorkspaceStoredPreview(this.text);
  final String text;
  WorkspaceTextDerivation get derivation =>
      WorkspaceTextDerivation.legacyStoredPreview;
}

/// One extraction, with paging that never reopens a mutable workspace head.
final class WorkspaceTextRevision {
  WorkspaceTextRevision({
    required this.entry,
    required this.headRevision,
    required this.source,
    required this.text,
    this.extractionNote,
    this.observedByteSha256,
    this.storedPreview,
    this.extractionFailureCode,
  }) : totalLines = _countLines(text) {
    if (source == WorkspaceSnapshotSource.privateAuthenticated &&
        storedPreview != null) {
      throw ArgumentError('Private snapshots cannot carry a stored preview.');
    }
  }
  final WorkspaceEntry entry;
  final int headRevision;
  final WorkspaceSnapshotSource source;
  final String text;
  final String? extractionNote;

  /// The text above comes only from this revision's actual selected bytes.
  WorkspaceTextDerivation get derivation => WorkspaceTextDerivation.actualBytes;

  /// Separate, explicitly unproved data from the exact current legacy row.
  final WorkspaceStoredPreview? storedPreview;

  /// Actual byte extraction refused; a separate preview is not its success.
  final String? extractionFailureCode;
  bool get extractionAvailable => extractionFailureCode == null;

  /// Carries observation provenance through extraction without granting I/O.
  final String? observedByteSha256;
  final int totalLines;

  static int _countLines(String text) {
    var count = 1;
    var offset = 0;
    while (true) {
      final end = text.indexOf('\n', offset);
      if (end < 0) {
        return count;
      }
      count++;
      offset = end + 1;
    }
  }

  /// Selects at most 2000 lines from the already captured revision.
  WorkspaceTextPage page({
    int offset = 1,
    int limit = 500,
    void Function()? checkCurrent,
  }) {
    checkCurrent?.call();
    if (offset < 1 || limit < 1 || limit > 2000) {
      throw const WorkspaceException(AppErrorCode.workspacePathInvalid);
    }
    final selected = <String>[];
    var position = 0;
    var line = 1;
    while (line <= totalLines && selected.length < limit) {
      final end = text.indexOf('\n', position);
      if (line >= offset) {
        selected.add(text.substring(position, end < 0 ? text.length : end));
      }
      if (end < 0) {
        break;
      }
      position = end + 1;
      line++;
    }
    final endLine = selected.isEmpty
        ? offset - 1
        : offset + selected.length - 1;
    checkCurrent?.call();
    return WorkspaceTextPage(
      entry: entry,
      text: selected.join('\n'),
      startLine: offset,
      endLine: endLine,
      totalLines: totalLines,
      truncated: endLine < totalLines,
      extractionNote: extractionNote,
    );
  }
}

/// Captures scoped current or explicit historical content and metadata once.
/// Expected UUID/revision restrict admission; a caller guard can only deny it.
abstract interface class WorkspaceSnapshotReader {
  Future<WorkspaceByteSnapshot> readByteSnapshot(
    WorkspaceScopeBinding scope,
    WorkspacePath path, {
    int maxBytes = 25 * 1024 * 1024,
    String? expectedFileUuid,
    int? expectedRevision,
    int? historicalRevision,
    void Function()? checkCurrent,
  });
  Future<WorkspaceTextRevision> readTextSnapshot(
    WorkspaceScopeBinding scope,
    WorkspacePath path, {
    String? expectedFileUuid,
    int? expectedRevision,
    int? historicalRevision,
    void Function()? checkCurrent,
  });
}

/// Explicit shipped legacy decoding and separate unproved current previews.
/// Default snapshots remain strict and never hydrate plaintext cache data.
abstract interface class WorkspaceLegacyTextSnapshots {
  Future<WorkspaceTextRevision> readLegacyCompatibleTextSnapshot(
    WorkspaceScopeBinding scope,
    WorkspacePath path, {
    String? expectedFileUuid,
    int? expectedRevision,
    int? historicalRevision,
    void Function()? checkCurrent,
  });
}

/// Folder operations whose count and deletion cover every matching descendant.
abstract interface class WorkspaceTreeOperations {
  Future<int> countDescendants(WorkspaceScopeBinding scope, WorkspacePath root);
  Future<int> deleteDescendants(
    WorkspaceScopeBinding scope,
    WorkspacePath root, {
    required WorkspaceActor actor,
    int? expectedCount,
  });
}

class WorkspaceRevision {
  const WorkspaceRevision({
    required this.revision,
    required this.sizeBytes,
    this.contentHash,
    required this.createdAt,
    required this.actor,
    this.originRunId,
  });
  final int revision;
  final int sizeBytes;
  final String? contentHash;
  final DateTime createdAt;
  final WorkspaceActor actor;
  final int? originRunId;
}

class WorkspaceException with LoggableError implements Exception {
  const WorkspaceException(this.errorCode, {this.currentRevision});
  @override
  final String errorCode;
  final int? currentRevision;
}

/// Destination publication settled, but the selected source was not deleted.
/// Callers can disclose the retained copy without claiming the move completed.
class WorkspaceMoveIncomplete extends WorkspaceException {
  WorkspaceMoveIncomplete({required this.destination, required this.cause})
    : super(cause.errorCode, currentRevision: cause.currentRevision);
  final WorkspaceEntry destination;
  final WorkspaceException cause;
}

/// The file lifetime and revision a caller observed before an edit.
/// Checked against the current row inside the publication transaction.
class WorkspaceFileExpectation {
  const WorkspaceFileExpectation.any()
    : requiresAbsent = false,
      revision = null,
      fileUuid = null;
  const WorkspaceFileExpectation.absent()
    : requiresAbsent = true,
      revision = null,
      fileUuid = null;
  const WorkspaceFileExpectation.revision(int this.revision, {this.fileUuid})
    : requiresAbsent = false;

  final bool requiresAbsent;
  final int? revision;
  final String? fileUuid;

  /// Rejects changed content, a newly created file, or a replaced lifetime.
  void check({required String? currentUuid, required int? currentRevision}) {
    if ((requiresAbsent && currentUuid != null) ||
        (revision != null && revision != currentRevision) ||
        (fileUuid != null && fileUuid != currentUuid)) {
      throw WorkspaceException(
        AppErrorCode.workspaceRevisionConflict,
        currentRevision: currentRevision,
      );
    }
  }
}

/// A turn/deadline guard carried through native staging and SQL publication.
/// Unknown implementations cannot silently downgrade to an unguarded write.
abstract interface class WorkspaceGuardedFileWriter {
  Future<WorkspaceEntry> writeTextGuarded(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
    String content, {
    required WorkspaceActor actor,
    required void Function() checkCurrent,
    int? originRunId,
    String? mimeType,
  });
}

/// The publication may have committed while the initiating authority retired.
/// The existing stage/cleanup owner must be settled before reporting this.
class WorkspaceGuardedPublicationUncertain implements Exception {
  const WorkspaceGuardedPublicationUncertain();
}

class WorkspaceGuardedWriteUnavailable implements Exception {
  const WorkspaceGuardedWriteUnavailable();
}

abstract interface class WorkspaceFileStore {
  Future<WorkspaceEntry?> stat(WorkspaceScopeBinding scope, WorkspacePath path);
  Future<List<WorkspaceEntry>> list(
    WorkspaceScopeBinding scope,
    WorkspacePath dir, {
    bool recursive = false,
    int limit = 500,
  });
  Future<WorkspaceTextPage> readText(
    WorkspaceScopeBinding scope,
    WorkspacePath path, {
    int offset = 1,
    int limit = 500,
    Future<void>? cancellationSignal,
    void Function()? checkCurrent,
  });
  Future<Uint8List> readBytes(
    WorkspaceScopeBinding scope,
    WorkspacePath path, {
    int maxBytes = 26214400,
  });
  Future<WorkspaceEntry> writeText(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
    String content, {
    required WorkspaceActor actor,
    WorkspaceFileExpectation expectation = const WorkspaceFileExpectation.any(),
    int? expectedRevision,
    int? originRunId,
    String? mimeType,
  });

  /// A trusted synchronous guard checks caller authority before publication.
  /// Journal-backed writes also check at final SQL admission; a thrown error
  /// rejects staged bytes and rolls back uncommitted metadata.
  Future<WorkspaceEntry> writeBytes(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
    Uint8List bytes, {
    required String mimeType,
    required WorkspaceActor actor,
    WorkspaceFileExpectation expectation = const WorkspaceFileExpectation.any(),
    int? expectedRevision,
    int? originRunId,
    void Function()? beforePublication,
  });
  Future<WorkspaceEntry> importFile(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
    String sourceAbsolutePath, {
    required String mimeType,
    required WorkspaceActor actor,
    WorkspaceImportMode mode = WorkspaceImportMode.copy,
    int? originRunId,
    bool uniquify = true,
  });
  Future<WorkspaceEntry> move(
    WorkspaceScopeBinding scope,
    WorkspacePath from,
    WorkspacePath to, {
    required WorkspaceActor actor,
  });
  Future<WorkspaceEntry> copy(
    WorkspaceScopeBinding scope,
    WorkspacePath from,
    WorkspacePath to, {
    required WorkspaceActor actor,
  });
  Future<bool> delete(
    WorkspaceScopeBinding scope,
    WorkspacePath path, {
    required WorkspaceActor actor,
    WorkspaceFileExpectation expectation = const WorkspaceFileExpectation.any(),
  });
  Future<List<WorkspaceRevision>> revisions(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
  );
  Future<Uint8List> readRevision(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
    int revision,
  );
  Future<List<WorkspaceSearchHit>> search(
    WorkspaceScopeBinding scope,
    WorkspaceSearchQuery query,
  );
  Stream<List<WorkspaceEntry>> watch(
    WorkspaceScopeBinding scope,
    WorkspacePath dir,
  );
  Future<String?> localPathFor(WorkspaceScopeBinding scope, WorkspacePath path);
}

/// Application-owned absent-only source cache publication under a URL read.
/// The synchronous guard is checked inside the row transaction at its final
/// admission point. A committed effect retains its existing storage owner until
/// settlement even if the caller is stopped after that point.
abstract interface class WorkspaceOwnedCacheStore {
  Future<WorkspaceEntry> publishOwnedText(
    WorkspaceScopeBinding scope,
    String content, {
    required void Function() checkCurrent,
    required int originRunId,
  });

  Future<WorkspaceEntry> publishOwnedPdf(
    WorkspaceScopeBinding scope,
    Uint8List bytes, {
    required void Function() checkCurrent,
    required int originRunId,
  });
}

/// Migration-only publication with an acknowledgement in the same SQL commit.
/// The callback may mutate only the supplied owning database, never do I/O.
/// Unsupported storage backends must refuse before publishing any bytes.
abstract interface class WorkspaceMigrationPublisher {
  Future<WorkspaceEntry> writeMigrationText(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
    String content, {
    required Object database,
    required Future<void> Function() acknowledge,
    required WorkspaceFileExpectation expectation,
    String? mimeType,
  });
}
