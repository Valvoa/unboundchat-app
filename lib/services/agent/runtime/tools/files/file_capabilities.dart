// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';

import '../../../../logging/app_logger.dart';
import '../../../../logging/log_events.dart';
import '../../../../logging/log_fields.dart';

import 'package:crypto/crypto.dart';

import '../../../../../core/errors/exceptions.dart';
import '../../../../../features/agent/data/repositories/agent_run_repository.dart';
import '../../../../../features/agent/domain/agent_capability.dart';
import '../../../../../features/agent/domain/agent_external_action_draft.dart';
import '../../../../../features/agent/domain/agent_permission.dart';
import '../../../../../features/workspace/domain/workspace_file_store.dart';
import '../../../../../features/workspace/domain/workspace_path.dart';
import '../../contracts/run_context_registry.dart';
import '../../contracts/turn_types.dart';
import '../../../../../features/agent/domain/skills/skill_fuzzy_patch.dart';
import 'file_text_slice_cache.dart';

/// Kernel executors for the app-owned mounts. Model-visible names are bound by
/// the file adapter, so project operations retain project-vault permissions.
class WorkspaceFileCapability implements AgentCapabilityExecutor {
  WorkspaceFileCapability({
    required this.name,
    required this.store,
    required this.contexts,
    required this.runs,
  });

  final String name;
  final WorkspaceFileStore store;
  final RuntimeRunContextRegistry contexts;
  final AgentRunRepository runs;

  bool get _project => name.startsWith('v2_project_');
  bool get _read => name.endsWith('read_file');
  bool get _search => name.endsWith('search_files');
  bool get _patch => name.endsWith('patch');
  bool get _manage => name.endsWith('file_manage');
  static const _maxBinaryBytes = 8 * 1024 * 1024;
  // read_file shows these as extracted text; writing that text back would
  // replace the document's bytes with plain text under the same name.
  static bool _extractedDocument(WorkspacePath path) => const [
    '.pdf',
    '.docx',
    '.xlsx',
    '.pptx',
  ].any(path.name.toLowerCase().endsWith);
  static const _documentTextWriteRefused =
      'This file is a binary document. read_file showed text extracted for '
      'reading only, and that text cannot be written back. To edit it, '
      'replace its bytes with write_file content_base64 (for example bytes '
      'produced through execute_code).';
  // The deferred kernel creates an executor per call. Weak turn keys share
  // bounded text without retaining retired scopes or persisting file content.
  static final _textCaches = Expando<_TurnTextCache>();

  FileTextSliceCache _textCache(RuntimeTurnScope turn) {
    var owner = _textCaches[turn];
    if (owner == null || !identical(owner.store, store)) {
      owner = _TurnTextCache(store);
      _textCaches[turn] = owner;
    }
    return owner.cache;
  }

  @override
  AgentCapabilityDefinition get definition => definitionFor(name);

  /// Makes metadata available before the async workspace store opens.
  static AgentCapabilityDefinition definitionFor(String name) {
    final project = name.startsWith('v2_project_');
    final read = name.endsWith('read_file');
    final search = name.endsWith('search_files');
    final patch = name.endsWith('patch');
    return AgentCapabilityDefinition(
      name: name,
      description: 'Access a file in the app workspace.',
      parameters: const {
        'type': 'object',
        'properties': {
          'path': {'type': 'string'},
          'content': {'type': 'string'},
          'content_base64': {'type': 'string'},
          'mime_type': {'type': 'string'},
          'encoding': {'type': 'string'},
          'offset': {'type': 'integer'},
          'limit': {'type': 'integer'},
          'pattern': {'type': 'string'},
          'target': {'type': 'string'},
          'file_glob': {'type': 'string'},
          'context': {'type': 'integer'},
          'old_string': {'type': 'string'},
          'new_string': {'type': 'string'},
          'replace_all': {'type': 'boolean'},
          'mode': {'type': 'string'},
          'patch': {'type': 'string'},
          'action': {'type': 'string'},
          'destination': {'type': 'string'},
          'draft_id': {'type': 'string'},
          'confirmation_token': {'type': 'string'},
          'expected_revision': {'type': 'integer'},
          'expected_file_uuid': {'type': 'string'},
        },
      },
      requiredPermissionCategory: project
          ? (read || search
                ? AgentPermissionCategory.projectVaultRead
                : AgentPermissionCategory.projectVaultWrite)
          : (read || search
                ? AgentPermissionCategory.workspaceContentRead
                : AgentPermissionCategory.workspaceArtifactWrite),
      requiredPermissionCategories: patch
          ? [
              project
                  ? AgentPermissionCategory.projectVaultRead
                  : AgentPermissionCategory.workspaceContentRead,
              project
                  ? AgentPermissionCategory.projectVaultWrite
                  : AgentPermissionCategory.workspaceArtifactWrite,
            ]
          : null,
      purity: read || search
          ? AgentCapabilityPurity.pureRead
          : AgentCapabilityPurity.sideEffecting,
      costClass: AgentCapabilityCostClass.moderate,
    );
  }

