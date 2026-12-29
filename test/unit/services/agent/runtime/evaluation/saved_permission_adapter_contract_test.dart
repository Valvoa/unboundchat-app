// SPDX-License-Identifier: MIT
// Isolated synthetic adapter contract through the real resume/store/finalizer.
// Native permission/facade reconstruction is qualified in the companion test.

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_dispatcher.dart';
import 'package:unboundchat/services/agent/runtime/loop/turn_resume.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_result_budget.dart';
import 'package:unboundchat/services/agent/runtime/web/web_extractor.dart';
import 'package:unboundchat/services/tools/public_url_fetch_transport.dart';
import 'package:unboundchat/services/privacy/ai_transfer_client_admission.dart';

import '../../../../../helpers/research_evaluation/evaluation_task.dart';
import '../../../../../helpers/research_evaluation/research_evaluation_harness.dart';

class _NoFetch extends PublicUrlFetchTransport {
  @override
  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) async => throw StateError('contract_transport_must_not_dispatch');
}

class _Gateway extends Fake implements RuntimeCapabilityGateway {
  @override
  Future<void> recordSearchSourceUrls(
    RuntimeTurnScope turn,
    Iterable<String> urls,
  ) async {}

  _Gateway(this.failure, {this.failAt = 1});
  final int failAt;
  final AiTransferAdmissionFailure? failure;
  int calls = 0;
  @override
  AgentCapabilityDefinition? definition(String name) =>
      const AgentCapabilityDefinition(
        name: 'v2_web_extract_url',
        description: 'Synthetic pure-read contract',
        parameters: {},
        purity: AgentCapabilityPurity.pureRead,
        requiredPermissionCategory: AgentPermissionCategory.urlFetch,
        costClass: AgentCapabilityCostClass.cheap,
      );
  @override
  Future<KernelInvocationResult> invoke(KernelInvocationRequest request) async {
    calls++;
    return KernelInvocationResult(
      kernelName: request.kernelName,
      result: failure == null || calls != failAt
          ? AgentCapabilityResult.ok({'fixture': true})
          : AgentCapabilityResult(
              data: const {},
              error: 'Actual controlled privacy refusal',
              admissionFailure: failure,
            ),
      purity: AgentCapabilityPurity.pureRead,
      dispatched: false,
    );
  }
}

class _Adapter extends Fake implements ToolAdapter {
  _Adapter(this.outcome, {this.laterRefusal = false, this.throwAfter = false});
  final bool throwAfter;
  final bool laterRefusal;
  @override
  Future<ToolExecutionOutcome> execute(ToolInvocationContext ctx) async =>
      outcome;
  final ToolExecutionOutcome outcome;
  @override
  Future<ToolExecutionOutcome> completeAfterRestart(
    ToolInvocationContext ctx, {
    required int pausedInvocationIndex,
    required KernelInvocationResult pausedResult,
    required List<Map<String, Object?>> earlierInvocationResults,
  }) async {
    if (laterRefusal) {
      await ctx.kernel.call('v2_web_extract_url', {
        'url': 'https://fixture.example/second',
      });
    }
    if (throwAfter) throw StateError("controlled_adapter_assembly_failure");
    return outcome;
  }
}

class _Registry extends Fake implements ToolRegistry {
  _Registry(this.value);
  final ToolAdapter value;
  @override
  ToolAdapter? adapter(String id) => value;
}

RuntimeTurnScope _scope(
  RuntimeTurnScope s,
  ToolSurface surface,
  AgentSessionRecord session,
) => RuntimeTurnScope(
  run: s.run,
  session: session,
  kind: s.kind,
  model: s.model,
  workspace: s.workspace,
  token: s.token,
  surface: surface,
  skillLedger: s.skillLedger,
  skillViews: s.skillViews,
  memoryApplier: s.memoryApplier,
  trustedUrlFetchHosts: s.trustedUrlFetchHosts,
  attended: s.attended,
  skillActor: s.skillActor,
  userRequestedSkillEdit: s.userRequestedSkillEdit,
  privateChat: s.privateChat,
  projectId: s.projectId,
  settings: s.settings,
);

