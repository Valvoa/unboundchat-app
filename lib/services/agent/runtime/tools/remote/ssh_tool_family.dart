// SPDX-License-Identifier: MIT
import 'dart:convert';

import '../../../../../core/async/bounded.dart';
import '../../../../../features/agent/domain/runtime/session_message.dart';
import '../../../../../features/workspace/domain/workspace_file_store.dart';
import '../../../../../features/workspace/domain/workspace_path.dart';
import '../../../../../services/logging/log_events.dart';
import '../../contracts/capability_gateway.dart';
import '../../contracts/tool_surface.dart';
import '../files/run_workspace_bridge.dart';

/// Exposes a granted computer through Hermes terminal and process names.
class SshToolFamily implements RuntimeToolFamily {
  SshToolFamily({required this.files, required this.bridge});

  final WorkspaceFileStore Function() files;
  final RunWorkspaceBridge bridge;

  @override
  String get familyId => 'remote_ssh';

  @override
  Map<String, ToolAdapter> get adapters => {
    'process': SshToolAdapter(files: files, bridge: bridge),
  };

  @override
  Future<List<RuntimeToolSpec>> tools(
    ToolSurfaceRequest request,
    ToolSchemaCatalog schemas,
  ) async {
    if (request.grantedSshTargets.isEmpty) return const [];
    final targets = request.grantedSshTargets;
    final active =
        targets.any((target) => target.id == request.activeSshTargetId)
        ? request.activeSshTargetId!
        : targets.last.id;
    final description = targets
        .map((target) => '${target.label} (${target.id})')
        .join(', ');
    Map<String, Object?> schema(String name) {
      final source = schemas.functionSchema(name);
      final function = Map<String, Object?>.from(source['function']! as Map);
      final parameters = Map<String, Object?>.from(
        function['parameters']! as Map,
      );
      final properties = Map<String, Object?>.from(
        parameters['properties']! as Map,
      );
      properties['target'] = {
        'type': 'string',
        'enum': targets.map((target) => target.id).toList(),
        'default': active,
        'description':
            'Granted computers: $description. Defaults to the active computer.',
      };
      if (name == 'process') {
        function['description'] =
            '${function['description']} open: start an interactive SSH shell; '
            'write: send text; submit: send text followed by Enter; close: '
            'close that shell. Detached jobs cannot accept input.';
        final action = Map<String, Object?>.from(properties['action']! as Map);
        action['enum'] = [
          'list',
          'poll',
          'log',
          'wait',
          'kill',
          'open',
          'write',
          'submit',
          'close',
        ];
        properties['action'] = action;
        properties['input'] = {
          'type': 'string',
          'description': 'Text to send to an interactive shell.',
        };
      }
      parameters['properties'] = properties;
      function['parameters'] = parameters;
      return {'type': 'function', 'function': function};
    }

    return [
      for (final name in ['terminal', 'process', 'ssh_download', 'ssh_upload'])
        RuntimeToolSpec(
          name: name,
          functionSchema: name == 'terminal' || name == 'process'
              ? schema(name)
              : _transferSchema(name, targets, active),
          binding: const KernelAdapterBinding('process'),
          parallelClass: ToolParallelClass.barrier,
          effectClass: switch (name) {
            'ssh_download' => ToolEffectClass.localWrite,
            _ => ToolEffectClass.external,
          },
          kernelNames: switch (name) {
            'terminal' => const {'agent_ssh_exec', 'agent_ssh_job_start'},
            'process' => const {
              'agent_ssh_job_status',
              'agent_ssh_job_stop',
              'agent_ssh_shell_open',
              'agent_ssh_shell_write',
              'agent_ssh_shell_read',
              'agent_ssh_shell_close',
            },
            'ssh_download' => const {'agent_ssh_sftp_download'},
            _ => const {'agent_ssh_sftp_upload'},
          },
          familyId: familyId,
        ),
    ];
  }
}

