// SPDX-License-Identifier: MIT
part of 'drift_workspace_file_store.dart';

const _workspaceSearchPreviewChars = 8192;
const _workspaceSearchTotalPreviewChars = 1024 * 1024;

// Matching has no native effects. The parent owns its deadline and joins the
// worker's exit after killing it, including a match that never yields.
void _workspaceRegexWorker((SendPort, RegExp, String, int) request) {
  final (reply, pattern, text, maxMatches) = request;
  final matches = <int>[];
  var number = 0;
  for (final line in WorkspaceTextSnapshot(text).lines) {
    number++;
    if (pattern.hasMatch(line)) {
      matches.add(number);
      if (matches.length >= maxMatches) break;
    }
  }
  reply.send(matches);
}

Future<List<int>?> _workspaceRegexMatches(
  RegExp pattern,
  String text, {
  required int maxMatches,
}) async {
  final reply = ReceivePort();
  final exit = ReceivePort();
  final stopped = Completer<void>();
  final exitSubscription = exit.listen((_) => stopped.complete());
  Isolate? worker;
  try {
    worker = await Isolate.spawn(
      _workspaceRegexWorker,
      (reply.sendPort, pattern, text, maxMatches),
      onExit: exit.sendPort,
      onError: reply.sendPort,
      errorsAreFatal: true,
    );
    return await boundedOr<List<int>?>(
      reply.first.then((message) {
        if (message is List<int>) return message;
        // Do not copy worker error text: regex/input content is private.
        throw const WorkspaceException(AppErrorCode.boundedOperationFailed);
      }),
      fallback: null,
      within: const Duration(seconds: 2),
      onFailure: LogEvents.agentRuntimeWorkspaceBrowseDegraded,
      fields: {'operation': LogValue.token('workspace_regex')},
    );
  } finally {
    worker?.kill(priority: Isolate.immediate);
    if (worker != null) await stopped.future;
    await exitSubscription.cancel();
    reply.close();
    exit.close();
  }
}

final class _WorkspacePendingHit {
  _WorkspacePendingHit(this.line, this.remaining);
  final int line;
  int remaining;
  final buffer = StringBuffer();
  bool truncated = false;

  void append(String line) {
    final separator = buffer.isEmpty ? '' : '\n';
    final remaining = _workspaceSearchPreviewChars - buffer.length;
    if (separator.length + line.length > remaining) truncated = true;
    if (remaining <= 0) return;
    final value = '$separator$line';
    buffer.write(
      value.length <= remaining ? value : value.substring(0, remaining),
    );
  }
}

extension _WorkspaceSearch on DriftWorkspaceFileStore {
  Future<List<WorkspaceSearchHit>> _search(
    WorkspaceScopeBinding scope,
    WorkspaceSearchQuery query,
  ) async {
    if (query.limit < 1 || query.limit > 501 || query.offset < 0) {
      throw const WorkspaceException(AppErrorCode.workspacePathInvalid);
    }
    if (query.offset + query.limit > 5001) {
      throw const WorkspaceException(AppErrorCode.workspaceTooLarge);
    }
    final result = await _scan(
      scope,
      query,
      maxHits: query.offset + query.limit,
    );
    if (result.truncated && result.hits.length < query.offset + query.limit) {
      throw const WorkspaceException(AppErrorCode.workspaceTooLarge);
    }
    return result.hits.skip(query.offset).take(query.limit).toList();
  }

