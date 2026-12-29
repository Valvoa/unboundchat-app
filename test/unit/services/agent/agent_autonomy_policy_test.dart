// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_external_action_draft.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/agent_private_context.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';

import '../../../helpers/test_database.dart';

const _search = AgentCapabilityDefinition(
  name: 'agent_web_search',
  description: 'Search',
  parameters: {'type': 'object'},
  egress: [
    AgentEgressField(argument: 'query', kind: AgentEgressKind.requestBody),
  ],
  requiredPermissionCategory: AgentPermissionCategory.webSearch,
  purity: AgentCapabilityPurity.sideEffecting,
  costClass: AgentCapabilityCostClass.expensive,
);
const _fetch = AgentCapabilityDefinition(
  name: 'agent_fetch_url',
  description: 'Fetch',
  parameters: {'type': 'object'},
  requiredPermissionCategory: AgentPermissionCategory.urlFetch,
  purity: AgentCapabilityPurity.pureRead,
  costClass: AgentCapabilityCostClass.moderate,
);
const _connector = AgentCapabilityDefinition(
  name: 'agent_connector_execute_gmail_send',
  description: 'Send',
  parameters: {'type': 'object'},
  egress: [
    AgentEgressField(argument: 'body', kind: AgentEgressKind.requestBody),
  ],
  requiredPermissionCategory: AgentPermissionCategory.connectorExternalWrite,
  purity: AgentCapabilityPurity.sideEffecting,
  costClass: AgentCapabilityCostClass.expensive,
);
const _browserSubmit = AgentCapabilityDefinition(
  name: 'agent_browser_execute_submit_draft',
  description: 'Submit',
  parameters: {'type': 'object'},
  egress: [
    AgentEgressField(argument: 'body', kind: AgentEgressKind.requestBody),
  ],
  requiredPermissionCategory: AgentPermissionCategory.browserSubmit,
  purity: AgentCapabilityPurity.sideEffecting,
  costClass: AgentCapabilityCostClass.expensive,
);
const _ocr = AgentCapabilityDefinition(
  name: 'agent_ocr_image',
  description: 'OCR',
  parameters: {'type': 'object'},
  egress: [
    AgentEgressField(argument: 'image', kind: AgentEgressKind.requestBody),
  ],
  requiredPermissionCategory: AgentPermissionCategory.ocrImageExtraction,
  purity: AgentCapabilityPurity.sideEffecting,
  costClass: AgentCapabilityCostClass.moderate,
);
const _delegate = AgentCapabilityDefinition(
  name: 'delegate_task',
  description: 'Delegate',
  parameters: {'type': 'object'},
  egress: [
    AgentEgressField(argument: 'task', kind: AgentEgressKind.delegatedTask),
  ],
  requiredPermissionCategory: AgentPermissionCategory.exportShare,
  purity: AgentCapabilityPurity.sideEffecting,
  costClass: AgentCapabilityCostClass.expensive,
);

