// SPDX-License-Identifier: MIT
part of '../agent_capability_kernel.dart';

enum SshCapabilityAction {
  listTargets,
  exec,
  jobStart,
  jobStatus,
  jobStop,
  readFile,
  writeFile,
  shellOpen,
  shellWrite,
  shellRead,
  shellClose,
  sftpList,
  sftpDownload,
  sftpUpload,
  sftpMutate,
  forwardStart,
  forwardStop,
}

/// All SSH tool arguments identify saved targets or owned session handles.
/// The transport never accepts a caller-supplied SSH host or credential.
final class AgentSshCapability extends WorkspaceCapability {
  const AgentSshCapability(
    this.action,
    this._authorityReader,
    this._controlReader,
    this.workspace, [
    this.runRepository,
  ]) : super(workspace);

  final SshCapabilityAction action;
  final SshAuthorityService Function() _authorityReader;
  final SshControlService Function() _controlReader;
  SshAuthorityService get authority => _authorityReader();
  SshControlService get control => _controlReader();
  final AgentWorkspaceRepository workspace;
  final AgentRunRepository? runRepository;

  @override
  AgentCapabilityDefinition get definition {
    final name = switch (action) {
      SshCapabilityAction.listTargets => 'agent_ssh_list_targets',
      SshCapabilityAction.exec => 'agent_ssh_exec',
      SshCapabilityAction.jobStart => 'agent_ssh_job_start',
      SshCapabilityAction.jobStatus => 'agent_ssh_job_status',
      SshCapabilityAction.jobStop => 'agent_ssh_job_stop',
      SshCapabilityAction.readFile => 'agent_ssh_read_file',
      SshCapabilityAction.writeFile => 'agent_ssh_write_file',
      SshCapabilityAction.shellOpen => 'agent_ssh_shell_open',
      SshCapabilityAction.shellWrite => 'agent_ssh_shell_write',
      SshCapabilityAction.shellRead => 'agent_ssh_shell_read',
      SshCapabilityAction.shellClose => 'agent_ssh_shell_close',
      SshCapabilityAction.sftpList => 'agent_ssh_sftp_list',
      SshCapabilityAction.sftpDownload => 'agent_ssh_sftp_download',
      SshCapabilityAction.sftpUpload => 'agent_ssh_sftp_upload',
      SshCapabilityAction.sftpMutate => 'agent_ssh_sftp_mutate',
      SshCapabilityAction.forwardStart => 'agent_ssh_forward_start',
      SshCapabilityAction.forwardStop => 'agent_ssh_forward_stop',
    };
    final props = <String, dynamic>{};
    final required = <String>[];
    void string(String key, {bool needed = true}) {
      props[key] = {'type': 'string'};
      if (needed) required.add(key);
    }

    void integer(String key, {bool needed = true}) {
      props[key] = {'type': 'integer'};
      if (needed) required.add(key);
    }

    switch (action) {
      case SshCapabilityAction.listTargets:
        break;
      case SshCapabilityAction.exec:
        string('target_id');
        string('command');
        string('cwd', needed: false);
        integer('timeout_seconds', needed: false);
      case SshCapabilityAction.jobStart:
        string('target_id');
        string('command');
        string('cwd', needed: false);
      case SshCapabilityAction.jobStatus:
        string('target_id');
        string('job_id');
        integer('tail_bytes', needed: false);
        integer('offset', needed: false);
      case SshCapabilityAction.jobStop:
        string('target_id');
        string('job_id');
      case SshCapabilityAction.readFile:
        string('target_id');
        string('path');
        integer('offset', needed: false);
        integer('limit', needed: false);
      case SshCapabilityAction.writeFile:
        string('target_id');
        string('path');
        string('content');
        string('mode');
      case SshCapabilityAction.shellOpen:
        string('target_id');
      case SshCapabilityAction.shellWrite:
        string('target_id');
        string('session_id');
        string('input');
      case SshCapabilityAction.shellRead ||
          SshCapabilityAction.shellClose ||
          SshCapabilityAction.forwardStop:
        string('session_id');
      case SshCapabilityAction.sftpList || SshCapabilityAction.sftpDownload:
        string('target_id');
        string('path');
      case SshCapabilityAction.sftpUpload:
        string('target_id');
        string('path');
        integer('file_id');
      case SshCapabilityAction.sftpMutate:
        string('target_id');
        string('operation');
        string('path');
        string('destination', needed: false);
      case SshCapabilityAction.forwardStart:
        string('target_id');
        string('mode');
        string('remote_host', needed: false);
        integer('remote_port', needed: false);
        integer('local_port', needed: false);
    }
    return AgentCapabilityDefinition(
      name: name,
      description: switch (action) {
        SshCapabilityAction.listTargets =>
          'List SSH targets granted to this conversation. Use returned IDs only.',
        SshCapabilityAction.exec =>
          'Run one command on the user\'s real PC with that account\'s privileges. Timeout is 5–300 seconds, default 90. Prefer job_start for builds, installs, tests, or anything that may take over 60 seconds. If outcome_unknown is true, inspect remote state before retrying.',
        SshCapabilityAction.jobStart =>
          'Start a detached job on the user\'s real PC. Use for builds, installs, and test suites that may take over 60 seconds; poll with job_status.',
        SshCapabilityAction.jobStatus =>
          'Read a detached SSH job\'s status and bounded log output.',
        SshCapabilityAction.jobStop =>
          'Stop a detached SSH job and keep its log.',
        SshCapabilityAction.readFile =>
          'Read a remote text file directly in bounded pages. Use sftp_download for binary files.',
        SshCapabilityAction.writeFile =>
          'Write text directly to a remote file on the user\'s real PC using create, overwrite, or append.',
        SshCapabilityAction.shellOpen =>
          'Open an interactive shell on a granted SSH target.',
        SshCapabilityAction.shellWrite => 'Write input to an open SSH shell.',
        SshCapabilityAction.shellRead =>
          'Read bounded output from an open SSH shell.',
        SshCapabilityAction.shellClose => 'Close an SSH shell.',
        SshCapabilityAction.sftpList => 'List a remote directory over SFTP.',
        SshCapabilityAction.sftpDownload =>
          'Download a remote file into this chat workspace.',
        SshCapabilityAction.sftpUpload =>
          'Upload a file already in this chat workspace over SFTP.',
        SshCapabilityAction.sftpMutate =>
          'Perform SFTP delete, rmdir, mkdir, or rename.',
        SshCapabilityAction.forwardStart =>
          'Start local, remote, or dynamic SSH forwarding, with listeners bound to loopback.',
        SshCapabilityAction.forwardStop => 'Stop an SSH forward.',
      },
      parameters: {
        'type': 'object',
        'properties': props,
        'required': required,
        'additionalProperties': false,
      },
      requiredPermissionCategory: AgentPermissionCategory.sshAccess,
      tier: AgentCapabilityTier.both,
      purity: AgentCapabilityPurity.sideEffecting,
      costClass: AgentCapabilityCostClass.expensive,
      egress: switch (action) {
        SshCapabilityAction.exec => const [
          AgentEgressField(
            argument: 'command',
            kind: AgentEgressKind.requestBody,
          ),
        ],
        SshCapabilityAction.jobStart => const [
          AgentEgressField(
            argument: 'command',
            kind: AgentEgressKind.requestBody,
          ),
        ],
        SshCapabilityAction.writeFile => const [
          AgentEgressField(
            argument: 'content',
            kind: AgentEgressKind.requestBody,
          ),
        ],
        SshCapabilityAction.shellWrite => const [
          AgentEgressField(
            argument: 'input',
            kind: AgentEgressKind.requestBody,
          ),
        ],
        SshCapabilityAction.sftpUpload => const [
          AgentEgressField(argument: 'file_id', kind: AgentEgressKind.upload),
        ],
        SshCapabilityAction.sftpList ||
        SshCapabilityAction.sftpDownload ||
        SshCapabilityAction.sftpMutate => const [
          AgentEgressField(argument: 'path', kind: AgentEgressKind.requestBody),
        ],
        SshCapabilityAction.forwardStart => const [
          AgentEgressField(
            argument: 'remote_host',
            kind: AgentEgressKind.requestBody,
          ),
        ],
        _ => const [],
      },
    );
  }

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final conversationId = call.run.conversationId;
    if (conversationId == null) {
      return AgentCapabilityResult.failure('SSH requires a conversation.');
    }
    String requiredString(String key) {
      final value = call.arguments[key];
      if (value is! String || value.isEmpty) {
        throw const FormatException('Invalid SSH tool argument');
      }
      return value;
    }

