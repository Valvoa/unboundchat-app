// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/agent/runtime/contracts/turn_analytics.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/tools/media/media_tool_family.dart';

AgentRun _run() {
  final now = DateTime.utc(2026, 9, 27);
  return AgentRun(
    id: 12,
    title: 'Test',
    query: 'Test',
    runType: 'agent_v2',
    status: AgentRunStatus.running,
    createdAt: now,
    updatedAt: now,
    localRevision: 0,
    pendingSync: false,
    isDeleted: false,
  );
}

class _Turn extends Fake implements RuntimeTurnScope {
  @override
  TurnAnalytics? get analytics => null;

  final _token = AgentRunCancellationToken(runId: 12, syncId: 'fixture');
  @override
  AgentRunCancellationToken get token => _token;
  @override
  AgentRun get run => _run();
  @override
  WorkspaceScopeBinding get workspace =>
      const WorkspaceScopeBinding(conversationId: 1);
}

class _State extends Fake implements ToolAdapterState {}

class _Store extends Fake implements WorkspaceFileStore {
  final paths = <String>[];
  bool exists = false;
  @override
  Future<WorkspaceEntry?> stat(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
  ) async => null;
  @override
  Future<WorkspaceEntry> writeBytes(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
    Uint8List bytes, {
    required String mimeType,
    required WorkspaceActor actor,
    WorkspaceFileExpectation expectation = const WorkspaceFileExpectation.any(),
    int? expectedRevision,
    bool createOnly = false,
    void Function()? beforePublication,
    int? originRunId,
  }) async {
    beforePublication?.call();
    expectation.check(
      currentUuid: exists ? 'other' : null,
      currentRevision: exists ? 1 : null,
    );
    paths.add(path.display);
    return WorkspaceEntry(
      fileUuid: 'written',
      path: path,
      kind: WorkspaceEntryKind.file,
      mimeType: mimeType,
      sizeBytes: bytes.length,
      revision: 1,
      updatedAt: DateTime.utc(2026),
    );
  }
}

class _Files extends Fake implements AgentWorkspaceRepository {
  _Files(this.name, this.mime);
  final String name;
  final String mime;

  @override
  Future<List<AgentWorkspaceFile>> getFiles(int runId) async => [
    AgentWorkspaceFile(
      id: 7,
      runId: runId,
      filePath: 'unused',
      fileName: name,
      kind: AgentWorkspaceFileKind.artifact,
      mimeType: mime,
      fileSize: 3,
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
      syncId: 'f1',
      localRevision: 0,
      pendingSync: false,
      isDeleted: false,
    ),
  ];

  @override
  Future<List<int>?> readStoredFileBytes({
    required int runId,
    required int fileId,
  }) async => [1, 2, 3];
}

class _Kernel implements KernelInvoker {
  _Kernel(this.image);
  final bool image;
  void Function()? beforeResult;
  String? lastName;
  Map<String, Object?>? lastArguments;

  @override
  Future<KernelInvocationResult> call(
    String kernelName,
    Map<String, Object?> arguments,
  ) async {
    beforeResult?.call();
    lastName = kernelName;
    lastArguments = arguments;
    return KernelInvocationResult(
      kernelName: kernelName,
      result: AgentCapabilityResult.ok(
        {'file_id': 'f1'},
        imageAttachments: image
            ? const [
                AgentCapabilityImageAttachment(
                  base64Data: 'AQID',
                  mimeType: 'image/png',
                  fileName: 'image.png',
                ),
              ]
            : const [],
      ),
      purity: AgentCapabilityPurity.sideEffecting,
      dispatched: true,
    );
  }

  @override
  AgentPermissionDecision preview(
    String kernelName,
    Map<String, Object?> arguments,
  ) => AgentPermissionDecision.allow;
}

ToolInvocationContext _ctx(
  String name,
  Map<String, Object?> args,
  _Kernel kernel,
) => ToolInvocationContext(
  toolCallId: 'call_1',
  toolName: name,
  arguments: args,
  rawArguments: '{}',
  turn: _Turn(),
  kernel: kernel,
  state: _State(),
);

void main() {
  test('image_generate imports the image into /chat/images', () async {
    final store = _Store();
    final kernel = _Kernel(true);
    final adapter = GeneratedMediaToolAdapter(
      'image_generate',
      () => store,
      _Files('image.png', 'image/png'),
    );
    final result = await adapter.execute(
      _ctx('image_generate', {
        'prompt': 'A boat',
        'aspect_ratio': 'portrait',
      }, kernel),
    );
    expect(kernel.lastName, 'agent_generate_image');
    expect(kernel.lastArguments!['aspect_ratio'], '9:16');
    expect(store.paths, ['/chat/images/call_1-image.png']);
    expect(result.images.single.file.fileUuid, 'written');
    expect(result.images.single.file.revision, 1);
    expect(result.images.single.file.path.display, store.paths.single);
    expect(result.content, contains('/chat/images/call_1-image.png'));
    expect(result.images, hasLength(1));
  });

  for (final restart in [false, true]) {
    test(
      'speech destination created during generation is preserved ($restart)',
      () async {
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final store = _Store();
        final kernel = _Kernel(false)..beforeResult = () => store.exists = true;
        final adapter = GeneratedMediaToolAdapter(
          'text_to_speech',
          () => store,
          _Files('speech.wav', 'audio/wav'),
        );
        final ctx = _ctx('text_to_speech', {
          'text': 'Hello',
          'output_path': '/home/answer.wav',
        }, kernel);
        final pending = restart
            ? adapter.completeAfterRestart(
                ctx,
                pausedInvocationIndex: 0,
                pausedResult: await kernel.call('agent_text_to_speech', {}),
                earlierInvocationResults: [],
              )
            : adapter.execute(ctx);
        final outcome = await pending;
        expect(
          outcome.content,
          contains(AppErrorCode.workspaceRevisionConflict),
        );
        expect(store.paths, isEmpty);
        expect(
          lines.join('\n'),
          contains('errorCode=workspace_revision_conflict'),
        );
      },
    );
    test('cancelled speech is never published ($restart)', () async {
      final store = _Store();
      final kernel = _Kernel(false);
      final adapter = GeneratedMediaToolAdapter(
        'text_to_speech',
        () => store,
        _Files('speech.wav', 'audio/wav'),
      );
      final ctx = _ctx('text_to_speech', {'text': 'Hello'}, kernel);
      kernel.beforeResult = ctx.turn.token.cancel;
      final pending = restart
          ? adapter.completeAfterRestart(
              ctx,
              pausedInvocationIndex: 0,
              pausedResult: await kernel.call('agent_text_to_speech', {}),
              earlierInvocationResults: [],
            )
          : adapter.execute(ctx);
      await expectLater(pending, throwsA(isA<AgentRunCancelledException>()));
      expect(store.paths, isEmpty);
    });
  }

  test('text_to_speech imports audio into /chat/audio', () async {
    final store = _Store();
    final kernel = _Kernel(false);
    final adapter = GeneratedMediaToolAdapter(
      'text_to_speech',
      () => store,
      _Files('speech.wav', 'audio/wav'),
    );
    final result = await adapter.execute(
      _ctx('text_to_speech', {'text': 'Hello'}, kernel),
    );
    expect(kernel.lastName, 'agent_text_to_speech');
    expect(store.paths.single, '/chat/audio/call_1-speech.wav');
    expect(result.content, contains('/chat/audio/call_1-speech.wav'));
  });
}
