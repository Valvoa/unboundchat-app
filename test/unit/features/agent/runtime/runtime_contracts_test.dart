// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/runtime/learning_receipt.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_settings.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/agent/domain/runtime/todo_item.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/prompt_types.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';

Map<String, Object?> wire(Map<String, Object?> value) =>
    (jsonDecode(jsonEncode(value)) as Map).cast<String, Object?>();

void main() {
  final path = WorkspacePath.parse('/chat/notes/a.md');
  final file = WorkspaceFileRef(fileUuid: 'file-1', path: path, revision: 3);

  test('session content parts round trip and unknown type degrades', () {
    final parts = <SessionContentPart>[
      const SessionTextPart('hello'),
      SessionImagePart(file: file, mimeType: 'image/png', caption: 'a'),
      SessionAttachmentPart(
        file: file,
        fileName: 'a.md',
        mimeType: 'text/markdown',
        sizeBytes: 6,
      ),
    ];
    for (final part in parts) {
      expect(
        SessionContentPart.fromJson(wire(part.toJson())).toJson(),
        part.toJson(),
      );
    }
    expect(
      SessionContentPart.fromJson({'type': 'future'}),
      isA<SessionTextPart>().having(
        (part) => part.text,
        'text',
        '[unsupported content part]',
      ),
    );
  });

  test('message, display, citations and calls survive JSON storage', () {
    final message = SessionMessage(
      id: 3,
      sessionId: 2,
      seq: 7,
      role: SessionRole.assistant,
      kind: SessionMessageKind.normal,
      content: const [SessionTextPart('first'), SessionTextPart('second')],
      toolCalls: const [
        SessionToolCall(
          id: 'c',
          name: 'read_file',
          argumentsJson: '{"path":"a"}',
        ),
      ],
      providerReplay: const {'encrypted': 'opaque'},
      active: true,
      effect: SessionEffect.executed,
      display: const SessionDisplayMetadata(
        outcome: SessionToolOutcome.ok,
        durationMs: 3,
        citations: [SessionCitation(url: 'https://example.org', startIndex: 1)],
        serverToolQueries: ['query'],
        rpcCalls: [
          {'tool': 'read_file', 'outcome': 'ok'},
        ],
        extra: {'count': 1},
      ),
      createdAt: DateTime.utc(2026, 9, 27),
    );
    final decoded = SessionMessage.fromJson(wire(message.toJson()));
    expect(decoded.toJson(), message.toJson());
    expect(decoded.text, 'first\n\nsecond');
    expect(decoded.hasToolCalls, isTrue);
    expect(decoded.isSentToModel, isTrue);
    expect(
      SessionMessage.fromJson({
        ...message.toJson(),
        'role': 'notice',
        'kind': 'notice',
      }).isSentToModel,
      isFalse,
    );
  });

  test('prompt and frozen surface round trip', () {
    const manifest = FrozenToolSurfaceManifest(
      tools: [
        FrozenToolEntry(
          name: 'read_file',
          bindingId: 'direct:read_file',
          familyId: 'files',
          parallelClass: ToolParallelClass.pathScopedReader,
          effectClass: ToolEffectClass.readOnly,
          kernelNames: {'read_file'},
          untrustedOutput: false,
          resultSpillChars: null,
          functionSchema: {'type': 'function'},
        ),
      ],
      serverTools: [
        {'type': 'openrouter:web_search'},
      ],
      aliases: {'todo': 'todo_list'},
      dispatchWhitelist: {'read_file'},
      mcpNameMap: {
        'mcp__a__b': {'serverId': 'a', 'tool': 'b'},
      },
    );
    expect(
      FrozenToolSurfaceManifest.fromJson(wire(manifest.toJson())).toJson(),
      manifest.toJson(),
    );
    final prompt = FrozenPrompt(
      systemPrompt: 'a',
      stableChars: 1,
      toolSchemas: const [
        {'type': 'function'},
      ],
      surface: manifest,
      inputsFingerprint: 'inputs',
      modelKey: 'model',
      frozenAt: DateTime.utc(2026, 9, 27),
    );
    final restored = FrozenPrompt.fromJson(wire(prompt.toJson()));
    expect(restored.toJson(), prompt.toJson());
    expect(restored.fingerprint, prompt.fingerprint);
    expect(
      const PromptTiers(stable: 'a', context: '', volatile: 'b').joined,
      'a\n\nb',
    );
  });

  test('prompt fingerprint ignores map insertion order', () {
    const surface = FrozenToolSurfaceManifest(
      tools: [],
      serverTools: [],
      aliases: {},
    );
    final at = DateTime.utc(2026, 9, 27);
    final first = FrozenPrompt(
      systemPrompt: 'a',
      stableChars: 1,
      toolSchemas: const [
        {
          'z': 1,
          'a': {'y': 2, 'x': 3},
        },
      ],
      surface: surface,
      inputsFingerprint: 'i',
      modelKey: 'm',
      frozenAt: at,
    );
    final second = FrozenPrompt(
      systemPrompt: 'a',
      stableChars: 1,
      toolSchemas: const [
        {
          'a': {'x': 3, 'y': 2},
          'z': 1,
        },
      ],
      surface: surface,
      inputsFingerprint: 'i',
      modelKey: 'm',
      frozenAt: at,
    );
    expect(first.fingerprint, second.fingerprint);
  });

  test(
    'kernel outcome distinguishes denial, timeout and hidden diagnostics',
    () {
      ToolExecutionOutcome project(
        AgentCapabilityResult result, {
        AgentCapabilityPurity purity = AgentCapabilityPurity.sideEffecting,
        bool dispatched = true,
      }) => ToolExecutionOutcome.fromKernel(
        KernelInvocationResult(
          kernelName: 'v2_test',
          result: result,
          purity: purity,
          dispatched: dispatched,
        ),
      );
      final ok = project(
        const AgentCapabilityResult(
          data: {'value': 1, 'agent_failure_trace': 'private'},
        ),
      );
      expect(ok.outcome, SessionToolOutcome.ok);
      expect(ok.effect, SessionEffect.executed);
      expect(jsonDecode(ok.content), {'value': 1});
      final denied = project(
        const AgentCapabilityResult(
          data: {'error_type': 'permission_denied'},
          error: 'Permission denied',
        ),
      );
      expect(denied.outcome, SessionToolOutcome.denied);
      expect(denied.effect, SessionEffect.none);
      expect(jsonDecode(denied.content)['error'], 'Permission denied');
      final timeout = project(
        const AgentCapabilityResult(
          data: {'error_type': 'timed_out'},
          error: 'timed out',
        ),
      );
      expect(timeout.outcome, SessionToolOutcome.unknown);
      expect(timeout.effect, SessionEffect.unknown);
      final read = project(
        const AgentCapabilityResult(data: {'value': 1}),
        purity: AgentCapabilityPurity.pureRead,
      );
      expect(read.effect, SessionEffect.none);
    },
  );

  test('todo, settings and learning receipt round trip', () {
    const todo = TodoItem(
      id: '1',
      content: 'Read',
      status: TodoStatus.inProgress,
      parent: '0',
    );
    expect(TodoItem.fromJson(wire(todo.toJson())).toJson(), todo.toJson());
    expect(todo.toJson()['status'], 'in_progress');
    const settings = AgentRuntimeSettings();
    expect(
      AgentRuntimeSettings.fromJson(wire(settings.toJson())).toJson(),
      settings.toJson(),
    );
    expect(settings.copyWith(memoryEnabled: false).memoryEnabled, isFalse);
    const proposal = MemoryProposal(
      target: 'memory',
      operations: [
        {'action': 'replace'},
      ],
      summary: 'Proposed change',
    );
    expect(
      MemoryProposal.fromJson(wire(proposal.toJson())).toJson(),
      proposal.toJson(),
    );
    final receipt = LearningReceipt(
      jobUuid: 'job',
      conversationId: 1,
      turnRunId: 2,
      status: 'completed',
      actions: const [
        LearningAction(
          kind: LearningActionKind.memoryProposalStaged,
          proposalJson: {'action': 'replace'},
          label: 'Review change',
        ),
      ],
      createdAt: DateTime.utc(2026, 9, 27),
    );
    expect(
      LearningReceipt.fromJson(wire(receipt.toJson())).toJson(),
      receipt.toJson(),
    );
  });
}