    int requiredInt(String key) {
      final value = call.arguments[key];
      if (value is! int) {
        throw const FormatException('Invalid SSH tool argument');
      }
      return value;
    }

    try {
      final targetId =
          action == SshCapabilityAction.listTargets ||
              action == SshCapabilityAction.shellRead ||
              action == SshCapabilityAction.shellClose ||
              action == SshCapabilityAction.forwardStop
          ? null
          : requiredString('target_id');
      if (targetId != null) {
        // This is intentionally repeated inside the transport at dispatch.
        await authority.authorize(conversationId, targetId);
      }
      switch (action) {
        case SshCapabilityAction.listTargets:
          final targets = await authority.grantedTargets(conversationId);
          return AgentCapabilityResult.ok({
            'targets': [
              for (final target in targets)
                {
                  'id': target.id,
                  'label': target.label,
                  'username': target.username,
                },
            ],
          });
        case SshCapabilityAction.exec:
          final outcome = await control.execute(
            conversationId: conversationId,
            targetId: targetId!,
            command: requiredString('command'),
            timeout: Duration(
              seconds: call.arguments['timeout_seconds'] as int? ?? 90,
            ),
            cwd: call.arguments['cwd'] as String?,
            cancellationSignal: call.cancellationSignal,
          );
          return AgentCapabilityResult.ok({
            'stdout': outcome.stdout,
            'stderr': outcome.stderr,
            'exit_code': outcome.exitCode,
            'truncated': outcome.truncated,
            'outcome_unknown': outcome.outcomeUnknown,
          });
        case SshCapabilityAction.jobStart:
          final outcome = await control.startJob(
            conversationId: conversationId,
            targetId: targetId!,
            command: requiredString('command'),
            cwd: call.arguments['cwd'] as String?,
            cancellationSignal: call.cancellationSignal,
          );
          final startedAt = DateTime.now().toUtc().toIso8601String();
          await runRepository?.updateActiveRunMetadata(
            id: call.run.id,
            update: (metadata) {
              final previous = metadata['agentSshJobs'];
              metadata['agentSshJobs'] = [
                if (previous is List) ...previous.whereType<Map>().take(99),
                {
                  'targetId': targetId,
                  'jobId': outcome.jobId,
                  'startedAt': startedAt,
                },
              ];
              return metadata;
            },
          );
          return AgentCapabilityResult.ok({
            'job_id': outcome.jobId,
            'pid': outcome.pid,
            'outcome_unknown': outcome.outcomeUnknown,
          });
        case SshCapabilityAction.jobStatus:
          final status = await control.jobStatus(
            conversationId: conversationId,
            targetId: targetId!,
            jobId: requiredString('job_id'),
            tailBytes: call.arguments['tail_bytes'] as int? ?? 4096,
            offset: call.arguments['offset'] as int?,
            cancellationSignal: call.cancellationSignal,
          );
          return AgentCapabilityResult.ok({
            'running': status.running,
            if (status.exitCode != null) 'exit_code': status.exitCode,
            'output_tail': status.outputTail,
            'output_bytes': status.outputBytes,
            'next_offset': status.nextOffset,
          });
        case SshCapabilityAction.jobStop:
          await control.stopJob(
            conversationId: conversationId,
            targetId: targetId!,
            jobId: requiredString('job_id'),
            cancellationSignal: call.cancellationSignal,
          );
          return AgentCapabilityResult.ok({'stopped': true});
        case SshCapabilityAction.readFile:
          final page = await control.readRemoteTextFile(
            conversationId,
            targetId!,
            requiredString('path'),
            offset: call.arguments['offset'] as int? ?? 0,
            limit: call.arguments['limit'] as int? ?? 256 * 1024,
            cancellationSignal: call.cancellationSignal,
          );
          return AgentCapabilityResult.ok({
            if (page.binary) 'error': 'binary_file' else 'text': page.text,
            if (page.binary) 'hint': 'Use agent_ssh_sftp_download.',
            'total_bytes': page.totalBytes,
            'next_offset': page.nextOffset,
          });
        case SshCapabilityAction.writeFile:
          final content = call.arguments['content'];
          if (content is! String) {
            throw const FormatException('Invalid SSH tool argument');
          }
          await control.writeRemoteTextFile(
            conversationId,
            targetId!,
            requiredString('path'),
            content,
            mode: requiredString('mode'),
            cancellationSignal: call.cancellationSignal,
          );
          return AgentCapabilityResult.ok({
            'written': true,
            'bytes': utf8.encode(content).length,
          });
        case SshCapabilityAction.shellOpen:
          final id = await control.openShell(
            conversationId,
            targetId!,
            cancellationSignal: call.cancellationSignal,
          );
          return AgentCapabilityResult.ok({'session_id': id});
        case SshCapabilityAction.shellWrite:
          await control.writeShell(
            conversationId,
            requiredString('session_id'),
            requiredString('input'),
            targetId: targetId,
          );
          return AgentCapabilityResult.ok({'written': true});
        case SshCapabilityAction.shellRead:
          final (output, truncated) = await control.readShell(
            conversationId,
            requiredString('session_id'),
          );
          return AgentCapabilityResult.ok({
            'output': output,
            'truncated': truncated,
          });
        case SshCapabilityAction.shellClose || SshCapabilityAction.forwardStop:
          await control.closeSession(
            conversationId,
            requiredString('session_id'),
          );
          return AgentCapabilityResult.ok({'closed': true});
        case SshCapabilityAction.sftpList:
          final entries = await control.listRemote(
            conversationId,
            targetId!,
            requiredString('path'),
            cancellationSignal: call.cancellationSignal,
          );
          return AgentCapabilityResult.ok({'entries': entries});
        case SshCapabilityAction.sftpDownload:
          final path = requiredString('path');
          final bytes = await control.downloadRemote(
            conversationId,
            targetId!,
            path,
            cancellationSignal: call.cancellationSignal,
          );
          final filename = path
              .split('/')
              .where((part) => part.isNotEmpty)
              .last;
          final file = await workspace.addFileFromBytes(
            run: call.run,
            fileName: filename,
            bytes: bytes,
            extractText: false,
          );
          return AgentCapabilityResult.ok({
            'file_id': file.id,
            'bytes': bytes.length,
          });
        case SshCapabilityAction.sftpUpload:
          final bytes =
              call.preparedEgressBytes['file_id'] ??
              await workspace.readStoredFileBytes(
                runId: call.run.id,
                fileId: requiredInt('file_id'),
              );
          if (bytes == null) {
            return AgentCapabilityResult.failure(
              'Workspace file is unavailable.',
            );
          }
          await control.uploadRemote(
            conversationId,
            targetId!,
            requiredString('path'),
            bytes,
            cancellationSignal: call.cancellationSignal,
          );
          return AgentCapabilityResult.ok({
            'uploaded': true,
            'bytes': bytes.length,
          });
        case SshCapabilityAction.sftpMutate:
          await control.mutateRemoteFile(
            conversationId,
            targetId!,
            operation: requiredString('operation'),
            path: requiredString('path'),
            destination: call.arguments['destination'] as String?,
            cancellationSignal: call.cancellationSignal,
          );
          return AgentCapabilityResult.ok({'updated': true});
        case SshCapabilityAction.forwardStart:
          final forward = await control.startForward(
            conversationId: conversationId,
            targetId: targetId!,
            mode: requiredString('mode'),
            remoteHost: call.arguments['remote_host'] as String?,
            remotePort: call.arguments['remote_port'] as int?,
            localPort: call.arguments['local_port'] as int?,
            cancellationSignal: call.cancellationSignal,
          );
          return AgentCapabilityResult.ok({
            'session_id': forward.id,
            'port': forward.port,
          });
      }
    } on SshAuthorizationUnavailable catch (error) {
      AppLogger.instance.event(
        LogEvents.agentCapabilityExecutionBlocked,
        fields: {
          'name': LogValue.token(definition.name),
          'failureType': LogValue.errorType(error),
          'errorRuntimeType': LogValue.errorType(error),
          'reason': LogValue.token(
            error.syncNotReady ? 'sync_not_ready' : 'grant_unavailable',
          ),
          'errorCode': LogValue.errorCode(
            AppErrorCode.sshAuthorizationUnavailable,
          ),
        },
      );
      return AgentCapabilityResult.failure(
        'SSH grant unavailable. Check sync and target access.',
      );
    } on FormatException catch (error) {
      AppLogger.instance.event(
        LogEvents.agentCapabilityExecutionFailed,
        fields: {
          'name': LogValue.token(definition.name),
          'failureType': LogValue.errorType(error),
          ...failureReasonFields(
            error,
            fallbackCode: AppErrorCode.agentSshActionFailed,
          ),
        },
      );
      return AgentCapabilityResult.failure('Invalid SSH tool arguments.');
    } on ArgumentError catch (error) {
      AppLogger.instance.event(
        LogEvents.agentCapabilityExecutionFailed,
        fields: {
          'name': LogValue.token(definition.name),
          'failureType': LogValue.errorType(error),
          ...failureReasonFields(
            error,
            fallbackCode: AppErrorCode.agentSshActionFailed,
          ),
        },
      );
      return AgentCapabilityResult.failure('Invalid SSH tool arguments.');
    } catch (error) {
      AppLogger.instance.event(
        diagnosedFailureIsTimedOut(error)
            ? LogEvents.agentCapabilityExecutionTimedOut
            : diagnosedFailureIsCancelled(error)
            ? LogEvents.agentCapabilityExecutionCancelled
            : LogEvents.agentCapabilityExecutionFailed,
        fields: {
          'name': LogValue.token(definition.name),
          'failureType': LogValue.errorType(error),
          ...failureReasonFields(
            error,
            fallbackCode: AppErrorCode.agentSshActionFailed,
          ),
        },
      );
      return AgentCapabilityResult.failure(
        'SSH action failed; remote outcome may be unknown.',
      );
    }
  }
}
