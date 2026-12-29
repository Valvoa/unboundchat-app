// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/agent/runtime/contracts/turn_analytics.dart';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:mocktail/mocktail.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/tools/core/core_tool_family.dart';
import 'package:unboundchat/services/agent/runtime/tools/kernel_direct_adapter.dart';

class _Turn extends Mock implements RuntimeTurnScope {
  @override
  TurnAnalytics? get analytics => null;
}

class _State extends Mock implements ToolAdapterState {}

class _Runs extends Fake implements AgentRunRepository {
  _Runs(this.run);
  final AgentRun run;
  Map<String, dynamic> metadata = {};

  @override
  Future<AgentRun> getRun(int id) async => run;
  @override
  Map<String, dynamic> decodeMetadata(String? raw) => metadata;
  @override
  Future<AgentRun> updateMetadata({
    required int id,
    required Map<String, dynamic> Function(Map<String, dynamic>) update,
  }) async {
    metadata = update(metadata);
    return run;
  }
}

AgentRun _run() {
  final now = DateTime.utc(2026, 9, 27);
  return AgentRun(
    id: 17,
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

AgentCapabilityCall _askCall(
  AgentRun run,
  Map<String, dynamic> arguments, {
  String? toolCallId,
  bool resumesPausedCall = false,
}) => AgentCapabilityCall(
  run: run,
  name: 'agent_ask_user',
  arguments: arguments,
  toolCallId: toolCallId,
  resumesPausedCall: resumesPausedCall,
  executionScope: AgentCapabilityExecutionScope(
    runtimeTier: AgentCapabilityTier.agent,
    advertisedCapabilityNames: const {'agent_ask_user'},
  ),
);

class _Kernel implements KernelInvoker {
  Map<String, Object?>? lastArguments;
  @override
  AgentPermissionDecision preview(
    String name,
    Map<String, Object?> arguments,
  ) => AgentPermissionDecision.allow;
  @override
  Future<KernelInvocationResult> call(
    String name,
    Map<String, Object?> arguments,
  ) async {
    expect(name, 'agent_ask_user');
    lastArguments = arguments;
    return KernelInvocationResult(
      kernelName: name,
      result: AgentCapabilityResult.ok({
        'responses': [
          {'question': 'Which?', 'answer': 'Blue'},
        ],
      }),
      purity: AgentCapabilityPurity.sideEffecting,
      dispatched: true,
    );
  }
}

class _ImageKernel implements KernelInvoker {
  @override
  AgentPermissionDecision preview(
    String name,
    Map<String, Object?> arguments,
  ) => AgentPermissionDecision.allow;
  @override
  Future<KernelInvocationResult> call(
    String name,
    Map<String, Object?> arguments,
  ) async => KernelInvocationResult(
    kernelName: name,
    result: AgentCapabilityResult.ok(
      {},
      imageAttachments: const [
        AgentCapabilityImageAttachment(
          base64Data: 'AQID',
          mimeType: 'image/png',
          fileName: 'generated.png',
        ),
      ],
    ),
    purity: AgentCapabilityPurity.sideEffecting,
    dispatched: true,
  );
}

class _Files extends Fake implements WorkspaceFileStore {
  WorkspacePath? writtenPath;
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
    expect(expectation.requiresAbsent, isTrue);
    writtenPath = path;
    expect(scope.conversationId, 1);
    expect(bytes, [1, 2, 3]);
    expect(actor, WorkspaceActor.agent);
    expect(originRunId, 17);
    return WorkspaceEntry(
      fileUuid: 'image-1',
      path: path,
      kind: WorkspaceEntryKind.file,
      mimeType: mimeType,
      sizeBytes: bytes.length,
      revision: 1,
      updatedAt: DateTime.utc(2026, 9, 27),
    );
  }
}

ToolInvocationContext _context(Map<String, Object?> args, _Kernel kernel) =>
    ToolInvocationContext(
      toolCallId: 'call-1',
      toolName: 'clarify',
      arguments: args,
      rawArguments: jsonEncode(args),
      turn: _Turn(),
      kernel: kernel,
      state: _State(),
    );

void main() {
  const adapter = ClarifyToolAdapter();

  test('clarify keeps questions and multi_select in one kernel call', () async {
    final kernel = _Kernel();
    final questions = [
      {
        'question': 'Which?',
        'choices': ['Blue', 'Green'],
        'multi_select': true,
      },
      {'question': 'Why?'},
    ];
    final ctx = _context({'questions': questions}, kernel);
    final preview = adapter.preview(ctx);
    expect(preview, hasLength(1));
    expect(preview.single.kernelName, 'agent_ask_user');
    expect(preview.single.arguments['questions'], questions);
    final result = await adapter.execute(ctx);
    expect(kernel.lastArguments?['questions'], questions);
    expect(jsonDecode(result.content)['responses'], hasLength(1));
    expect(result.outcome, SessionToolOutcome.ok);
  });

  test('legacy single question is still sent to agent_ask_user', () {
    final ctx = _context({
      'question': 'Which?',
      'choices': ['Blue'],
      'multi_select': false,
    }, _Kernel());
    expect(adapter.preview(ctx).single.arguments, {
      'question': 'Which?',
      'choices': ['Blue'],
      'multi_select': false,
    });
    final schema = AgentAskUserCapability(_Runs(_run())).definition.parameters;
    expect(
      (schema['properties'] as Map).keys,
      containsAll(['question', 'questions', 'multi_select']),
    );
  });

  test('ask-user stores a batch and returns the saved answers', () async {
    final run = _run();
    final runs = _Runs(run);
    final ask = AgentAskUserCapability(runs);
    final call = _askCall(run, {
      'questions': [
        {
          'question': 'Which?',
          'choices': ['Blue'],
          'multi_select': true,
        },
        {'question': 'Why?'},
      ],
    });
    final pending = await ask.execute(call);
    expect(pending.data['status'], 'question_pending');
    final saved = runs.metadata['agentQuestion'] as Map;
    expect(saved['questions'], hasLength(2));
    expect(saved['multi_select'], true);
    saved['responses'] = [
      {
        'question': 'Which?',
        'answer': ['Blue'],
      },
      {'question': 'Why?', 'answer': 'Preference'},
    ];
    final answered = await ask.execute(call);
    expect(answered.data['responses'], hasLength(2));
  });

  test('ask-user still accepts the old single question shape', () async {
    final run = _run();
    final runs = _Runs(run);
    final ask = AgentAskUserCapability(runs);
    final call = _askCall(run, {
      'question': 'Which?',
      'options': ['Blue'],
      'allow_free_text': false,
    });
    expect((await ask.execute(call)).data['status'], 'question_pending');
    final saved = runs.metadata['agentQuestion'] as Map;
    expect(saved['options'], ['Blue']);
    saved['answer'] = 'Blue';
    saved['chosen_option'] = 'Blue';
    final answered = await ask.execute(call);
    expect(answered.data['chosen_option'], 'Blue');
    expect(answered.data, isNot(contains('responses')));
  });

  test('ask-user asks a later identical question call again', () async {
    final run = _run();
    final runs = _Runs(run);
    final ask = AgentAskUserCapability(runs);
    final arguments = {
      'question': 'Send this one?',
      'choices': ['Yes', 'No'],
    };
    final first = _askCall(run, arguments, toolCallId: 'call_a#0');
    final pending = await ask.execute(first);
    expect(pending.data['status'], 'question_pending');
    (runs.metadata['agentQuestion'] as Map)['answer'] = 'Yes';
    expect((await ask.execute(first)).data['answer'], 'Yes');

    final later = await ask.execute(
      _askCall(run, arguments, toolCallId: 'call_b#0'),
    );

    expect(later.data['status'], 'question_pending');
    expect(later.data, isNot(contains('answer')));
    expect(later.data['scope'], isNot(pending.data['scope']));
    final saved = runs.metadata['agentQuestion'] as Map;
    expect(saved['scope'], later.data['scope']);
    expect(saved, isNot(contains('answer')));
  });

  test('ask-user without a tool-call id keeps the argument scope', () async {
    final run = _run();
    final arguments = {'question': 'Which?'};
    final expected =
        'q-${sha256.convert(utf8.encode('${run.id}:${jsonEncode(arguments)}'))}';
    for (final id in [null, '']) {
      final result = await AgentAskUserCapability(
        _Runs(run),
      ).execute(_askCall(run, arguments, toolCallId: id));
      expect(result.data['scope'], expected);
    }
  });

  test(
    'ask-user adopts an answer saved before call-keyed scopes once',
    () async {
      final run = _run();
      final runs = _Runs(run);
      final ask = AgentAskUserCapability(runs);
      final arguments = {
        'question': 'Send this one?',
        'choices': ['Yes', 'No'],
      };
      // A question pending across the update was saved under the argument scope.
      final saved = await ask.execute(_askCall(run, arguments));
      (runs.metadata['agentQuestion'] as Map)['answer'] = 'Yes';

      final resumed = await ask.execute(
        _askCall(
          run,
          arguments,
          toolCallId: 'call_a#0',
          resumesPausedCall: true,
        ),
      );

      expect(resumed.data['answer'], 'Yes');
      final record = runs.metadata['agentQuestion'] as Map;
      expect(record['scope'], isNot(saved.data['scope']));
      final later = await ask.execute(
        _askCall(run, arguments, toolCallId: 'call_b#0'),
      );
      expect(later.data['status'], 'question_pending');
    },
  );

  test('ask-user asks again when an answer saved before call-keyed scopes '
      'does not belong to the resumed pause', () async {
    final run = _run();
    final runs = _Runs(run);
    final ask = AgentAskUserCapability(runs);
    final arguments = {
      'question': 'Send this one?',
      'choices': ['Yes', 'No'],
    };
    final saved = await ask.execute(_askCall(run, arguments));
    (runs.metadata['agentQuestion'] as Map)['answer'] = 'Yes';

    final fresh = await ask.execute(
      _askCall(run, arguments, toolCallId: 'call_b#0'),
    );

    expect(fresh.data['status'], 'question_pending');
    expect(fresh.data, isNot(contains('answer')));
    final record = runs.metadata['agentQuestion'] as Map;
    expect(record['scope'], isNot(saved.data['scope']));
    expect(record, isNot(contains('answer')));
  });

  test('a missing restored binding returns a safe stub result', () async {
    const missing = MissingToolAdapter('missing:clarify');
    final result = await missing.execute(
      _context({'questions': []}, _Kernel()),
    );
    expect(result.outcome, SessionToolOutcome.error);
    expect(
      jsonDecode(result.content)['error'],
      'This tool is no longer available on this device.',
    );
  });

  test(
    'kernel image result is stored under the chat hidden image folder',
    () async {
      final files = _Files();
      final turn = _Turn();
      when(
        () => turn.workspace,
      ).thenReturn(const WorkspaceScopeBinding(conversationId: 1));
      when(() => turn.run).thenReturn(_run());
      when(
        () => turn.token,
      ).thenReturn(AgentRunCancellationToken(runId: 17, syncId: 'fixture'));
      final ctx = ToolInvocationContext(
        toolCallId: 'call:1',
        toolName: 'image_generate',
        arguments: const {},
        rawArguments: '{}',
        turn: turn,
        kernel: _ImageKernel(),
        state: _State(),
      );
      final result = await KernelDirectAdapter(
        'v2_image_generate',
        files: () => files,
      ).execute(ctx);
      expect(
        files.writtenPath?.display,
        matches(RegExp(r'^/chat/\.images/[0-9a-f-]{36}\.png$')),
      );
      expect(result.images.single.file.fileUuid, 'image-1');
    },
  );
}