void main() {
  test('draft execution without a confirmed bound draft is denied', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final repository = AgentRunRepository(db);
    final service = AgentPermissionService(repository);
    for (final mode in [
      AgentAutonomyMode.semiAutonomous,
      AgentAutonomyMode.fullyAutonomous,
    ]) {
      final run = await repository.createRun(
        query: 'test',
        title: 'test',
        metadata: {
          agentPermissionsMetadataKey: agentPermissionStateForAutonomy(
            mode,
          ).toJson(),
        },
      );
      final result = service.check(
        run: run,
        capability: _connector,
        arguments: const {
          'draft_id': 'missing',
          'confirmation_token': 'invalid',
          'body': 'message',
        },
      );
      expect(result.decision, AgentPermissionDecision.deny);
    }
  });

  test(
    'each mode applies the same decision with and without private taint',
    () async {
      final db = createTestDatabase();
      final repository = AgentRunRepository(db);
      final service = AgentPermissionService(repository);
      addTearDown(db.close);
      for (final mode in AgentAutonomyMode.values) {
        for (final tainted in [false, true]) {
          final run = await repository.createRun(
            query: 'test',
            title: 'test',
            metadata: {
              agentPermissionsMetadataKey: agentPermissionStateForAutonomy(
                mode,
              ).toJson(),
              if (tainted)
                agentPrivateContextMetadataKey: AgentPrivateContextState.empty
                    .merge({
                      AgentPrivateContextSource.history,
                    }, sinceStepIndex: 0)
                    .toJson(),
            },
          );
          final draft = await repository.createExternalActionDraft(
            runId: run.id,
            provider: 'gmail',
            actionType: AgentExternalActionType.emailSend,
            targetSummary: 'recipient',
            riskLevel: AgentExternalActionRiskLevel.high,
            sanitizedPayloadSummary: 'summary',
            expiresAt: DateTime.now().add(const Duration(hours: 1)),
            operationBindingHash: 'a' * 64,
          );
          final confirmed = await repository.confirmExternalActionDraft(
            runId: run.id,
            draftId: draft.id,
            confirmationToken: draft.confirmationToken,
          );
          expect(confirmed.applied, isTrue);
          final current = await repository.getRun(run.id);
          final observed = agentObservedUrlDigest(
            'https://example.test/path?q=1',
          )!;
          final cases = [
            (
              name: 'web search',
              capability: _search,
              args: <String, dynamic>{'query': 'weather'},
              hosts: <String>{},
              digests: <String>{},
              ask: true,
              semi: false,
            ),
            (
              name: 'observed URL',
              capability: _fetch,
              args: <String, dynamic>{'url': 'https://example.test/path?q=1'},
              hosts: <String>{},
              digests: {observed},
              ask: true,
              semi: false,
            ),
            (
              name: 'model URL',
              capability: _fetch,
              args: <String, dynamic>{'url': 'https://new.test/path'},
              hosts: <String>{},
              digests: <String>{},
              ask: true,
              semi: true,
            ),
            (
              name: 'user host',
              capability: _fetch,
              args: <String, dynamic>{'url': 'https://user.test/path'},
              hosts: {'user.test'},
              digests: <String>{},
              ask: true,
              semi: false,
            ),
            (
              name: 'connector draft',
              capability: _connector,
              args: <String, dynamic>{
                'draft_id': draft.id,
                'confirmation_token': draft.confirmationToken,
                'body': 'message',
              },
              hosts: <String>{},
              digests: <String>{},
              ask: true,
              semi: false,
            ),
            (
              name: 'browser draft',
              capability: _browserSubmit,
              args: <String, dynamic>{
                'draft_id': draft.id,
                'confirmation_token': draft.confirmationToken,
                'body': 'form',
              },
              hosts: <String>{},
              digests: <String>{},
              ask: true,
              semi: false,
            ),
            (
              name: 'OCR',
              capability: _ocr,
              args: <String, dynamic>{'image': 'sample'},
              hosts: <String>{},
              digests: <String>{},
              ask: true,
              semi: false,
            ),
            (
              name: 'child',
              capability: _delegate,
              args: <String, dynamic>{'task': 'summarize'},
              hosts: <String>{},
              digests: <String>{},
              ask: true,
              semi: false,
            ),
          ];
          for (final item in cases) {
            final result = service.check(
              run: current,
              capability: item.capability,
              arguments: item.args,
              trustedUrlFetchHosts: item.hosts,
              observedUrlDigests: item.digests,
            );
            final shouldAsk = switch (mode) {
              AgentAutonomyMode.askEveryTime => item.ask,
              AgentAutonomyMode.semiAutonomous => item.semi,
              AgentAutonomyMode.fullyAutonomous => false,
            };
            expect(
              result.decision,
              shouldAsk
                  ? AgentPermissionDecision.needsConfirmation
                  : AgentPermissionDecision.allow,
              reason: '${mode.jsonName} tainted=$tainted ${item.name}',
            );
            if (item.name.contains('URL') && shouldAsk) {
              expect(result.scope, matches(RegExp(r'^[0-9a-f]{64}$')));
            }
          }
        }
      }
    },
  );

  test(
    'only a URL the model built itself is marked model-built on its approval',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final repository = AgentRunRepository(db);
      final service = AgentPermissionService(repository);
      const modelUrl = 'https://made-up.test/report';
      const userUrl = 'https://user.test/report';
      for (final (mode, url, digests, expected) in [
        // Ask every time asks for every URL; only unseen ones are model-built.
        (AgentAutonomyMode.askEveryTime, modelUrl, <String>{}, true),
        (
          AgentAutonomyMode.askEveryTime,
          userUrl,
          {agentObservedUrlDigest(userUrl)!},
          false,
        ),
        // Semi-autonomous only ever asks for an unseen, model-built URL.
        (AgentAutonomyMode.semiAutonomous, modelUrl, <String>{}, true),
      ]) {
        final run = await repository.createRun(
          query: 'test',
          title: 'test',
          metadata: {
            agentPermissionsMetadataKey: agentPermissionStateForAutonomy(
              mode,
            ).toJson(),
          },
        );
        final check = service.check(
          run: run,
          capability: _fetch,
          arguments: {'url': url},
          observedUrlDigests: digests,
        );
        expect(check.decision, AgentPermissionDecision.needsConfirmation);
        await service.requestConfirmation(
          run: run,
          capability: _fetch,
          category: check.category,
          scope: check.scope,
        );
        final preview =
            repository.decodeMetadata(
                  (await repository.getRun(run.id)).metadata,
                )[AgentPermissionService.egressPreviewMetadataKey]
                as Map;
        expect(
          preview['urlProvenance'],
          expected ? agentUrlProvenanceModelBuilt : isNull,
          reason: '${mode.jsonName} $url',
        );
      }
    },
  );

  test('URL digests normalize case, default port and fragment', () {
    expect(
      agentObservedUrlDigest('HTTPS://EXAMPLE.TEST:443/a?q=1#top'),
      agentObservedUrlDigest('https://example.test/a?q=1'),
    );
    expect(
      agentObservedUrlDigest('https://example.test/a?q=2'),
      isNot(agentObservedUrlDigest('https://example.test/a?q=1')),
    );
    expect(
      agentObservedUrlDigest('https://example.test/a%2Fb'),
      isNot(agentObservedUrlDigest('https://example.test/a/b')),
    );
    expect(agentObservedUrlDigest('file:///private'), isNull);
    expect(
      agentObservedUrlDigestsInText(
        List.generate(250, (i) => 'https://example.test/$i').join(' '),
      ),
      hasLength(200),
    );
    expect(
      agentObservedUrlDigestsInPayload({
        'links': List.generate(250, (i) => 'https://example.test/$i'),
      }),
      hasLength(200),
    );
  });

  test('observed URL history keeps the newest 2,000 digests', () {
    final previous = List.generate(
      2000,
      (index) => agentObservedUrlDigest('https://example.test/$index')!,
    );
    final newer = List.generate(
      200,
      (index) => agentObservedUrlDigest('https://new.test/$index')!,
    );
    final merged = mergeAgentObservedUrlDigests(previous, newer);
    expect(merged, hasLength(2000));
    expect(merged.first, previous[200]);
    expect(merged.last, newer.last);
    final repeated = mergeAgentObservedUrlDigests(merged, [previous[200]]);
    expect(repeated, hasLength(2000));
    expect(repeated.last, previous[200]);
  });
}