Map<String, Object?> _transferSchema(
  String name,
  List<SshTargetSummary> targets,
  String active,
) => {
  'type': 'function',
  'function': {
    'name': name,
    'description': name == 'ssh_download'
        ? 'Download a file from a granted computer into /chat.'
        : 'Upload an existing /chat file to a granted computer.',
    'parameters': {
      'type': 'object',
      'properties': {
        'path': {
          'type': 'string',
          'description': 'Remote path on the computer.',
        },
        if (name == 'ssh_upload')
          'source': {
            'type': 'string',
            'description': 'Source file path under /chat.',
          },
        'target': {
          'type': 'string',
          'enum': targets.map((target) => target.id).toList(),
          'default': active,
        },
      },
      'required': name == 'ssh_upload' ? ['path', 'source'] : ['path'],
    },
  },
};

/// Keeps SSH target authority and job handles on the existing kernel path.
class SshToolAdapter implements ToolAdapter {
  const SshToolAdapter({required this.files, required this.bridge});

  final WorkspaceFileStore Function() files;
  final RunWorkspaceBridge bridge;

  @override
  String get adapterId => 'process';

  String? _target(ToolInvocationContext ctx) {
    final spec = ctx.turn.surface.resolve(ctx.toolName);
    final function = spec?.functionSchema['function'];
    final params = function is Map ? function['parameters'] : null;
    final props = params is Map ? params['properties'] : null;
    final target = props is Map ? props['target'] : null;
    final choices = target is Map ? target['enum'] : null;
    final allowed = choices is List
        ? choices.whereType<String>().toList()
        : <String>[];
    final selected =
        ctx.arguments['target'] ?? (target is Map ? target['default'] : null);
    return selected is String && allowed.contains(selected) ? selected : null;
  }

  Map<String, Object?> _jobs(ToolInvocationContext ctx) {
    final raw = ctx.state.read('jobs');
    if (raw is! Map) return {};
    final cutoff = DateTime.now().toUtc().subtract(const Duration(days: 7));
    return {
      for (final entry in raw.entries)
        if (entry.value is Map &&
            DateTime.tryParse(
                  (entry.value as Map)['startedAt']?.toString() ?? '',
                )?.isAfter(cutoff) ==
                true)
          entry.key.toString(): entry.value,
    };
  }

  @override
  List<PlannedKernelInvocation>? preview(ToolInvocationContext ctx) {
    final target = _target(ctx);
    if (target == null) return null;
    final args = ctx.arguments;
    switch (ctx.toolName) {
      case 'terminal':
        final command = args['command'];
        if (command is! String || command.isEmpty) return null;
        return [
          PlannedKernelInvocation(
            args['background'] == true
                ? 'agent_ssh_job_start'
                : 'agent_ssh_exec',
            {
              'target_id': target,
              'command': command,
              if (args['workdir'] is String) 'cwd': args['workdir'],
              if (args['background'] != true)
                'timeout_seconds': args['timeout'] ?? 90,
            },
          ),
        ];
      case 'ssh_download':
        return [
          PlannedKernelInvocation('agent_ssh_sftp_download', {
            'target_id': target,
            'path': args['path'],
          }),
        ];
      case 'process':
        if (args['action'] == 'open') {
          return [
            PlannedKernelInvocation('agent_ssh_shell_open', {
              'target_id': target,
            }),
          ];
        }
        final job = _jobs(ctx)[args['session_id']];
        if (job is! Map || job['targetId'] != target) return null;
        final id = job['jobId'];
        return switch (args['action']) {
          'kill' => [
            PlannedKernelInvocation('agent_ssh_job_stop', {
              'target_id': target,
              'job_id': id,
            }),
          ],
          'poll' || 'log' || 'wait' => [
            PlannedKernelInvocation(
              job['kind'] == 'shell'
                  ? 'agent_ssh_shell_read'
                  : 'agent_ssh_job_status',
              job['kind'] == 'shell'
                  ? {'session_id': id}
                  : {
                      'target_id': target,
                      'job_id': id,
                      if (args['offset'] is int) 'offset': args['offset'],
                      // `limit` is the page size in bytes; jobStatus
                      // accepts 1..65536 and defaults to 4096 without it.
                      if (args['limit'] case final int limit)
                        'tail_bytes': limit.clamp(1, 65536),
                    },
            ),
          ],
          'write' || 'submit' when job['kind'] == 'shell' => [
            PlannedKernelInvocation('agent_ssh_shell_write', {
              'target_id': target,
              'session_id': id,
              'input': args['action'] == 'submit'
                  ? '${args['input'] ?? ''}\n'
                  : args['input'],
            }),
          ],
          'close' when job['kind'] == 'shell' => [
            PlannedKernelInvocation('agent_ssh_shell_close', {
              'session_id': id,
            }),
          ],
          _ => null,
        };
    }
    return null;
  }

