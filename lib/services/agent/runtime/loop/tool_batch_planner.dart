// SPDX-License-Identifier: MIT
import '../../../../features/workspace/domain/workspace_path.dart';
import '../contracts/tool_surface.dart';
import 'browser_progress_guard.dart';

/// A parsed tool call with the rules needed to plan its execution.
class ToolBatchCall {
  const ToolBatchCall({
    required this.spec,
    required this.arguments,
    required this.toolCallId,
    this.previewSafe = true,
  });
  final RuntimeToolSpec spec;
  final Map<String, Object?> arguments;
  final String toolCallId;
  final bool previewSafe;
}

/// Consecutive calls that run in order or with bounded parallel workers.
class ToolBatchSegment {
  const ToolBatchSegment(this.calls, {required this.parallel});
  final List<ToolBatchCall> calls;
  final bool parallel;
}

/// Keeps the model's order; an unknown path is a barrier, never a guess.
List<ToolBatchSegment> planToolBatchSegments(List<ToolBatchCall> calls) {
  final result = <ToolBatchSegment>[];
  var current = <ToolBatchCall>[];
  var reservations = <(WorkspacePath, bool)>[];

  void sequential(ToolBatchCall call) {
    if (result.isNotEmpty && !result.last.parallel) {
      result.last.calls.add(call);
    } else {
      result.add(ToolBatchSegment([call], parallel: false));
    }
  }

  void close() {
    if (current.length >= 2) {
      result.add(ToolBatchSegment(current, parallel: true));
    } else if (current.isNotEmpty) {
      sequential(current.single);
    }
    current = <ToolBatchCall>[];
    reservations = <(WorkspacePath, bool)>[];
  }

  for (final call in calls) {
    final kind = call.spec.parallelClass;
    final paths = _scopePaths(call);
    final pathScoped =
        kind == ToolParallelClass.pathScopedReader ||
        kind == ToolParallelClass.pathScopedWriter;
    if (isBrowserTool(call.spec.name) ||
        !call.previewSafe ||
        kind == ToolParallelClass.barrier ||
        (pathScoped && paths.isEmpty)) {
      close();
      sequential(call);
      continue;
    }
    final writer = kind == ToolParallelClass.pathScopedWriter;
    if (paths.any(
      (path) => reservations.any(
        (existing) =>
            (writer || existing.$2) &&
            (path.isWithin(existing.$1) || existing.$1.isWithin(path)),
      ),
    )) {
      close();
    }
    current.add(call);
    reservations.addAll(paths.map((path) => (path, writer)));
  }
  close();
  return result;
}

List<WorkspacePath> _scopePaths(ToolBatchCall call) {
  final name = call.spec.name;
  if (call.spec.parallelClass != ToolParallelClass.pathScopedReader &&
      call.spec.parallelClass != ToolParallelClass.pathScopedWriter) {
    return const [];
  }
  final args = call.arguments;
  if (name == 'patch' && args['mode'] == 'patch') {
    final body = args['patch'] ?? args['content'];
    if (body is! String) return const [];
    final paths = <WorkspacePath>[];
    for (final match in RegExp(
      r'^\*\*\* (?:Update|Add|Delete|Move to) File: (.+)$',
      multiLine: true,
    ).allMatches(body)) {
      final path = WorkspacePath.tryParse(match.group(1)!);
      if (path == null) return const [];
      paths.add(path);
    }
    return paths;
  }
  final raw = args['path'];
  if (raw is String && raw.trim().isNotEmpty) {
    final path = WorkspacePath.tryParse(raw);
    return path == null ? const [] : [path];
  }
  return name == 'search_files'
      ? [const WorkspacePath.root(WorkspaceMount.chat)]
      : const [];
}
