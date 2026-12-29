// SPDX-License-Identifier: MIT
import 'dart:convert';

import '../../../../../features/workspace/domain/workspace_path.dart';
import '../../contracts/capability_gateway.dart';
import '../../contracts/repeated_result_stub.dart';
import '../../contracts/tool_surface.dart';
import 'file_read_consumption.dart';

/// Model-facing schema for moving, copying, and deleting workspace files.
const fileManageSchema = <String, Object?>{
  'type': 'function',
  'function': {
    'name': 'file_manage',
    'description': 'Move, rename, copy or delete an app workspace file.',
    'parameters': {
      'type': 'object',
      'properties': {
        'action': {
          'type': 'string',
          'enum': ['move', 'rename', 'copy', 'delete'],
        },
        'path': {'type': 'string'},
        'destination': {'type': 'string'},
      },
      'required': ['action', 'path'],
    },
  },
};

/// Selects the permission-scoped kernel for a workspace path.
String fileKernelName(String toolName, WorkspacePath path) =>
    path.mount == WorkspaceMount.project
    ? 'v2_project_$toolName'
    : 'v2_$toolName';

/// Publishes the Hermes file tool names to the runtime tool surface.
class FileToolFamily implements RuntimeToolFamily {
  FileToolFamily({this.pdfReadAvailable = false}) {
    final coordinator = FileReadConsumptionCoordinator();
    _adapters = {
      for (final name in names) name: FileToolAdapter(name, coordinator),
    };
  }
  final bool pdfReadAvailable;

  static const names = [
    'read_file',
    'write_file',
    'patch',
    'search_files',
    'file_manage',
  ];
  late final Map<String, ToolAdapter> _adapters;

  @override
  String get familyId => 'files';

  @override
  Map<String, ToolAdapter> get adapters => _adapters;

  @override
  Future<List<RuntimeToolSpec>> tools(
    ToolSurfaceRequest request,
    ToolSchemaCatalog schemas,
  ) async => [
    for (final name in names)
      RuntimeToolSpec(
        name: name,
        functionSchema: name == 'file_manage'
            ? fileManageSchema
            : _schema(name, schemas),
        binding: KernelAdapterBinding(name),
        parallelClass: switch (name) {
          'read_file' || 'search_files' => ToolParallelClass.pathScopedReader,
          'write_file' || 'patch' => ToolParallelClass.pathScopedWriter,
          _ => ToolParallelClass.barrier,
        },
        effectClass: name == 'read_file' || name == 'search_files'
            ? ToolEffectClass.readOnly
            : ToolEffectClass.localWrite,
        kernelNames: {'v2_$name', 'v2_project_$name'},
        familyId: familyId,
        resultSpillChars: 100000,
      ),
  ];
  Map<String, Object?> _schema(String name, ToolSchemaCatalog schemas) {
    final schema = schemas.functionSchema(name);
    final function = schema['function'];
    if (name != 'read_file' ||
        !pdfReadAvailable ||
        function is! Map<String, Object?>) {
      return schema;
    }
    return {
      ...schema,
      'function': {
        ...function,
        'description':
            '${function['description']} For local PDFs, prefer pdf_read for bounded numbered text-layer pages; use its source-fenced continuation for long pages.',
      },
    };
  }
}

/// Dispatches a model file call to the matching workspace capability.
class FileToolAdapter implements ToolAdapter {
  FileToolAdapter(this.adapterId, this._coordinator);
  final FileReadConsumptionCoordinator _coordinator;
  @override
  final String adapterId;

  WorkspacePath? _path(ToolInvocationContext ctx) {
    final raw =
        ctx.arguments['path'] ?? (adapterId == 'search_files' ? '/chat' : null);
    return raw is String ? WorkspacePath.tryParse(raw) : null;
  }

  String? _kernelName(ToolInvocationContext ctx) {
    final path = _path(ctx);
    if (path == null) return null;
    return fileKernelName(adapterId, path);
  }

  Map<String, Object?> _records(ToolInvocationContext ctx) {
    final raw = ctx.state.read('file_reads');
    return raw is Map
        ? raw.map((key, value) => MapEntry(key.toString(), value))
        : {};
  }