  @override
  Future<ToolExecutionOutcome> execute(ToolInvocationContext ctx) async {
    final target = _target(ctx);
    if (target == null) {
      return ToolExecutionOutcome.error(
        'Choose a granted computer.',
        code: 'ssh_target_invalid',
      );
    }
    if (ctx.toolName == 'process') return _process(ctx, target);
    if (ctx.toolName == 'ssh_upload') return _upload(ctx, target);
    final planned = preview(ctx);
    if (planned == null) {
      return ToolExecutionOutcome.error(
        'Invalid SSH arguments.',
        code: 'ssh_arguments_invalid',
      );
    }
    final invocation = planned.single;
    final result = await ctx.kernel.call(
      invocation.kernelName,
      invocation.arguments,
    );
    return _finish(ctx, target, result);
  }

  Future<ToolExecutionOutcome> _finish(
    ToolInvocationContext ctx,
    String target,
    KernelInvocationResult result,
  ) async {
    if (ctx.toolName == 'terminal' &&
        ctx.arguments['background'] == true &&
        !result.result.hasError) {
      final jobId = result.result.data['job_id'];
      if (jobId is String) {
        final jobs = _jobs(ctx);
        final sessionId =
            'ssh_${ctx.toolCallId.replaceAll(RegExp('[^a-zA-Z0-9_-]'), '_')}';
        jobs[sessionId] = {
          'targetId': target,
          'jobId': jobId,
          'command': ctx.arguments['command'],
          'kind': 'job',
          'pty': false,
          'startedAt': DateTime.now().toUtc().toIso8601String(),
        };
        await ctx.state.write('jobs', jobs);
        return ToolExecutionOutcome.fromKernel(
          result,
          mapData: (data) => {...data, 'session_id': sessionId},
        );
      }
    }
    if (ctx.toolName == 'process' && ctx.arguments['action'] == 'open') {
      final jobs = _jobs(ctx);
      final shellId = result.result.data['session_id'];
      if (!result.result.hasError && shellId is String) {
        jobs[shellId] = {
          'targetId': target,
          'jobId': shellId,
          'kind': 'shell',
          'pty': true,
          'startedAt': DateTime.now().toUtc().toIso8601String(),
        };
        await ctx.state.write('jobs', jobs);
      }
    }
    if (ctx.toolName == 'ssh_download' && !result.result.hasError) {
      final fileId = result.result.data['file_id'];
      if (fileId is int) {
        final entries = await bridge.importFromRun(
          run: ctx.turn.run,
          runFileIds: [fileId],
          scope: ctx.turn.workspace,
          targetDir: const WorkspacePath.root(WorkspaceMount.chat),
          actor: WorkspaceActor.agent,
        );
        if (entries.isNotEmpty) {
          return ToolExecutionOutcome.fromKernel(
            result,
            mapData: (data) => {...data, 'path': entries.single.path.display},
          );
        }
      }
    }
    return ToolExecutionOutcome.fromKernel(result);
  }

  Future<ToolExecutionOutcome> _upload(
    ToolInvocationContext ctx,
    String target,
  ) async {
    final source = ctx.arguments['source'];
    final path = source is String ? WorkspacePath.tryParse(source) : null;
    if (path == null || path.mount != WorkspaceMount.chat) {
      return ToolExecutionOutcome.error(
        'Source must be a /chat file.',
        code: 'ssh_source_invalid',
      );
    }
    final fileId = await bridge.exportToRun(
      run: ctx.turn.run,
      scope: ctx.turn.workspace,
      path: path,
    );
    final result = await ctx.kernel.call('agent_ssh_sftp_upload', {
      'target_id': target,
      'path': ctx.arguments['path'],
      'file_id': fileId,
    });
    return ToolExecutionOutcome.fromKernel(result);
  }