  WorkspacePath _path(Object? raw) {
    if (raw is! String) {
      throw const WorkspaceException(AppErrorCode.workspacePathInvalid);
    }
    final parsed = WorkspacePath.tryParse(raw);
    if (parsed == null ||
        (parsed.mount == WorkspaceMount.project) != _project) {
      throw const WorkspaceException(AppErrorCode.workspacePathInvalid);
    }
    return parsed;
  }

  int _integer(Object? value, int fallback, int min, int max) {
    final number = value is num ? value.toInt() : int.tryParse('$value');
    return (number ?? fallback).clamp(min, max);
  }

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    final turn = contexts.lookup(call.run.id);
    if (turn == null) {
      return AgentCapabilityResult.failure(
        AppErrorCode.agentRuntimeContextMissing,
      );
    }
    try {
      call.throwIfCancelled();
      final args = call.arguments;
      final path = _path(args['path']);
      final scope = turn.workspace;
      if (!_read && !_search) _textCaches[turn]?.cache.clear();
      if (_read) {
        if (args['encoding'] == 'base64') {
          final before = await store.stat(scope, path);
          final bytes = await store.readBytes(
            scope,
            path,
            maxBytes: _maxBinaryBytes,
          );
          final entry = await store.stat(scope, path);
          if (before == null ||
              entry == null ||
              before.fileUuid != entry.fileUuid ||
              before.revision != entry.revision) {
            return AgentCapabilityResult.failure(
              'File changed during read; retry.',
            );
          }
          return AgentCapabilityResult.ok({
            'path': path.display,
            'content_base64': base64Encode(bytes),
            'encoding': 'base64',
            'bytes': bytes.length,
            'revision': entry.revision,
            'file_uuid': entry.fileUuid,
          });
        }
        WorkspaceTextPage page;
        try {
          page = await _readText(
            call,
            turn,
            path,
            offset: _integer(args['offset'], 1, 1, 1000000),
            limit: _integer(args['limit'], 2000, 1, 2000),
          );
        } on WorkspaceException catch (error) {
          if (error.errorCode == AppErrorCode.workspaceBinaryFile &&
              path.name.toLowerCase().endsWith('.pdf')) {
            return AgentCapabilityResult.ok({
              'type': 'binary_document',
              'path': path.display,
              'skill': 'pdf',
              'tool': 'execute_code',
              'hint': 'Use the pdf skill with execute_code to read this PDF.',
            });
          }
          rethrow;
        }
        final numbered = page.text
            .split('\n')
            .asMap()
            .entries
            .map((line) => '${page.startLine + line.key}|${line.value}')
            .join('\n');
        var content = numbered;
        var keptLines = page.text.isEmpty ? 0 : page.text.split('\n').length;
        var budgetTruncated = false;
        if (numbered.length > 100000) {
          final lines = numbered.split('\n');
          final kept = <String>[];
          var length = 0;
          for (final line in lines) {
            final addition = line.length + (kept.isEmpty ? 0 : 1);
            if (length + addition > 100000) break;
            kept.add(line);
            length += addition;
          }
          if (kept.isEmpty) kept.add(lines.first.substring(0, 100000));
          content = kept.join('\n');
          keptLines = kept.length;
          budgetTruncated = true;
        }
        final truncated = page.truncated || budgetTruncated;
        return AgentCapabilityResult.ok({
          'path': path.display,
          'content': content,
          'revision': page.entry.revision,
          'file_uuid': page.entry.fileUuid,
          'total_lines': page.totalLines,
          'truncated': truncated,
          if (truncated) 'next_offset': page.startLine + keptLines,
          if (budgetTruncated) 'truncated_by': 'bytes',
          if (budgetTruncated && numbered.split('\n').first.length > 100000)
            'truncated_lines': true,
          if (page.extractionNote != null) 'note': page.extractionNote,
        });
      }
      if (_search) {
        return _searchResult(scope, path, args);
      }
      if (_manage) {
        final action = args['action']?.toString();
        final destination = action == 'delete'
            ? null
            : _path(args['destination']);
        final gate = await _gate(
          call,
          turn.attended,
          [path, ?destination],
          jsonEncode({
            'action': action,
            'from': path.display,
            'to': destination?.display,
          }),
        );
        if (gate != null) return gate;
        if (action == 'move' || action == 'rename') {
          final moved = await store.move(
            scope,
            path,
            destination!,
            actor: WorkspaceActor.agent,
          );
          await _finishApproval(call, [path, destination]);
          return AgentCapabilityResult.ok({
            'path': moved.path.display,
            'revision': moved.revision,
          });
        }
        if (action == 'copy') {
          final copied = await store.copy(
            scope,
            path,
            destination!,
            actor: WorkspaceActor.agent,
          );
          await _finishApproval(call, [path, destination]);
          return AgentCapabilityResult.ok({
            'path': copied.path.display,
            'revision': copied.revision,
          });
        }
        if (action == 'delete') {
          final deleted = await store.delete(
            scope,
            path,
            actor: WorkspaceActor.agent,
          );
          await _finishApproval(call, [path]);
          return AgentCapabilityResult.ok({'deleted': deleted});
        }
        return AgentCapabilityResult.failure('Unknown file action.');
      }
      if (_patch) {
        if (_extractedDocument(path) &&
            (await store.stat(scope, path))?.kind == WorkspaceEntryKind.file) {
          return AgentCapabilityResult.failure(_documentTextWriteRefused);
        }
        final before = await store.readText(scope, path, limit: 2000);
        if (before.truncated) {
          return AgentCapabilityResult.failure(
            'File is too large to patch safely.',
          );
        }
        final oldText = before.text;
        String changed;
        if (args['mode'] == 'patch') {
          final patch = args['patch']?.toString();
          if (patch == null) {
            return AgentCapabilityResult.failure('patch content required');
          }
          changed = _applyV4a(path, oldText, patch);
        } else {
          final oldString = args['old_string']?.toString();
          final newString = args['new_string']?.toString();
          if (oldString == null || newString == null) {
            return AgentCapabilityResult.failure(
              'old_string and new_string required',
            );
          }
          final result = fuzzySkillPatch(
            oldText,
            oldString,
            newString,
            replaceAll: args['replace_all'] == true,
          );
          if (result.error != null) {
            return AgentCapabilityResult.failure(result.error!);
          }
          changed = result.content;
        }
        final gate = await _gate(call, turn.attended, [path], changed);
        if (gate != null) return gate;
        final written = await store.writeText(
          scope,
          path,
          changed,
          actor: WorkspaceActor.agent,
          expectation: WorkspaceFileExpectation.revision(
            before.entry.revision,
            fileUuid: before.entry.fileUuid,
          ),
          originRunId: call.run.id,
        );
        await _finishApproval(call, [path]);
        return AgentCapabilityResult.ok({
          'path': path.display,
          'revision': written.revision,
          'changed': changed != oldText,
        });
      }
      final rawContent = args['content'];
      final rawEncoded = args['content_base64'];
      if ((rawContent != null && rawContent is! String) ||
          (rawEncoded != null && rawEncoded is! String)) {
        return AgentCapabilityResult.failure(
          'content and content_base64 must be strings when supplied.',
        );
      }
      // Models sometimes fill the unused optional field with an empty string.
      // Preserve empty-file writes, but never choose between two real payloads.
      final content =
          rawContent is String &&
              !(rawContent.isEmpty &&
                  rawEncoded is String &&
                  rawEncoded.isNotEmpty)
          ? rawContent
          : null;
      final encoded =
          rawEncoded is String && !(rawEncoded.isEmpty && rawContent is String)
          ? rawEncoded
          : null;
      if ((content == null && encoded == null) ||
          (content != null && encoded != null)) {
        return AgentCapabilityResult.failure(
          'Provide exactly one payload: content for text or content_base64 '
          'for bytes. Omit the unused field or leave it empty.',
        );
      }
      Uint8List? binary;
      if (encoded is String) {
        if (encoded.length > ((_maxBinaryBytes + 2) ~/ 3) * 4) {
          return AgentCapabilityResult.failure('Binary file exceeds 8 MB.');
        }
        binary = base64Decode(encoded);
        if (binary.length > _maxBinaryBytes) {
          return AgentCapabilityResult.failure('Binary file exceeds 8 MB.');
        }
      }
      final existing = await store.stat(scope, path);
      if (content != null &&
          existing?.kind == WorkspaceEntryKind.file &&
          _extractedDocument(path)) {
        return AgentCapabilityResult.failure(_documentTextWriteRefused);
      }
      if (existing != null &&
          existing.kind == WorkspaceEntryKind.file &&
          (args['expected_revision'] != existing.revision ||
              args['expected_file_uuid'] != existing.fileUuid)) {
        _reportWorkspaceError(
          const WorkspaceException(AppErrorCode.workspaceRevisionConflict),
        );
        return AgentCapabilityResult.ok({
          'stale_write_blocked': true,
          'path': path.display,
          'current_revision': existing.revision,
          'error': 'Read every page of the current file before replacing it.',
        });
      }
      final gate = await _gate(call, turn.attended, [
        path,
      ], content is String ? content : encoded as String);
      if (gate != null) return gate;
      final expectedRevision = args['expected_revision'];
      final expectedUuid = args['expected_file_uuid'];
      final expectation = expectedRevision is int && expectedUuid is String
          ? WorkspaceFileExpectation.revision(
              expectedRevision,
              fileUuid: expectedUuid,
            )
          : const WorkspaceFileExpectation.absent();
      final requestedMimeType = args['mime_type'];
      final written = binary == null
          ? await store.writeText(
              scope,
              path,
              content as String,
              actor: WorkspaceActor.agent,
              expectation: expectation,
              originRunId: call.run.id,
            )
          : await store.writeBytes(
              scope,
              path,
              binary,
              mimeType:
                  requestedMimeType is String &&
                      requestedMimeType.length <= 128 &&
                      RegExp(
                        r'^[a-zA-Z0-9.+-]+/[a-zA-Z0-9.+-]+$',
                      ).hasMatch(requestedMimeType)
                  ? requestedMimeType
                  : 'application/octet-stream',
              actor: WorkspaceActor.agent,
              expectation: expectation,
              originRunId: call.run.id,
            );
      await _finishApproval(call, [path]);
      return AgentCapabilityResult.ok({
        'path': path.display,
        'file_id': written.fileUuid,
        'revision': written.revision,
        'bytes': binary?.length ?? utf8.encode(content as String).length,
      });
      // log-hygiene: ignore the tool result reports the workspace error to the model
    } on WorkspaceException catch (error) {
      _reportWorkspaceError(error);
      return AgentCapabilityResult(
        data: {
          'error_type': error.errorCode,
          if (error.currentRevision != null)
            'current_revision': error.currentRevision,
        },
        error: error.errorCode,
      );
      // log-hygiene: ignore the tool result reports the invalid patch to the model
    } on FormatException catch (error) {
      return AgentCapabilityResult.failure(error.message);
    }
  }

  void _reportWorkspaceError(WorkspaceException error) {
    AppLogger.instance.event(
      LogEvents.agentRuntimeObservationDegraded,
      fields: asyncFailureFields(
        error,
        source: 'file_capabilities',
        operation: name,
        category: 'agent',
      ),
    );
  }

  Future<WorkspaceTextPage> _readText(
    AgentCapabilityCall call,
    RuntimeTurnScope turn,
    WorkspacePath path, {
    required int offset,
    required int limit,
  }) async {
    void check() {
      call.throwIfCancelled();
      turn.token.throwIfCancelled();
      call.requireRequestCurrent?.call();
    }

    check();
    final reader = store;
    if (reader is WorkspaceCachedTextReader) {
      return (reader as WorkspaceCachedTextReader).readText(
        turn.workspace,
        path,
        offset: offset,
        limit: limit,
        cancellationSignal: call.cancellationSignal ?? turn.token.cancelled,
        checkCurrent: check,
        cache: _textCache(turn),
      );
    }
    return store.readText(
      turn.workspace,
      path,
      offset: offset,
      limit: limit,
      cancellationSignal: call.cancellationSignal ?? turn.token.cancelled,
      checkCurrent: check,
    );
  }

  Future<AgentCapabilityResult> _searchResult(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
    Map<String, dynamic> args,
  ) async {
    final pattern = args['pattern'];
    if (pattern is! String || pattern.isEmpty) {
      return AgentCapabilityResult.failure('pattern required');
    }
    final target = args['target'] == 'files'
        ? WorkspaceSearchTarget.files
        : WorkspaceSearchTarget.content;
    final mode = args['output_mode']?.toString() ?? 'content';
    final order = args['order']?.toString() ?? 'discovery';
    if (!const {'content', 'files_only', 'count'}.contains(mode) ||
        !const {'discovery', 'modified'}.contains(order)) {
      return AgentCapabilityResult.failure('Invalid search mode or order.');
    }
    final askedLimit = args['limit'] is num
        ? (args['limit'] as num).toInt()
        : int.tryParse('${args['limit']}');
    if (askedLimit != null && askedLimit > 500) {
      return AgentCapabilityResult.failure(
        'Search limit exceeds 500; use offset to request the next page.',
      );
    }
    final askedContext = args['context'] is num
        ? (args['context'] as num).toInt()
        : int.tryParse('${args['context']}');
    if (askedContext != null && askedContext > 20) {
      return AgentCapabilityResult.failure('Search context exceeds 20 lines.');
    }
    final limit = _integer(args['limit'], 50, 1, 500);
    final offset = _integer(args['offset'], 0, 0, 0x7fffffff);
    WorkspaceSearchQuery query(int count, int start) => WorkspaceSearchQuery(
      root: path,
      pattern: pattern,
      fileGlob: args['file_glob']?.toString(),
      target: target,
      limit: count,
      offset: start,
      contextLines: _integer(args['context'], 0, 0, 20),
    );

    if (mode == 'content' &&
        (target == WorkspaceSearchTarget.content || order == 'discovery')) {
      final found = await store.search(scope, query(limit + 1, offset));
      final more = found.length > limit;
      final hits = found.take(limit).toList();
      return AgentCapabilityResult.ok({
        'matches': hits
            .map(
              (hit) => {
                'path': hit.path.display,
                if (hit.line != null) 'line': hit.line,
                if (hit.preview != null) 'content': hit.preview,
              },
            )
            .toList(),
        if (target == WorkspaceSearchTarget.files)
          'files': hits.map((hit) => hit.path.display).toList(),
        'count': hits.length,
        'total_count': offset + found.length,
        'truncated': more,
        if (more) 'total_count_is_lower_bound': true,
        if (more) 'next_offset': offset + hits.length,
      });
    }

    // File order and grouped output need the complete bounded match set.
    // A lookahead result makes an incomplete count visible to the caller.
    final allHits = <WorkspaceSearchHit>[];
    while (allHits.length < 5001) {
      final size = (5001 - allHits.length).clamp(1, 501);
      final batch = await store.search(scope, query(size, allHits.length));
      allHits.addAll(batch);
      if (batch.length < size) break;
    }
    final scanTruncated = allHits.length > 5000;
    if (scanTruncated) allHits.removeLast();
    if (target == WorkspaceSearchTarget.files && order == 'modified') {
      final rootEntry = await store.stat(scope, path);
      final entries = rootEntry?.kind == WorkspaceEntryKind.file
          ? [rootEntry!]
          : await store.list(scope, path, recursive: true, limit: 5001);
      final updated = {
        for (final entry in entries) entry.path.display: entry.updatedAt,
      };
      allHits.sort((a, b) {
        final aTime = updated[a.path.display];
        final bTime = updated[b.path.display];
        final byTime = (bTime ?? DateTime.fromMillisecondsSinceEpoch(0))
            .compareTo(aTime ?? DateTime.fromMillisecondsSinceEpoch(0));
        return byTime != 0 ? byTime : a.path.display.compareTo(b.path.display);
      });
    }
    final paths = <String>[];
    final counts = <String, int>{};
    for (final hit in allHits) {
      final name = hit.path.display;
      if (!counts.containsKey(name)) paths.add(name);
      counts[name] = (counts[name] ?? 0) + 1;
    }
    if (scanTruncated && offset >= paths.length) {
      return AgentCapabilityResult.failure(
        'Grouped search reached the 5,000-match scan limit; narrow the pattern.',
      );
    }
    final selected = paths.skip(offset).take(limit).toList();
    final more = scanTruncated || offset + selected.length < paths.length;
    return AgentCapabilityResult.ok({
      if (mode == 'files_only' || target == WorkspaceSearchTarget.files)
        'files': selected,
      if (mode == 'count')
        'counts': {for (final name in selected) name: counts[name]},
      'count': selected.length,
      'total_count': paths.length,
      'truncated': more,
      if (scanTruncated) 'total_count_is_lower_bound': true,
      if (scanTruncated) 'limit_reason': '5000_match_scan_limit',
      if (offset + selected.length < paths.length)
        'next_offset': offset + selected.length,
    });
  }

  bool _protected(WorkspacePath path) => const {
    'SOUL.md',
    'AGENTS.md',
    'CLAUDE.md',
    '.cursorrules',
  }.contains(path.name);

  Future<AgentCapabilityResult?> _gate(
    AgentCapabilityCall call,
    bool attended,
    List<WorkspacePath> paths,
    String content,
  ) async {
    if (!paths.any(_protected)) {
      if (call.arguments['draft_id'] != null ||
          call.arguments['confirmation_token'] != null) {
        return AgentCapabilityResult.failure(
          'Instruction write approval does not match this path.',
        );
      }
      return null;
    }
    if (!attended) {
      return AgentCapabilityResult.failure(
        'Protected instruction writes need a live user.',
      );
    }
    const provider = 'workspace';
    final binding = agentExternalActionOperationBindingHash(
      provider: provider,
      actionType: AgentExternalActionType.instructionFileWrite,
      payload: {
        'paths': paths.map((path) => path.display).toList(),
        'sha256': sha256.convert(utf8.encode(content)).toString(),
      },
    );
    final draftId = call.arguments['draft_id']?.toString();
    final token = call.arguments['confirmation_token']?.toString();
    if (draftId != null && token != null) {
      final started = await runs.markExternalActionDraftExecuting(
        runId: call.run.id,
        draftId: draftId,
        confirmationToken: token,
        actionType: AgentExternalActionType.instructionFileWrite,
        provider: provider,
        requiredOperationBindingHash: binding,
      );
      if (!started.applied) {
        return AgentCapabilityResult.failure(
          'Instruction write approval is missing or stale.',
        );
      }
      return null;
    }
    final draft = await runs.createExternalActionDraft(
      runId: call.run.id,
      provider: provider,
      actionType: AgentExternalActionType.instructionFileWrite,
      targetSummary: paths.map((path) => path.display).join(', '),
      riskLevel: AgentExternalActionRiskLevel.critical,
      sanitizedPayloadSummary: 'Write an agent instruction file.',
      expiresAt: DateTime.now().toUtc().add(const Duration(minutes: 10)),
      operationBindingHash: binding,
    );
    return AgentCapabilityResult.ok({
      'status': 'pending_confirmation',
      'draft_id': draft.id,
      'confirmation_token': draft.confirmationToken,
      'action_type': draft.actionType.jsonName,
      'risk_level': draft.riskLevel.jsonName,
      'operation_binding_hash': binding,
    });
  }

  Future<void> _finishApproval(
    AgentCapabilityCall call,
    List<WorkspacePath?> paths,
  ) async {
    if (!paths.whereType<WorkspacePath>().any(_protected)) return;
    final draftId = call.arguments['draft_id']?.toString();
    final token = call.arguments['confirmation_token']?.toString();
    if (draftId == null || token == null) return;
    await runs.markExternalActionDraftExecuted(
      runId: call.run.id,
      draftId: draftId,
      confirmationToken: token,
      actionType: AgentExternalActionType.instructionFileWrite,
      provider: 'workspace',
    );
  }

  String _applyV4a(WorkspacePath path, String original, String patch) {
    // Reject every additional operation before computing a write. A single
    // update remains atomic against its expected revision.
    final normalized = patch.replaceAll('\r\n', '\n').trimRight();
    final lines = normalized.split('\n');
    if (lines.length < 4 ||
        lines.first != '*** Begin Patch' ||
        lines.last != '*** End Patch') {
      throw const FormatException('Invalid V4A patch.');
    }
    final operations = lines
        .where(
          (line) =>
              line.startsWith('*** Update File:') ||
              line.startsWith('*** Add File:') ||
              line.startsWith('*** Delete File:') ||
              line.startsWith('*** Move File:'),
        )
        .toList();
    if (operations.length != 1) {
      throw const FormatException(
        'Multi-file V4A patches are unsupported; split into one-file patches.',
      );
    }
    final header = lines[1];
    if (!header.startsWith('*** Update File:')) {
      throw const FormatException('Only V4A Update File is supported.');
    }
    if (header != '*** Update File: ${path.display}' &&
        header != '*** Update File: ${path.relative}') {
      throw const FormatException('V4A patch targets another file.');
    }
    final hunks = <List<(String, String)>>[];
    var current = <(String, String)>[];
    for (final line in lines.skip(2).take(lines.length - 3)) {
      if (line.startsWith('@@')) {
        if (current.isNotEmpty) hunks.add(current);
        current = <(String, String)>[];
        continue;
      }
      if (line == '*** End of File' || line == r'\ No newline at end of file') {
        continue;
      }
      if (line.isEmpty || !const {'-', '+', ' '}.contains(line[0])) {
        throw const FormatException('Invalid V4A patch line.');
      }
      current.add((line[0], line.substring(1)));
    }
    if (current.isNotEmpty) hunks.add(current);
    if (hunks.isEmpty) throw const FormatException('V4A update has no hunks.');
    var changed = original;
    for (final hunk in hunks) {
      final oldText = hunk
          .where((line) => line.$1 != '+')
          .map((line) => line.$2)
          .join('\n');
      final newText = hunk
          .where((line) => line.$1 != '-')
          .map((line) => line.$2)
          .join('\n');
      if (oldText == newText) continue;
      if (oldText.isEmpty) {
        throw const FormatException(
          'Addition-only V4A hunk needs context; add a context line.',
        );
      }
      final result = fuzzySkillPatch(changed, oldText, newText);
      if (result.error != null) throw FormatException(result.error!);
      changed = result.content;
    }
    return changed;
  }
}

class _TurnTextCache {
  _TurnTextCache(this.store);
  final WorkspaceFileStore store;
  final cache = FileTextSliceCache();
}