  Map? _baseline(ToolInvocationContext ctx, WorkspacePath path) {
    final record = _records(ctx)[path.display];
    // Legacy revision-only records cannot identify a replaced file lifetime.
    return record is Map &&
            record['baseline'] == true &&
            record['revision'] is int &&
            record['file_uuid'] is String
        ? record
        : null;
  }

  @override
  List<PlannedKernelInvocation>? preview(ToolInvocationContext ctx) {
    final name = _kernelName(ctx);
    if (name == null) return null;
    if (adapterId != 'read_file' && adapterId != 'search_files') return null;
    return [
      PlannedKernelInvocation(name, {
        ...ctx.arguments,
        'path': _path(ctx)!.display,
      }),
    ];
  }

  @override
  Future<ToolExecutionOutcome> execute(ToolInvocationContext ctx) async {
    final path = _path(ctx);
    final name = _kernelName(ctx);
    if (path == null || name == null) {
      return ToolExecutionOutcome.error(
        'Invalid workspace path.',
        code: 'workspace_path_invalid',
      );
    }
    if (adapterId == 'file_manage' && ctx.arguments['action'] != 'delete') {
      final destination = ctx.arguments['destination'];
      final parsed = destination is String
          ? WorkspacePath.tryParse(destination)
          : null;
      if (parsed == null || parsed.mount != path.mount) {
        return ToolExecutionOutcome.error(
          'File operations must stay within one workspace mount.',
          code: 'workspace_path_invalid',
        );
      }
    }
    final args = <String, Object?>{...ctx.arguments, 'path': path.display};
    if (adapterId == 'write_file') {
      // Only an actual consumed read or this adapter's own write can supply
      // the native optimistic-revision fence, never a caller hint.
      args.remove('expected_revision');
      args.remove('expected_file_uuid');
      final baseline = _baseline(ctx, path);
      if (baseline != null) {
        args['expected_revision'] = baseline['revision'];
        args['expected_file_uuid'] = baseline['file_uuid'];
      }
    }
    var result = await ctx.kernel.call(name, args);
    if (result.result.data['status'] == 'confirmed' &&
        result.result.data['draft_id'] is String &&
        result.result.data['confirmation_token'] is String) {
      result = await ctx.kernel.call(name, {
        ...args,
        'draft_id': result.result.data['draft_id'],
        'confirmation_token': result.result.data['confirmation_token'],
      });
    }
    return _outcome(ctx, path, result);
  }

  Future<ToolExecutionOutcome> _outcome(
    ToolInvocationContext ctx,
    WorkspacePath path,
    KernelInvocationResult result,
  ) async {
    if (adapterId != 'read_file') {
      if (!result.result.hasError) {
        await _remember(ctx, path, result.result.data);
      }
      return ToolExecutionOutcome.fromKernel(result);
    }
    var consumed = false;
    Map<String, Object?>? delivered(String content) {
      if (consumed) throw StateError('file_result_already_consumed');
      consumed = true;
      if (result.result.hasError) return null;
      // The guardrail replaced an identical repeated page with its stub; the
      // earlier result already recorded this read. Anything else that is not
      // the page still fails coverage below.
      if (isRepeatedResultStub(content)) return null;
      final decoded = jsonDecode(content);
      if (decoded is! Map<String, dynamic> ||
          decoded['error'] != null ||
          decoded['path'] != path.display ||
          decoded['revision'] != result.result.data['revision']) {
        return null;
      }
      final original = result.result.data;
      if (ctx.arguments['encoding'] == 'base64') {
        if (decoded['content_base64'] is! String ||
            decoded['content_base64'] != original['content_base64']) {
          return null;
        }
      } else {
        if (decoded['total_lines'] != original['total_lines'] ||
            original['truncated_lines'] == true ||
            decoded['truncated_lines'] == true ||
            decoded['content'] is! String ||
            !(original['content'] as String? ?? '').startsWith(
              decoded['content'] as String,
            )) {
          return null;
        }
        final text = decoded['content'] as String;
        if (text.isNotEmpty &&
            text != original['content'] &&
            !(original['content'] as String).startsWith('$text\n')) {
          return null;
        }
      }
      // Projection may omit metadata, but authority always uses the native
      // identity belonging to the exact result whose content was consumed.
      return {...decoded, 'file_uuid': original['file_uuid']};
    }

    return ToolExecutionOutcome.fromKernel(
      result,
      onResultConsumed: (content) async {
        final data = delivered(content);
        if (data != null) await _remember(ctx, path, data);
      },
      stageResultPersistence: (content, prior) => _coordinator.mutate(() async {
        final data = delivered(content);
        final raw = prior['file_reads'];
        final staged = raw is Map ? raw.cast<String, Object?>() : null;
        final records = data == null
            ? null
            : _updatedRecords(ctx, path, data, initialRecords: staged);
        final updates = Map<String, Object?>.from(prior);
        if (records != null) updates['file_reads'] = records;
        return updates;
      }),
      onResultPersisted: (content, commit) => _coordinator.mutate(() async {
        final data = delivered(content);
        final records = data == null ? null : _updatedRecords(ctx, path, data);
        final updates = <String, Object?>{};
        if (records != null) updates['file_reads'] = records;
        await commit(updates);
      }),
    );
  }