  Future<ToolExecutionOutcome> _process(
    ToolInvocationContext ctx,
    String target,
  ) async {
    final action = ctx.arguments['action'];
    final jobs = _jobs(ctx);
    if (action == 'list') {
      return ToolExecutionOutcome(
        content: jsonEncode({
          'sessions': [
            for (final entry in jobs.entries)
              if ((entry.value as Map?)?['targetId'] == target)
                {'session_id': entry.key, ...entry.value as Map},
          ],
        }),
        outcome: SessionToolOutcome.ok,
        effect: SessionEffect.none,
      );
    }
    if (action == 'open') {
      final result = await ctx.kernel.call('agent_ssh_shell_open', {
        'target_id': target,
      });
      return _finish(ctx, target, result);
    }
    final sessionId = ctx.arguments['session_id'];
    final job = jobs[sessionId];
    if (job is! Map || job['targetId'] != target) {
      return ToolExecutionOutcome.error(
        'Process not found for this computer.',
        code: 'ssh_process_not_found',
      );
    }
    final planned = preview(ctx);
    if (planned == null) {
      return ToolExecutionOutcome.error(
        'Unsupported process action.',
        code: 'ssh_process_action_invalid',
      );
    }
    final invocation = planned.single;
    var result = await ctx.kernel.call(
      invocation.kernelName,
      invocation.arguments,
    );
    if (action == 'wait' &&
        job['kind'] == 'job' &&
        !result.result.hasError &&
        result.result.data['running'] == true) {
      final seconds = (ctx.arguments['timeout'] as int? ?? 90).clamp(1, 300);
      final deadline = DateTime.now().add(Duration(seconds: seconds));
      result = await boundedOr<KernelInvocationResult>(
        () async {
          var current = result;
          while (current.result.data['running'] == true &&
              DateTime.now().isBefore(deadline)) {
            await Future<void>.delayed(const Duration(seconds: 1));
            current = await ctx.kernel.call(
              invocation.kernelName,
              invocation.arguments,
            );
            if (current.result.hasError) break;
          }
          return current;
        }(),
        fallback: result,
        within: Duration(seconds: seconds + 5),
        onFailure: LogEvents.agentSshExecutionTimedOut,
      );
      if (!result.result.hasError && result.result.data['running'] == true) {
        return ToolExecutionOutcome(
          content: jsonEncode({
            ...result.result.data,
            'status': 'timeout',
            'outcome_unknown': true,
          }),
          outcome: SessionToolOutcome.unknown,
          effect: SessionEffect.none,
        );
      }
    }
    if (action == 'kill' || action == 'close') {
      if (!result.result.hasError) {
        jobs.remove(sessionId);
        await ctx.state.write('jobs', jobs);
      }
    }
    return ToolExecutionOutcome.fromKernel(result);
  }

  @override
  Future<ToolExecutionOutcome> completeAfterRestart(
    ToolInvocationContext ctx, {
    required int pausedInvocationIndex,
    required KernelInvocationResult pausedResult,
    required List<Map<String, Object?>> earlierInvocationResults,
  }) async {
    final target = _target(ctx);
    if (target == null) {
      return ToolExecutionOutcome.error('SSH target is no longer granted.');
    }
    if (ctx.toolName == 'terminal' ||
        ctx.toolName == 'ssh_download' ||
        (ctx.toolName == 'process' && ctx.arguments['action'] == 'open')) {
      return _finish(ctx, target, pausedResult);
    }
    if (ctx.toolName == 'process' &&
        (ctx.arguments['action'] == 'kill' ||
            ctx.arguments['action'] == 'close') &&
        !pausedResult.result.hasError) {
      final jobs = _jobs(ctx);
      jobs.remove(ctx.arguments['session_id']);
      await ctx.state.write('jobs', jobs);
    }
    return ToolExecutionOutcome.fromKernel(pausedResult);
  }
}