  Future<WorkspaceSearchScan> _scan(
    WorkspaceScopeBinding scope,
    WorkspaceSearchQuery query, {
    required int maxHits,
    void Function()? checkCurrent,
  }) => storage.runAdmitted(() async {
    _scopeId(scope, query.root);
    if (maxHits < 1 ||
        maxHits > 5001 ||
        query.contextLines < 0 ||
        query.contextLines > 20) {
      throw const WorkspaceException(AppErrorCode.workspacePathInvalid);
    }
    void current() {
      storage.checkReadCurrent();
      checkCurrent?.call();
    }

    current();
    final root = await stat(scope, query.root);
    current();
    final files = root?.kind == WorkspaceEntryKind.file
        ? [root!]
        : await list(scope, query.root, recursive: true, limit: 5001);
    current();
    if (files.length > 5000) {
      throw const WorkspaceException(AppErrorCode.workspaceTooLarge);
    }
    final glob = query.fileGlob == null
        ? null
        : _searchGlob(query.fileGlob!, query.caseSensitive);
    final namePattern = query.pattern == null
        ? null
        : _searchGlob(query.pattern!, query.caseSensitive);
    final pattern =
        query.target == WorkspaceSearchTarget.content && query.pattern != null
        ? RegExp(query.pattern!, caseSensitive: query.caseSensitive)
        : null;
    final hits = <WorkspaceSearchHit>[];
    var previewChars = 0;
    var truncated = false;
    void finish(WorkspaceEntry file, _WorkspacePendingHit pending) {
      if (hits.length >= maxHits) {
        truncated = true;
        return;
      }
      final preview = pending.buffer.toString();
      final available = _workspaceSearchTotalPreviewChars - previewChars;
      final selected = preview.length <= available
          ? preview
          : preview.substring(0, available);
      previewChars += selected.length;
      hits.add(
        WorkspaceSearchHit(
          path: file.path,
          line: pending.line,
          preview: selected,
          previewTruncated:
              pending.truncated || selected.length != preview.length,
        ),
      );
      if (selected.length != preview.length) truncated = true;
    }

    for (final file in files) {
      current();
      if (file.kind != WorkspaceEntryKind.file) continue;
      if (glob != null) {
        final matched = await _workspaceRegexMatches(
          glob,
          file.path.name,
          maxMatches: 1,
        );
        current();
        if (matched == null) {
          truncated = true;
          break;
        }
        if (matched.isEmpty) continue;
      }
      if (query.target == WorkspaceSearchTarget.files) {
        final matched = namePattern == null
            ? const [1]
            : await _workspaceRegexMatches(
                namePattern,
                '${file.path.name}\n${file.path.relative}',
                maxMatches: 1,
              );
        current();
        if (matched == null) {
          truncated = true;
          break;
        }
        if (matched.isNotEmpty) {
          if (hits.length == maxHits) {
            truncated = true;
            break;
          }
          hits.add(WorkspaceSearchHit(path: file.path));
        }
        continue;
      }
      if (pattern == null) continue;
      WorkspaceTextSnapshot snapshot;
      final legacy = await _isLegacy(file.path);
      WorkspaceFile? captured;
      ProjectFile? old;
      current();
      try {
        if (legacy) {
          old = await legacyProjects.find(
            scope.projectId!,
            file.path,
            includeCachedText: true,
          );
          if (old == null ||
              old.currentRevision != file.revision ||
              legacyProjects.entry(old).fileUuid != file.fileUuid) {
            throw const WorkspaceException(
              AppErrorCode.workspaceRevisionConflict,
            );
          }
          current();
          snapshot = await _reader.load(
            file,
            await legacyProjects.repository.validatedProjectFilePath(
              old.filePath,
            ),
            cachedText: old.extractedText,
            checkCurrent: current,
          );
        } else {
          captured = await _find(scope, file.path);
          if (captured == null ||
              captured.fileUuid != file.fileUuid ||
              captured.currentRevision != file.revision ||
              captured.contentHash != file.contentHash) {
            throw const WorkspaceException(
              AppErrorCode.workspaceRevisionConflict,
            );
          }
          if (PrivateFileLocator.parseIfPrivate(captured.storagePath) != null) {
            final selected = await readTextSnapshot(
              scope,
              file.path,
              expectedFileUuid: file.fileUuid,
              expectedRevision: file.revision,
              checkCurrent: current,
            );
            snapshot = WorkspaceTextSnapshot(
              selected.text,
              extractionNote: selected.extractionNote,
            );
          } else {
            final cached = await _find(
              scope,
              file.path,
              includeCachedText: true,
            );
            current();
            if (cached == null ||
                cached.fileUuid != captured.fileUuid ||
                cached.currentRevision != captured.currentRevision ||
                cached.storagePath != captured.storagePath ||
                cached.contentHash != captured.contentHash) {
              throw const WorkspaceException(
                AppErrorCode.workspaceRevisionConflict,
              );
            }
            final path = await _physicalPath(
              captured.storagePath,
              oldProject: captured.legacyProjectFileId != null,
              oldRun: captured.legacyAgentWorkspaceFileId != null,
            );
            current();
            snapshot = await _reader.load(
              file,
              path,
              cachedText: cached.extractedText,
              checkCurrent: current,
            );
          }
        }
      } on WorkspaceException catch (error) {
        if (error.errorCode == AppErrorCode.workspaceBinaryFile) continue;
        rethrow;
      }
      current();
      // Bytes came from an immutable locator; refuse a moved/replaced head.
      if (legacy) {
        final after = await legacyProjects.find(scope.projectId!, file.path);
        if (after == null ||
            after.id != old!.id ||
            after.currentRevision != old.currentRevision ||
            after.filePath != old.filePath) {
          throw const WorkspaceException(
            AppErrorCode.workspaceRevisionConflict,
          );
        }
      } else {
        final after = await _find(scope, file.path);
        if (after == null ||
            after.fileUuid != captured!.fileUuid ||
            after.currentRevision != captured.currentRevision ||
            after.storagePath != captured.storagePath ||
            after.contentHash != captured.contentHash) {
          throw const WorkspaceException(
            AppErrorCode.workspaceRevisionConflict,
          );
        }
      }
      current();
      final matched = await _workspaceRegexMatches(
        pattern,
        snapshot.text,
        maxMatches: maxHits - hits.length + 1,
      );
      current();
      if (matched == null) {
        truncated = true;
        break;
      }
      final matchingLines = matched.toSet();
      final before = <String>[];
      final pending = <_WorkspacePendingHit>[];
      var lineNumber = 0;
      for (final line in snapshot.lines) {
        lineNumber++;
        if (lineNumber % 512 == 0) {
          await Future<void>.delayed(Duration.zero);
          current();
        }
        for (final hit in pending) {
          hit.append(line);
          hit.remaining--;
        }
        while (pending.isNotEmpty && pending.first.remaining <= 0) {
          finish(file, pending.removeAt(0));
        }
        if (truncated) break;
        if (matchingLines.contains(lineNumber)) {
          // Do not retain more previews after the bounded match cohort is full.
          if (hits.length + pending.length >= maxHits) {
            truncated = true;
            break;
          }
          final hit = _WorkspacePendingHit(lineNumber, query.contextLines);
          for (final preceding in before) {
            hit.append(preceding);
          }
          hit.append(line);
          if (query.contextLines == 0) {
            finish(file, hit);
          } else {
            pending.add(hit);
          }
        }
        if (query.contextLines > 0) {
          before.add(
            line.length <= _workspaceSearchPreviewChars
                ? line
                : line.substring(0, _workspaceSearchPreviewChars),
          );
          if (before.length > query.contextLines) before.removeAt(0);
        }
      }
      // Remaining matches still get the available trailing context at EOF.
      for (final hit in pending) {
        if (truncated) hit.truncated = true;
        finish(file, hit);
      }
      if (truncated) break;
    }
    current();
    return WorkspaceSearchScan(
      hits: List.unmodifiable(hits),
      truncated: truncated,
    );
  });

  RegExp _searchGlob(String raw, bool caseSensitive) {
    final escaped = RegExp.escape(
      raw,
    ).replaceAll(r'\*', '.*').replaceAll(r'\?', '.');
    return RegExp('^$escaped\$', caseSensitive: caseSensitive);
  }
}