void main() {
  for (final mode in [
    'budget',
    'paused-refusal',
    'cumulative',
    'later-refusal',
    'later-throw-refusal',
    'unrelated-throw',
  ]) {
    final refusal = mode == 'paused-refusal';
    final cumulative = mode == 'cumulative';
    final laterRefusal =
        mode == 'later-refusal' || mode == 'later-throw-refusal';
    final throwAfter =
        mode == 'later-throw-refusal' || mode == 'unrelated-throw';
    test('resume adapter contract $mode', () async {
      final h = await ResearchEvaluationHarness.create(
        runId: 'adapter-contract-only',
        webExtractorFactory: (spill) =>
            WebExtractor(transport: _NoFetch(), spillWriter: spill),
        chatSettings: AgentChatSettings(
          autonomy: AgentAutonomyMode.askEveryTime,
        ),
        reasoner: (_) async => {
          'content': '',
          'complete': false,
          'tool_calls': [
            {
              'id': 'contract-call',
              'name': 'web_extract',
              'arguments_json': '{"urls":["https://fixture.example/document"]}',
            },
            if (cumulative)
              {
                'id': 'contract-second',
                'name': 'web_extract',
                'arguments_json': '{"urls":["https://fixture.example/second"]}',
              },
          ],
          'usage': {
            'input_tokens': 1,
            'output_tokens': 1,
            'cached_input_tokens': 0,
          },
        },
      );
      try {
        final chat = await h.createChat();
        await h.facade.send(
          RuntimeSendRequest(
            conversationId: chat,
            isNewConversation: false,
            text: 'Controlled fixture.',
            model: EvaluationTask.fromJson({
              'version': 1,
              'id': 'contract',
              'question': 'Fixture',
            }).model,
            identity: h.db.localDataIdentity,
          ),
        );
        final deadline = DateTime.now().add(const Duration(seconds: 3));
        int? id;
        while (true) {
          id = (await h.sessions.getChatSession(chat))?.activeTurnRunId;
          if (id != null && await h.runs.pauses.get(id) != null) break;
          if (DateTime.now().isAfter(deadline)) {
            throw StateError('native_pause_missing');
          }
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        final pause = (await h.runs.pauses.get(id))!;
        final nativeScope = h.contexts.lookup(id)!;
        final session = (await h.sessions.getChatSession(chat))!;
        final spec = RuntimeToolSpec(
          name: 'web_extract',
          functionSchema: nativeScope.surface
              .resolve('web_extract')!
              .functionSchema,
          binding: const KernelAdapterBinding('web_extract'),
          parallelClass: ToolParallelClass.parallelSafe,
          effectClass: ToolEffectClass.readOnly,
          kernelNames: const {'v2_web_extract_url'},
          familyId: 'synthetic-contract',
          untrustedOutput: true,
          // The model-facing cap now includes the external-content warning.
          // Leave room for that boundary and the saved-output reference.
          resultSpillChars: cumulative ? 100000 : 2000,
        );
        final scope = _scope(
          nativeScope,
          ToolSurface(tools: [spec], serverTools: const [], aliases: const {}),
          session,
        );
        var consumed = 0;
        String? projected;
        final image = SessionImagePart(
          file: WorkspaceFileRef(
            fileUuid: 'synthetic-image-identity',
            path: WorkspacePath.parse('/chat/fixture.png'),
            revision: 1,
          ),
          mimeType: 'image/png',
        );
        final outcome = ToolExecutionOutcome(
          content: 'Ordinary fixture text. ' * 200,
          images: [image],
          outcome: SessionToolOutcome.ok,
          effect: SessionEffect.none,
          display: const {'durationMs': 7, 'fixture': 'preserved'},
          onResultConsumed: (text) async {
            consumed++;
            projected = text;
          },
        );
        final gateway = _Gateway(
          refusal || laterRefusal
              ? AiTransferAdmissionFailure.contextChanged
              : null,
          failAt: laterRefusal ? 2 : 1,
        );
        final dispatcher = RuntimeToolDispatcherImpl(
          registry: _Registry(
            _Adapter(
              outcome,
              laterRefusal: laterRefusal,
              throwAfter: throwAfter,
            ),
          ),
          gateway: gateway,
          store: h.sessions,
          files: h.files,
          budget: ToolResultBudget(turnBudgetChars: cumulative ? 8000 : 200000),
        );
        final resume = RuntimeTurnResume(
          store: h.sessions,
          gateway: gateway,
          dispatcher: dispatcher,
        );
        final ticket = RuntimeV2ResumeTicket(
          run: scope.run,
          pause: pause,
          continuation: pause.continuation!,
          token: scope.token,
          model: scope.model,
          service: h.model,
        );
        if (refusal || laterRefusal) {
          await expectLater(
            resume.resumeParked(scope, ticket),
            throwsA(isA<AiTransferAdmissionException>()),
          );
        } else if (throwAfter) {
          await expectLater(
            resume.resumeParked(scope, ticket),
            throwsA(isA<StateError>()),
          );
        } else {
          expect(await resume.resumeParked(scope, ticket), true);
        }
        if (throwAfter) {
          expect(gateway.calls, laterRefusal ? 2 : 1);
          expect(consumed, 0);
          expect(
            (await h.sessions.activeMessages(
              session.id,
            )).where((r) => r.role == SessionRole.tool),
            isEmpty,
          );
          expect(h.model.requests, hasLength(1));
          return;
        }
        expect(gateway.calls, laterRefusal ? 2 : 1);
        expect(consumed, cumulative ? 2 : 1);
        expect(projected, contains('Full output'));
        expect(projected!.length, lessThan(outcome.content.length));
        final rows = await h.sessions.activeMessages(session.id);
        final tools = rows.where((r) => r.role == SessionRole.tool).toList();
        expect(tools, hasLength(cumulative ? 2 : 1));
        final modelTextLengths = tools.map(
          (row) => row.content.whereType<SessionTextPart>().fold(
            0,
            (length, part) => length + part.text.length,
          ),
        );
        expect(
          modelTextLengths.fold(0, (length, value) => length + value),
          lessThanOrEqualTo(cumulative ? 8000 : 200000),
        );
        expect(
          modelTextLengths,
          everyElement(lessThanOrEqualTo(spec.resultSpillChars!)),
        );
        final tool = tools.last;
        if (cumulative) {
          expect(
            (tools.first.content.first as SessionTextPart).text,
            isNot(contains('Full output')),
          );
        }
        expect(
          (tool.content.first as SessionTextPart).text,
          contains(projected!),
        );
        expect(
          tool.content.whereType<SessionImagePart>().single.toJson(),
          image.toJson(),
        );
        expect(tool.display.durationMs, 7);
        expect(tool.display.extra['fixture'], 'preserved');
        expect(
          tool.display.outcome,
          refusal || laterRefusal
              ? SessionToolOutcome.error
              : SessionToolOutcome.ok,
        );
        if (refusal || laterRefusal) {
          expect(
            tool.display.extra['privacyAdmissionFailure'],
            'contextChanged',
          );
        }
        expect(
          h.model.requests,
          hasLength(1),
        ); // No second physical MAIN in this isolated seam.
      } finally {
        await h.close();
        expect(h.isRetired, true);
      }
    });
  }
}