  Future<void> _remember(
    ToolInvocationContext ctx,
    WorkspacePath path,
    Map<String, Object?> data,
  ) => _coordinator.mutate(() async {
    final records = _updatedRecords(ctx, path, data);
    if (records != null) await ctx.state.write('file_reads', records);
  });

  Map<String, Object?>? _updatedRecords(
    ToolInvocationContext ctx,
    WorkspacePath path,
    Map<String, Object?> data, {
    Map<String, Object?>? initialRecords,
  }) {
    if (data['error'] != null || data['stale_write_blocked'] == true) {
      return null;
    }
    final revision = data['revision'];
    if (revision is! int) return null;
    final records = Map<String, Object?>.from(initialRecords ?? _records(ctx));
    if (adapterId == 'patch' || adapterId == 'file_manage') {
      records.remove(path.display);
      return records;
    }
    final uuid = data['file_uuid'] ?? data['file_id'];
    if (uuid is! String) return null;
    if (adapterId == 'read_file') {
      if (ctx.arguments['encoding'] == 'base64') {
        records[path.display] = {
          'file_uuid': uuid,
          'revision': revision,
          'baseline': true,
        };
      } else {
        final offset = ctx.arguments['offset'] is num
            ? (ctx.arguments['offset'] as num).toInt()
            : 1;
        final total = data['total_lines'];
        final content = data['content'] as String? ?? '';
        final lines = content.isEmpty ? <String>[] : content.split('\n');
        for (var i = 0; i < lines.length; i++) {
          if (!lines[i].startsWith('${offset + i}|')) return null;
        }
        final previous = records[path.display];
        final currentRevision =
            previous is Map &&
            previous['revision'] == revision &&
            previous['file_uuid'] == uuid;
        final priorEnd = currentRevision ? previous['end'] as int? ?? 0 : 0;
        if (lines.isEmpty && total != 0) return null;
        if (offset != 1 && offset != priorEnd + 1) return null;
        final end = offset + lines.length - 1;
        records[path.display] = {
          'file_uuid': uuid,
          'revision': revision,
          'end': currentRevision ? (end > priorEnd ? end : priorEnd) : end,
          'baseline':
              (currentRevision && previous['baseline'] == true) ||
              (total is int && end >= total),
        };
      }
    } else if (adapterId == 'write_file') {
      records[path.display] = {
        'file_uuid': uuid,
        'revision': revision,
        'baseline': true,
      };
    } else {
      return null;
    }
    return records;
  }

  @override
  Future<ToolExecutionOutcome> completeAfterRestart(
    ToolInvocationContext ctx, {
    required int pausedInvocationIndex,
    required KernelInvocationResult pausedResult,
    required List<Map<String, Object?>> earlierInvocationResults,
  }) async {
    final path = _path(ctx);
    if (path == null) {
      return ToolExecutionOutcome.error(
        'Invalid workspace path.',
        code: 'workspace_path_invalid',
      );
    }
    return _outcome(ctx, path, pausedResult);
  }
}
