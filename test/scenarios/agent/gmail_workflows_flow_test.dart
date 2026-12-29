// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:googleapis/gmail/v1.dart' as google_gmail;
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_email_draft.dart';
import 'package:unboundchat/features/agent/domain/agent_email_draft_provider_action.dart';
import 'package:unboundchat/features/agent/domain/agent_external_action_draft.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/connectors/data/content/connector_content_fetch_models.dart';
import 'package:unboundchat/features/connectors/data/content/connector_content_fetch_service.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_gmail_draft_client.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_gmail_search_client.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_gmail_send_client.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_metadata_repository.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_repository.dart';
import 'package:unboundchat/features/connectors/data/sync/connector_metadata_item_upserter.dart';
import 'package:unboundchat/features/connectors/data/sync/connector_metadata_sync_models.dart';
import 'package:unboundchat/features/connectors/domain/models/connector_models.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/agent/agent_orchestrator_models.dart';
import 'package:unboundchat/services/agent/agent_orchestrator_service.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/background/background_streaming_service.dart'
    show agentRunWaitKind;
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/tools/tool_models.dart';

import '../../helpers/fake_connector_secure_account_store.dart';
import '../../helpers/test_database.dart';
import '../../helpers/test_models.dart';
import 'scoped_egress_approval.dart';

void main() {
  group('Gmail-backed agent workflow scenarios', () {
    late _GmailScenarioContext context;

    setUp(() {
      TestWidgetsFlutterBinding.ensureInitialized();
      context = _GmailScenarioContext.create();
    });

    tearDown(() async {
      await context.dispose();
    });

    test('inbox summary uses cached synthetic metadata only', () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await context.seedThread(
        itemUuid: 'gmail-thread-inbox-1',
        providerItemId: _rawThreadProviderId1,
        subject: 'Synthetic launch thread',
        snippet: 'Synthetic snippet about launch status.',
      );
      await context.seedThread(
        itemUuid: 'gmail-thread-inbox-2',
        providerItemId: _rawThreadProviderId2,
        subject: 'Synthetic invoice thread',
        snippet: 'Synthetic snippet about invoice follow-up.',
      );
      final run = await context.createRun();
      await context.grant(run, AgentPermissionCategory.connectorMetadataRead);
      final kernel = AgentCapabilityKernel(
        [
          AgentListGmailInboxCapability(
            context.connectorRepository,
            context.metadataRepository,
          ),
        ],
        runRepository: context.runRepository,
        permissionService: context.permissionService,
      );

      final result = await kernel.execute(
        AgentCapabilityCall(
          run: run,
          name: 'agent_connector_list_gmail_inbox',
          executionScope: kernel.executionScopeForTier(
            AgentCapabilityTier.agent,
          ),
          arguments: {'mode': 'threads', 'limit': 10},
        ),
      );

      expect(result.hasError, isFalse);
      expect(result.data['provider'], ConnectorProviderType.gmail.storageValue);
      expect(result.data['returned_count'], 2);
      final encoded = jsonEncode(result.data);
      expect(encoded, contains('Synthetic launch thread'));
      expect(encoded, contains('Synthetic invoice thread'));
      expect(encoded, isNot(contains(_rawThreadProviderId1)));
      expect(encoded, isNot(contains(_rawThreadProviderId2)));
      await context.expectAuditAndLogsExclude(run, [
        _rawThreadProviderId1,
        _rawThreadProviderId2,
      ], logs);
    });

    test(
      'thread summary fetches bounded synthetic content without raw audit',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final seeded = await context.seedThread(
          itemUuid: 'gmail-thread-summary',
          providerItemId: _rawThreadProviderId1,
          subject: 'Synthetic summary thread',
        );
        context.contentClient.body = _syntheticThreadBody;
        final run = await context.createRun();
        await context.grant(run, AgentPermissionCategory.connectorContentRead);
        final kernel = AgentCapabilityKernel(
          [AgentFetchConnectorContentCapability(context.contentService)],
          runRepository: context.runRepository,
          permissionService: context.permissionService,
        );

        final result = await kernel.execute(
          AgentCapabilityCall(
            run: run,
            name: 'agent_connector_fetch_content',
            executionScope: kernel.executionScopeForTier(
              AgentCapabilityTier.agent,
            ),
            arguments: {
              'account_id': seeded.account.id,
              'item_uuid': seeded.item.itemUuid,
              'max_chars': 600,
            },
          ),
        );

        expect(result.hasError, isFalse);
        expect(result.data['content_kind'], 'mail_thread');
        expect(result.data['content'], contains('Synthetic decision'));
        expect(context.contentClient.calls, hasLength(1));
        await context.expectAuditAndLogsExclude(run, [
          _rawThreadProviderId1,
          _syntheticThreadBody,
        ], logs);
      },
    );

    test(
      'reply draft stays local and references the selected thread',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final seeded = await context.seedThread(
          itemUuid: 'gmail-thread-reply',
          providerItemId: _rawThreadProviderId1,
        );
        final run = await context.createRun();
        await context.grant(
          run,
          AgentPermissionCategory.workspaceArtifactWrite,
        );
        final kernel = AgentCapabilityKernel(
          [AgentCreateEmailDraftCapability(context.workspaceRepository)],
          runRepository: context.runRepository,
          permissionService: context.permissionService,
        );

        final result = await kernel.execute(
          AgentCapabilityCall(
            run: run,
            name: 'agent_workspace_create_email_draft',
            executionScope: kernel.executionScopeForTier(
              AgentCapabilityTier.agent,
            ),
            arguments: {
              'to': ['recipient@example.test'],
              'subject': 'Synthetic reply',
              'body': 'Thanks, I will send the follow-up by Friday.',
              'reply_thread_id': seeded.item.itemUuid,
              'status': 'ready',
            },
          ),
        );

        expect(result.hasError, isFalse);
        expect(result.data['artifact_type'], 'email_draft');
        final files = await context.workspaceRepository.getFiles(run.id);
        final draft = files.singleWhere(
          (file) => file.fileName == 'email_draft.json',
        );
        expect(draft.extractedText, contains('Thanks, I will send'));
        expect(draft.extractedText, isNot(contains(_rawThreadProviderId1)));
        await context.expectAuditAndLogsExclude(run, [
          _rawThreadProviderId1,
          'recipient@example.test',
          'Thanks, I will send the follow-up by Friday.',
        ], logs);
      },
    );

    test('provider draft executes only after explicit confirmation', () async {
      final run = await context.createRun();
      await context.grantGmailWrite(run);
      final artifact = await context.workspaceRepository.createArtifact(
        run: run,
        fileName: 'email_draft.json',
        content: _emailDraft().toJsonString(),
        mimeType: agentEmailDraftMimeType,
        metadata: _emailDraft().safeMetadata(),
      );
      final kernel = AgentCapabilityKernel(
        [
          AgentDraftGmailDraftCreateCapability(
            context.runRepository,
            context.workspaceRepository,
            context.draftCreateClient,
          ),
          AgentExecuteGmailDraftCreateCapability(
            context.runRepository,
            context.workspaceRepository,
            context.draftCreateClient,
          ),
        ],
        runRepository: context.runRepository,
        permissionService: context.permissionService,
      );
      final args = {
        'account_id': 1,
        'file_id': artifact.syncId ?? artifact.id.toString(),
      };

      final draftResult = await kernel.execute(
        AgentCapabilityCall(
          run: run,
          name: 'agent_connector_draft_gmail_draft_create',
          executionScope: kernel.executionScopeForTier(
            AgentCapabilityTier.agent,
          ),
          arguments: args,
        ),
      );
      expect(draftResult.hasError, isFalse);
      expect(draftResult.data['status'], 'pending_confirmation');
      expect(context.draftCreateClient.createCalls, 0);

      await context.grantGmailWrite(run);
      final unconfirmed = await kernel.execute(
        AgentCapabilityCall(
          run: run,
          name: 'agent_connector_execute_gmail_draft_create',
          executionScope: kernel.executionScopeForTier(
            AgentCapabilityTier.agent,
          ),
          arguments: {
            ...args,
            'draft_id': draftResult.data['draft_id'],
            'confirmation_token': draftResult.data['confirmation_token'],
          },
        ),
      );
      expect(unconfirmed.hasError, isTrue);
      expect(unconfirmed.data['error_type'], 'external_action_invalidStatus');
      expect(context.draftCreateClient.createCalls, 0);

      await context.runRepository.confirmExternalActionDraft(
        runId: run.id,
        draftId: draftResult.data['draft_id']!.toString(),
        confirmationToken: draftResult.data['confirmation_token']!.toString(),
      );
      await context.grantGmailWrite(run);
      final executed = await executeAfterScopedEgressApproval(
        execute: () => kernel.execute(
          AgentCapabilityCall(
            run: run,
            name: 'agent_connector_execute_gmail_draft_create',
            executionScope: kernel.executionScopeForTier(
              AgentCapabilityTier.agent,
            ),
            arguments: {
              ...args,
              'draft_id': draftResult.data['draft_id'],
              'confirmation_token': draftResult.data['confirmation_token'],
            },
          ),
        ),
        runRepository: context.runRepository,
        permissionService: context.permissionService,
        runId: run.id,
        capabilityName: 'agent_connector_execute_gmail_draft_create',
      );

      expect(executed.hasError, isFalse);
      expect(executed.data['status'], 'executed');
      expect(context.draftCreateClient.createCalls, 1);
    });

    test('unconfirmed send is blocked', () async {
      final run = await context.createRun();
      await context.grantGmailWrite(run);
      final artifact = await context.workspaceRepository.createArtifact(
        run: run,
        fileName: 'email_draft.json',
        content: _emailDraft().toJsonString(),
        mimeType: agentEmailDraftMimeType,
        metadata: _emailDraft().safeMetadata(),
      );
      final kernel = AgentCapabilityKernel(
        [
          AgentDraftGmailSendCapability(
            context.runRepository,
            context.workspaceRepository,
            context.sendClient,
          ),
          AgentExecuteGmailSendCapability(
            context.runRepository,
            context.workspaceRepository,
            context.sendClient,
          ),
        ],
        runRepository: context.runRepository,
        permissionService: context.permissionService,
      );
      final args = {
        'account_id': 1,
        'file_id': artifact.syncId ?? artifact.id.toString(),
      };

      final draftResult = await kernel.execute(
        AgentCapabilityCall(
          run: run,
          name: 'agent_connector_draft_gmail_send',
          executionScope: kernel.executionScopeForTier(
            AgentCapabilityTier.agent,
          ),
          arguments: args,
        ),
      );
      await context.grantGmailWrite(run);
      final blocked = await kernel.execute(
        AgentCapabilityCall(
          run: run,
          name: 'agent_connector_execute_gmail_send',
          executionScope: kernel.executionScopeForTier(
            AgentCapabilityTier.agent,
          ),
          arguments: {
            ...args,
            'draft_id': draftResult.data['draft_id'],
            'confirmation_token': draftResult.data['confirmation_token'],
          },
        ),
      );

      expect(blocked.hasError, isTrue);
      expect(blocked.data['error_type'], 'external_action_invalidStatus');
      expect(context.sendClient.sendCalls, 0);
    });

    test(
      'ambiguous recipient or thread search requires explicit selection',
      () async {
        await context.seedAccount();
        context.searchClient.result = GoogleGmailSearchResult(
          hasMore: false,
          items: [
            _searchThreadItem(
              providerItemId: _rawThreadProviderId1,
              subject: 'Synthetic thread A',
            ),
            _searchThreadItem(
              providerItemId: _rawThreadProviderId2,
              subject: 'Synthetic thread B',
            ),
          ],
        );
        final run = await context.createRun();
        await context.grant(run, AgentPermissionCategory.connectorMetadataRead);
        final kernel = AgentCapabilityKernel(
          [
            AgentSearchGmailCapability(
              metadataRepository: context.metadataRepository,
              metadataItemUpserter: context.metadataItemUpserter,
              gmailSearchClient: context.searchClient,
            ),
          ],
          runRepository: context.runRepository,
          permissionService: context.permissionService,
        );

        final result = await kernel.execute(
          AgentCapabilityCall(
            run: run,
            name: 'agent_connector_search_gmail',
            executionScope: kernel.executionScopeForTier(
              AgentCapabilityTier.agent,
            ),
            arguments: {'query': 'synthetic reply target', 'max_results': 10},
          ),
        );

        expect(result.hasError, isFalse);
        expect(result.data['returned_count'], 2);
        expect(result.data['selection_required'], isTrue);
        expect(result.data['selection_guidance'], contains('thread_item_uuid'));
        final encoded = jsonEncode(result.data);
        expect(encoded, isNot(contains(_rawThreadProviderId1)));
        expect(encoded, isNot(contains(_rawThreadProviderId2)));
        expect(encoded, isNot(contains('draft_id')));
        expect(encoded, isNot(contains('confirmation_token')));
      },
    );

    group('an email that may already have been sent', () {
      test('is not sent again until a person confirms', () async {
        context.sendClient.failure = GmailSendErrorType.transientNetwork;
        final agent = await context.startAgent();
        final first = await agent.prepare();
        expect(first.waits, isFalse);
        await agent.execute(first);
        expect(context.sendClient.sendCalls, 1);
        expect(
          (await agent.stored(first)).status,
          AgentExternalActionDraftStatus.outcomeUnknown,
        );

        final second = await agent.prepare();
        if (!second.waits) await agent.execute(second);
        expect(context.sendClient.sendCalls, 1);

        await agent.confirm(second);
        await agent.execute(second);
        expect(context.sendClient.sendCalls, 2);
      });

      for (final autonomy in AgentAutonomyMode.values) {
        test('waits for a person in ${autonomy.name} mode', () async {
          context.sendClient.failure = GmailSendErrorType.transientNetwork;
          final agent = await context.startAgent(autonomy: autonomy);
          final first = await agent.prepare();
          expect(first.waits, autonomy != AgentAutonomyMode.fullyAutonomous);
          expect(first.draft.repeatsUnknownEmailSend, isFalse);
          expect(first.draft.riskLevel, AgentExternalActionRiskLevel.high);
          if (first.waits) await agent.confirm(first);
          await agent.execute(first);

          final second = await agent.prepare();
          expect(second.waits, isTrue);
          expect(second.draft.repeatsUnknownEmailSend, isTrue);
          expect(second.draft.riskLevel, AgentExternalActionRiskLevel.critical);
          expect(context.sendClient.sendCalls, 1);
        });
      }

      test('is remembered in a new run after a restart', () async {
        context.sendClient.failure = GmailSendErrorType.transientNetwork;
        await (await context.startAgent()).send();

        final restarted = await context.startAgent();
        final repeat = await restarted.prepare();
        expect(repeat.waits, isTrue);
        expect(context.sendClient.sendCalls, 1);

        await restarted.confirm(repeat);
        await restarted.execute(repeat);
        expect(context.sendClient.sendCalls, 2);
      });

      test('is remembered when the app stopped during the send', () async {
        final stopped = await context.startAgent();
        final interrupted = await stopped.prepare();
        final claim = await stopped.runs.markExternalActionDraftExecuting(
          runId: stopped.run.id,
          draftId: interrupted.draft.id,
          confirmationToken: interrupted.draft.confirmationToken,
          actionType: AgentExternalActionType.emailSend,
          provider: 'gmail',
        );
        expect(claim.applied, isTrue);

        final repeat = await (await context.startAgent()).prepare();
        expect(repeat.waits, isTrue);
        expect(repeat.draft.repeatsUnknownEmailSend, isTrue);
        expect(context.sendClient.sendCalls, 0);
      });

      test('refuses a repeat that was confirmed before the failure', () async {
        final agent = await context.startAgent();
        final first = await agent.prepare();
        final second = await agent.prepare();
        expect([first.waits, second.waits], [false, false]);
        context.sendClient.failure = GmailSendErrorType.transientNetwork;
        await agent.execute(first);

        final events = _captureGuardEvents();
        final refused = await agent.execute(second);

        expect(context.sendClient.sendCalls, 1);
        expect(refused.data['status'], 'failed');
        expect(refused.data['error_type'], 'external_action_repeatNeedsReview');
        expect(
          refused.data['hint'],
          'Check the provider before preparing it again.',
        );
        expect(
          refused.error,
          'Gmail send failed: the result of an earlier send of this email is '
          'unknown. Nothing was sent now. Check the provider before preparing '
          'it again.',
        );
        expect(refused.data, isNot(contains('outcome_unknown')));
        expect(refused.unknownEffect, isFalse);
        final stored = await agent.stored(second);
        expect(stored.status, AgentExternalActionDraftStatus.confirmed);
        expect(stored.executionStartedAt, isNull);
        expect(events, [
          {
            'runId': '${agent.run.id}',
            'action': 'email_send',
            'state': 'repeat_refused',
            'errorCode': 'outcome_unknown',
          },
        ]);
      });

      test('refuses a repeat while the first send is still running', () async {
        final agent = await context.startAgent();
        final first = await agent.prepare();
        final second = await agent.prepare();
        expect([first.waits, second.waits], [false, false]);
        final started = Completer<void>();
        final release = Completer<void>();
        context.sendClient
          ..failure = GmailSendErrorType.transientNetwork
          ..beforeFailure = () async {
            if (started.isCompleted) return;
            started.complete();
            await release.future;
          };

        final sending = agent.execute(first);
        await started.future;
        final firstWhileOpen = await agent.stored(first);
        final refused = await agent.execute(second);
        final secondWhileOpen = await agent.stored(second);
        final callsWhileOpen = context.sendClient.sendCalls;
        release.complete();
        await sending;

        expect(firstWhileOpen.status, AgentExternalActionDraftStatus.executing);
        expect(callsWhileOpen, 1);
        expect(refused.data['error_type'], 'external_action_repeatNeedsReview');
        expect(
          secondWhileOpen.status,
          AgentExternalActionDraftStatus.confirmed,
        );
        expect(secondWhileOpen.executionStartedAt, isNull);
        expect(context.sendClient.sendCalls, 1);
      });

      test('is not hidden by an email sent to another person', () async {
        const toAnn = AgentEmailDraft(
          to: ['ann@example.test'],
          subject: 'Synthetic subject one',
          body: 'Synthetic shared text.',
          status: AgentEmailDraftStatus.ready,
        );
        final toBob = toAnn.copyWith(
          to: ['bob@example.test'],
          subject: 'Synthetic subject two',
        );
        context.sendClient.failure = GmailSendErrorType.transientNetwork;
        final agent = await context.startAgent(email: toAnn);
        await agent.send();

        context.sendClient.failure = null;
        await agent.writeEmail(toBob);
        final other = await agent.send();
        expect(other.waits, isFalse);
        expect(
          (await agent.stored(other)).status,
          AgentExternalActionDraftStatus.executed,
        );
        expect(context.sendClient.sendCalls, 2);

        await agent.writeEmail(toAnn.copyWith(subject: toBob.subject));
        final repeat = await agent.prepare();
        if (!repeat.waits) await agent.execute(repeat);
        expect(context.sendClient.sendCalls, 2);
        expect(repeat.waits, isTrue);
        expect(repeat.draft.repeatsUnknownEmailSend, isTrue);
      });

      test('is not settled by a confirmed copy to another person', () async {
        const toAnn = AgentEmailDraft(
          to: ['ann@example.test'],
          subject: 'Synthetic subject',
          body: 'Synthetic shared text.',
          status: AgentEmailDraftStatus.ready,
        );
        context.sendClient.failure = GmailSendErrorType.transientNetwork;
        final agent = await context.startAgent(email: toAnn);
        await agent.send();

        context.sendClient.failure = null;
        await agent.writeEmail(toAnn.copyWith(to: ['bob@example.test']));
        final copy = await agent.send();
        expect(copy.waits, isTrue);
        expect(
          (await agent.stored(copy)).status,
          AgentExternalActionDraftStatus.executed,
        );
        expect(context.sendClient.sendCalls, 2);

        await agent.writeEmail(toAnn);
        final repeat = await agent.prepare();
        if (!repeat.waits) await agent.execute(repeat);
        expect(context.sendClient.sendCalls, 2);
        expect(repeat.waits, isTrue);
        expect(repeat.draft.repeatsUnknownEmailSend, isTrue);
      });

      test('is asked about again after a person declined', () async {
        context.sendClient.failure = GmailSendErrorType.transientNetwork;
        final agent = await context.startAgent();
        await agent.send();
        final declined = await agent.prepare();
        await agent.runs.rejectExternalActionDraft(
          runId: agent.run.id,
          draftId: declined.draft.id,
        );
        await declined.result;

        final third = await agent.prepare();
        expect(third.waits, isTrue);
        expect(third.draft.repeatsUnknownEmailSend, isTrue);
        expect(context.sendClient.sendCalls, 1);
      });

      test('is not asked about after the confirmed repeat was sent', () async {
        context.sendClient.failure = GmailSendErrorType.transientNetwork;
        final agent = await context.startAgent();
        await agent.send();
        context.sendClient.failure = null;
        final repeat = await agent.send();
        expect(repeat.waits, isTrue);

        // The sent file is final, so the same content needs a new one.
        await agent.writeEmail(_emailDraft());
        final third = await agent.prepare();
        expect(third.waits, isFalse);
        expect(third.draft.repeatsUnknownEmailSend, isFalse);
      });

      test('is asked about again when the repeat is unknown too', () async {
        context.sendClient.failure = GmailSendErrorType.transientNetwork;
        final agent = await context.startAgent();
        await agent.send();
        await agent.send();
        expect(context.sendClient.sendCalls, 2);

        final third = await agent.prepare();
        expect(third.waits, isTrue);
        expect(third.draft.repeatsUnknownEmailSend, isTrue);
      });

      test('is not sent from an expired card', () async {
        context.sendClient.failure = GmailSendErrorType.transientNetwork;
        final agent = await context.startAgent();
        await agent.send();
        final repeat = await agent.prepare();

        final late = await agent.runs.confirmExternalActionDraft(
          runId: agent.run.id,
          draftId: repeat.draft.id,
          confirmationToken: repeat.draft.confirmationToken,
          now: DateTime.now().add(const Duration(minutes: 11)),
        );
        expect(late.applied, isFalse);
        await repeat.result;
        await agent.execute(repeat);
        expect(context.sendClient.sendCalls, 1);
      });

      test('ends the turn when nobody answers in time', () async {
        context.sendClient.failure = GmailSendErrorType.transientNetwork;
        final time = _ManualTime();
        final agent = await context.startAgent(time: time);
        await agent.send();
        final repeat = await agent.prepare();
        await time.armed();
        time.advanceTo(const Duration(minutes: 9, seconds: 30));
        await time.armed();
        expect((await agent.stored(repeat)).isPending, isTrue);
        expect(repeat.waits, isTrue);

        time.advanceTo(const Duration(minutes: 10));
        final result = await repeat.result.timeout(const Duration(seconds: 5));

        expect(result.data, {
          'status': 'failed',
          'error_type': 'external_action_expired',
        });
        expect(
          result.error,
          'External action failed: external_action_expired. Nobody confirmed '
          'it in time, so it was not carried out. Tell the user that. Do not '
          'say it was done, and do not prepare it again unless the user asks.',
        );
        expect(
          (await agent.stored(repeat)).status,
          AgentExternalActionDraftStatus.expired,
        );
        expect(context.sendClient.sendCalls, 1);
        final run = await agent.runs.getRun(agent.run.id);
        expect(run.status, AgentRunStatus.running);
        expect(
          run.progressLabel,
          isNot(AgentOrchestratorProgress.waitingForFeedback),
        );
        expect(
          agentRunWaitKind(run, agent.runs.decodeMetadata(run.metadata)),
          isNull,
        );
        expect(time.waits.first, const Duration(minutes: 1));
        expect(time.waits.last.inSeconds, inInclusiveRange(1, 30));
        expect(time.active, isEmpty);
      });

      test('ends the turn when the app comes back after the time', () async {
        context.sendClient.failure = GmailSendErrorType.transientNetwork;
        final time = _ManualTime();
        final agent = await context.startAgent(time: time);
        await agent.send();
        final repeat = await agent.prepare();
        await time.armed();

        time.offset = const Duration(minutes: 11);
        await agent.orchestrator.recheckPermissionWaits();

        final result = await repeat.result.timeout(const Duration(seconds: 5));
        expect(result.data['error_type'], 'external_action_expired');
        expect(context.sendClient.sendCalls, 1);
        expect(time.active, isEmpty);
      });

      test('is sent once when confirmed just before the time ends', () async {
        context.sendClient.failure = GmailSendErrorType.transientNetwork;
        final time = _ManualTime();
        final agent = await context.startAgent(time: time);
        await agent.send();
        final repeat = await agent.prepare();
        await time.armed();
        time.advanceTo(const Duration(minutes: 9, seconds: 50));
        await time.armed();
        expect(time.active, hasLength(1));

        await agent.confirm(repeat, now: time.now());
        time.advanceTo(const Duration(minutes: 9, seconds: 55));
        await agent.execute(repeat);

        expect(context.sendClient.sendCalls, 2);
        expect(time.active, isEmpty);
      });

      test('leaves no timer behind when the run is cancelled', () async {
        context.sendClient.failure = GmailSendErrorType.transientNetwork;
        final time = _ManualTime();
        final agent = await context.startAgent(time: time);
        await agent.send();
        final repeat = await agent.prepare();
        await time.armed();
        expect(time.active, hasLength(1));

        agent.token.cancel();
        await expectLater(
          repeat.result,
          throwsA(isA<AgentRunCancelledException>()),
        );
        final checks = time.waits.length;
        await agent.orchestrator.recheckPermissionWaits();
        expect(time.active, isEmpty);
        expect(time.waits, hasLength(checks));
      });

      test('waits in a scheduled run until the run is cancelled', () async {
        context.sendClient.failure = GmailSendErrorType.transientNetwork;
        final agent = await context.startAgent(runType: 'agent_v2_scheduled');
        await agent.send();
        final repeat = await agent.prepare();
        expect(repeat.waits, isTrue);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect((await agent.stored(repeat)).isPending, isTrue);
        expect(context.sendClient.sendCalls, 1);

        agent.token.cancel();
        await expectLater(
          repeat.result,
          throwsA(isA<AgentRunCancelledException>()),
        );
        expect(context.sendClient.sendCalls, 1);
      });

      test('is sent again without a question after a clear refusal', () async {
        context.sendClient.failure = GmailSendErrorType.providerRefused;
        final agent = await context.startAgent();
        final first = await agent.prepare();
        final refused = await agent.execute(first);
        expect(refused.data['error_type'], 'provider_error');
        expect(refused.data, isNot(contains('outcome_unknown')));
        expect(refused.unknownEffect, isFalse);
        expect(
          (await agent.stored(first)).status,
          AgentExternalActionDraftStatus.outcomeUnknown,
        );

        final second = await agent.prepare();
        expect(second.waits, isFalse);
        expect(second.draft.repeatsUnknownEmailSend, isFalse);
      });

      test('stays unknown when a clear refusal cannot be saved', () async {
        context.sendClient.failure = GmailSendErrorType.providerRefused;
        final agent = await context.startAgent();
        final first = await agent.prepare();
        context.sendClient.beforeFailure = () => context.db.customStatement('''
          CREATE TRIGGER refuse_outcome BEFORE UPDATE OF metadata ON agent_runs
          WHEN NEW.metadata LIKE '%emailSendProvenUnsent%'
          BEGIN SELECT RAISE(ABORT, 'refused by test'); END
        ''');
        final result = await agent.execute(first);
        expect(result.data['outcome_unknown'], isTrue);
        expect(result.unknownEffect, isTrue);

        final repeat = await agent.prepare();
        expect(repeat.waits, isTrue);
      });

      for (final (failure, category) in [
        (GmailSendErrorType.notConnected, 'blocked_login'),
        (GmailSendErrorType.scopeMissing, 'scope_missing'),
      ]) {
        test('${failure.name} advises to reconnect, not to repeat', () async {
          context.sendClient.failure = failure;
          final agent = await context.startAgent();
          final result = await agent.execute(await agent.prepare());
          expect(result.data['outcome_unknown'], isTrue);
          expect(
            result.data['hint'],
            'Check the provider before preparing it again.',
          );
          expect(result.data['failure_category'], category);
          expect(result.data['failure_recovery_action'], 'reconnect_account');

          final repeat = await agent.prepare();
          expect(repeat.waits, isTrue);
        });
      }

      test('keeps its content out of stored and reported data', () async {
        const email = AgentEmailDraft(
          to: ['sentinel-to@example.test'],
          cc: ['sentinel-cc@example.test'],
          bcc: ['sentinel-bcc@example.test'],
          subject: 'Sentinel-subject',
          body: 'Sentinel-text',
          status: AgentEmailDraftStatus.ready,
        );
        final events = _captureGuardEvents();
        context.sendClient.failure = GmailSendErrorType.transientNetwork;
        final agent = await context.startAgent(email: email);
        final first = await agent.prepare();
        final sent = await agent.execute(first);
        final repeat = await agent.prepare();
        await agent.confirm(repeat);
        final results = jsonEncode([
          (await first.result).data,
          sent.data,
          (await repeat.result).data,
        ]);
        final metadata = (await agent.runs.getRun(agent.run.id)).metadata!;
        final steps = [
          for (final step in await agent.runs.getSteps(agent.run.id))
            step.toString(),
        ].join();

        for (final text in [results, metadata, steps, jsonEncode(events)]) {
          expect(text.toLowerCase(), isNot(contains('sentinel')));
        }
        final hashes = agentEmailMatchKeys(email).values;
        for (final hash in hashes) {
          expect(metadata, contains(hash));
          expect(results, isNot(contains(hash)));
          expect(steps, isNot(contains(hash)));
        }
        expect(jsonEncode(events), isNot(matches(RegExp('[0-9a-f]{64}'))));
        expect(
          events.where((event) => event['state'] == 'repeat_needs_person'),
          [
            {
              'runId': '${agent.run.id}',
              'action': 'email_send',
              'state': 'repeat_needs_person',
              'errorCode': 'outcome_unknown',
            },
          ],
        );
      });
    });
  });
}

List<Map<String, Object?>> _captureGuardEvents() {
  final events = <Map<String, Object?>>[];
  AppLogger.instance.installBreadcrumbSink((event, {category, type, data}) {
    if (event == 'agent.external_action_guard.observed') {
      events.add(Map.of(data!));
    }
  });
  addTearDown(AppLogger.instance.clearBreadcrumbSink);
  return events;
}

const _rawThreadProviderId1 = 'raw-gmail-thread-provider-id-1';
const _rawThreadProviderId2 = 'raw-gmail-thread-provider-id-2';
const _syntheticThreadBody =
    'Synthetic decision: approve the launch plan.\n'
    'Synthetic task: send the procurement summary by Friday.';

class _GmailScenarioContext {
  _GmailScenarioContext._({
    required this.tempRoot,
    required this.db,
    required this.metadataRepository,
    required this.metadataItemUpserter,
    required this.connectorRepository,
    required this.runRepository,
    required this.workspaceRepository,
    required this.permissionService,
    required this.contentClient,
    required this.contentService,
    required this.searchClient,
    required this.draftCreateClient,
    required this.sendClient,
  });

  final Directory tempRoot;
  final AppDatabase db;
  final ConnectorMetadataRepository metadataRepository;
  final ConnectorMetadataItemUpserter metadataItemUpserter;
  final ConnectorRepositoryImpl connectorRepository;
  final AgentRunRepository runRepository;
  final AgentWorkspaceRepository workspaceRepository;
  final AgentPermissionService permissionService;
  final _FakeGmailContentClient contentClient;
  final ConnectorContentFetchService contentService;
  final _FakeGmailSearchClient searchClient;
  final _RecordingGmailDraftCreateClient draftCreateClient;
  final _RecordingGmailSendClient sendClient;

  static _GmailScenarioContext create() {
    final tempRoot = Directory.systemTemp.createTempSync(
      'gmail_workflow_scenario_',
    );
    AppDirectories.clearCache();
    PathProviderPlatform.instance = _FakePathProviderPlatform(tempRoot.path);
    final db = createTestDatabase();
    final metadataRepository = ConnectorMetadataRepository(db);
    final metadataItemUpserter = ConnectorMetadataItemUpserter(
      metadataRepository: metadataRepository,
      now: () => DateTime.utc(2026, 6, 25, 12),
    );
    final connectorRepository = ConnectorRepositoryImpl(
      db,
      metadata: metadataRepository,
      secureAccountStore: FakeConnectorSecureAccountStore(),
    );
    final contentClient = _FakeGmailContentClient();
    return _GmailScenarioContext._(
      tempRoot: tempRoot,
      db: db,
      metadataRepository: metadataRepository,
      metadataItemUpserter: metadataItemUpserter,
      connectorRepository: connectorRepository,
      runRepository: AgentRunRepository(db),
      workspaceRepository: AgentWorkspaceRepository(db),
      permissionService: AgentPermissionService(AgentRunRepository(db)),
      contentClient: contentClient,
      contentService: ConnectorContentFetchService(
        metadataRepository: metadataRepository,
        clients: [contentClient],
      ),
      searchClient: _FakeGmailSearchClient(),
      draftCreateClient: _RecordingGmailDraftCreateClient(),
      sendClient: _RecordingGmailSendClient(),
    );
  }

  /// A running agent on this database. Nothing in memory is shared with an
  /// earlier one, as after an app restart.
  Future<_EmailAgent> startAgent({
    AgentAutonomyMode autonomy = AgentAutonomyMode.fullyAutonomous,
    String runType = 'agent_v2',
    AgentEmailDraft? email,
    _ManualTime? time,
  }) async {
    final runs = AgentRunRepository(db);
    final run = await runs.createRun(
      query: 'Synthetic Gmail send request',
      title: 'Gmail send',
      runType: runType,
      metadata: {
        agentPermissionsMetadataKey: agentPermissionStateForAutonomy(
          autonomy,
        ).toJson(),
      },
    );
    await runs.updateRun(id: run.id, status: AgentRunStatus.running);
    final agent = _EmailAgent(db, runs, run, sendClient, time);
    addTearDown(agent.token.cancel);
    await agent.writeEmail(email ?? _emailDraft());
    return agent;
  }

  Future<AgentRun> createRun() {
    return runRepository.createRun(
      query: 'Synthetic Gmail workflow request',
      title: 'Gmail workflow',
      runType: 'agent_orchestrator',
    );
  }

  Future<ConnectorAccount> seedAccount() {
    return metadataRepository.upsertAccount(
      accountUuid: 'gmail-account-local',
      provider: ConnectorProviderType.gmail.storageValue,
      providerAccountIdHash: 'gmail-account-hash',
      displayName: 'Gmail Account',
      grantedScopes: const [google_gmail.GmailApi.gmailReadonlyScope],
    );
  }

  Future<_SeededGmailThread> seedThread({
    required String itemUuid,
    required String providerItemId,
    String subject = 'Synthetic Gmail thread',
    String snippet = 'Synthetic Gmail snippet.',
  }) async {
    final account = await seedAccount();
    final item = await metadataRepository.upsertItem(
      itemUuid: itemUuid,
      accountId: account.id,
      provider: ConnectorProviderType.gmail.storageValue,
      itemType: ConnectorItemKind.thread.storageValue,
      providerItemId: providerItemId,
      providerItemIdHash: '$itemUuid-hash',
      title: subject,
      mimeType: 'application/vnd.google.gmail.thread',
      providerCreatedAt: DateTime.utc(2026, 6, 25, 9),
      providerUpdatedAt: DateTime.utc(2026, 6, 25, 10),
      snippet: snippet,
      metadata: const {
        'labelIds': ['INBOX', 'IMPORTANT'],
        'labelCount': 2,
        'messageCount': 2,
        'senderDisplaySummary': 'Synthetic Sender @example.test',
      },
    );
    return _SeededGmailThread(account: account, item: item);
  }

  Future<void> grant(AgentRun run, AgentPermissionCategory category) {
    return permissionService.allowOnceForRun(runId: run.id, category: category);
  }

  Future<void> grantGmailWrite(AgentRun run) async {
    await grant(run, AgentPermissionCategory.workspaceContentRead);
    await grant(run, AgentPermissionCategory.connectorMetadataRead);
    await grant(run, AgentPermissionCategory.connectorExternalWrite);
  }

  Future<void> expectAuditAndLogsExclude(
    AgentRun run,
    List<String> sensitiveValues,
    List<String> logs,
  ) async {
    final steps = await runRepository.getSteps(run.id);
    final persisted = jsonEncode(
      steps
          .map(
            (step) => {
              'input': step.inputJson,
              'output': step.outputJson,
              'error': step.errorMessage,
            },
          )
          .toList(growable: false),
    );
    final logText = logs.join('\n');
    for (final value in sensitiveValues) {
      expect(persisted, isNot(contains(value)));
      expect(logText, isNot(contains(value)));
    }
  }

  Future<void> dispose() async {
    AppLogger.instance.clearSessionSink();
    AppDirectories.clearCache();
    await db.close();
    if (tempRoot.existsSync()) {
      tempRoot.deleteSync(recursive: true);
    }
  }
}

/// Calls the two Gmail send tools through the real kernel and orchestrator.
class _EmailAgent {
  _EmailAgent(
    AppDatabase db,
    this.runs,
    this.run,
    GmailSendClient client,
    _ManualTime? time,
  ) : workspace = AgentWorkspaceRepository(db),
      permissions = AgentPermissionService(runs),
      token = AgentRunCancellationToken(
        runId: run.id,
        syncId: run.syncId!,
        initialMaxToolIterations: 10,
      ) {
    kernel = AgentCapabilityKernel(
      [
        AgentDraftGmailSendCapability(runs, workspace, client),
        AgentExecuteGmailSendCapability(runs, workspace, client),
      ],
      runRepository: runs,
      permissionService: permissions,
    );
    orchestrator = AgentOrchestratorService(
      runRepository: runs,
      permissionClock: time?.now,
      permissionTimer: time?.timer,
    );
  }

  final AgentRunRepository runs;
  final AgentRun run;
  final AgentWorkspaceRepository workspace;
  final AgentPermissionService permissions;
  final AgentRunCancellationToken token;
  late final AgentCapabilityKernel kernel;
  late final AgentOrchestratorService orchestrator;
  late Map<String, Object> _target;

  Future<void> writeEmail(AgentEmailDraft email) async {
    final artifact = await workspace.createArtifact(
      run: run,
      fileName: 'email_draft.json',
      content: email.toJsonString(),
      mimeType: agentEmailDraftMimeType,
      metadata: email.safeMetadata(),
    );
    _target = {
      'account_id': 1,
      'file_id': artifact.syncId ?? artifact.id.toString(),
    };
  }

  /// Returns once the tool answers or its new draft waits for a person.
  Future<_PreparedSend> prepare() async {
    final known = {for (final draft in await _drafts()) draft.id};
    final call = _start('agent_connector_draft_gmail_send', _target);
    final waiting = await _answerOrWait(call, known);
    final draft = (await _drafts()).singleWhere(
      (draft) => !known.contains(draft.id),
    );
    return _PreparedSend(draft, call.result, waits: waiting);
  }

  Future<AgentCapabilityResult> execute(_PreparedSend prepared) async {
    final known = {for (final draft in await _drafts()) draft.id};
    final call = _start('agent_connector_execute_gmail_send', {
      ..._target,
      'draft_id': prepared.draft.id,
      'confirmation_token': prepared.draft.confirmationToken,
    });
    await _answerOrWait(call, known);
    return call.result;
  }

  /// Prepares and sends the email, with a person confirming where needed.
  Future<_PreparedSend> send() async {
    final prepared = await prepare();
    if (prepared.waits) await confirm(prepared);
    await execute(prepared);
    return prepared;
  }

  /// The call the confirmation card makes, then the end of the agent's wait.
  Future<void> confirm(_PreparedSend prepared, {DateTime? now}) async {
    final confirmed = await runs.confirmExternalActionDraft(
      runId: run.id,
      draftId: prepared.draft.id,
      confirmationToken: prepared.draft.confirmationToken,
      now: now,
    );
    expect(confirmed.applied, isTrue);
    expect((await prepared.result).hasError, isFalse);
  }

  Future<AgentExternalActionDraft> stored(_PreparedSend prepared) async =>
      (await _drafts()).singleWhere((draft) => draft.id == prepared.draft.id);

  Future<Map<String, dynamic>> _metadata() async =>
      runs.decodeMetadata((await runs.getRun(run.id)).metadata);

  Future<List<AgentExternalActionDraft>> _drafts() async =>
      AgentExternalActionDraftState.fromRunMetadata(await _metadata()).drafts;

  _AgentToolCall _start(String name, Map<String, Object?> arguments) {
    final call = ToolCall(id: 'call-1', name: name, arguments: arguments);
    return _AgentToolCall(
      orchestrator.runtimeV2Invoke(
        run: run,
        model: testModelGpt4o,
        kernel: kernel,
        scope: AgentCapabilityExecutionScope(
          runtimeTier: AgentCapabilityTier.agent,
          advertisedCapabilityNames: {name},
        ),
        kernelToolCall: call.toJson(),
        token: token,
        trustedUrlFetchHosts: const {},
        pauseContinuation: () => {
          'version': 2,
          'pendingTools': [call.toJson()],
        },
      ),
    );
  }

  /// Grants what the autonomy mode asks for. Only a wait step with a draft
  /// that is still pending counts: every draft is pending for a moment.
  Future<bool> _answerOrWait(_AgentToolCall call, Set<String> known) async {
    final deadline = DateTime.now().add(const Duration(seconds: 20));
    while (!call.answered) {
      if (DateTime.now().isAfter(deadline)) fail('The tool call is stuck');
      final permissionState = AgentPermissionState.fromRunMetadata(
        await _metadata(),
      );
      for (final request in permissionState.pendingRequests) {
        await permissions.allowOnceForRun(
          runId: run.id,
          category: request.category,
          scope: request.scope,
        );
      }
      final steps = await runs.getSteps(run.id);
      final waits =
          steps.isNotEmpty &&
          steps.last.title == AgentOrchestratorProgress.waitingForFeedback &&
          steps.last.status == AgentRunStepStatus.running;
      if (waits &&
          (await _drafts()).any(
            (draft) => draft.isPending && !known.contains(draft.id),
          )) {
        return true;
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    return false;
  }
}

/// The clock and timers of the agent's waits, moved forward by the test.
class _ManualTime {
  Duration offset = Duration.zero;
  final waits = <Duration>[];
  final _timers = <(Timer, void Function())>[];

  DateTime now() => DateTime.now().add(offset);

  Timer timer(Duration wait, void Function() callback) {
    // Never due by itself: only [advanceTo] runs the callback.
    final timer = Timer(const Duration(days: 1), () {});
    addTearDown(timer.cancel);
    waits.add(wait);
    _timers.add((timer, callback));
    return timer;
  }

  Iterable<(Timer, void Function())> get active =>
      _timers.where((entry) => entry.$1.isActive);

  /// Returns once a timer runs, or after two seconds without one.
  Future<void> armed() async {
    for (var i = 0; i < 400 && active.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  void advanceTo(Duration value) {
    offset = value;
    for (final (timer, callback) in active.toList()) {
      timer.cancel();
      callback();
    }
  }
}

class _AgentToolCall {
  _AgentToolCall(this.result) {
    result.then<void>((_) => answered = true, onError: (_) => answered = true);
  }

  final Future<AgentCapabilityResult> result;
  bool answered = false;
}

class _PreparedSend {
  const _PreparedSend(this.draft, this.result, {required this.waits});

  final AgentExternalActionDraft draft;
  final Future<AgentCapabilityResult> result;
  final bool waits;
}

class _SeededGmailThread {
  const _SeededGmailThread({required this.account, required this.item});

  final ConnectorAccount account;
  final ConnectorItem item;
}

class _FakeGmailContentClient implements ConnectorContentProviderClient {
  final calls = <ConnectorContentProviderRequest>[];
  String body = _syntheticThreadBody;

  @override
  ConnectorProviderType get provider => ConnectorProviderType.gmail;

  @override
  Set<ConnectorItemKind> get supportedItemKinds => const {
    ConnectorItemKind.message,
    ConnectorItemKind.thread,
  };

  @override
  Future<ConnectorContentFetchResult> fetchContent(
    ConnectorContentProviderRequest request,
  ) async {
    calls.add(request);
    return ConnectorMailThreadContentResult(
      provider: ConnectorProviderType.gmail,
      itemKind: request.itemKind,
      body: body,
      messageCount: 2,
      byteCount: utf8.encode(body).length,
      returnedChars: body.length,
      totalChars: body.length,
      truncated: false,
    );
  }
}

class _FakeGmailSearchClient implements GoogleGmailSearchClient {
  final requests = <GoogleGmailSearchRequest>[];
  GoogleGmailSearchResult result = const GoogleGmailSearchResult(
    items: [],
    hasMore: false,
  );

  @override
  Future<GoogleGmailSearchResult> search(
    GoogleGmailSearchRequest request,
  ) async {
    requests.add(request);
    return result;
  }
}

class _RecordingGmailDraftCreateClient implements GmailDraftCreateClient {
  int createCalls = 0;

  @override
  Future<GmailDraftCreateValidationResult> validateCreateDraft(
    GmailDraftCreateRequest request,
  ) async {
    return const GmailDraftCreateValidationResult.ok();
  }

  @override
  Future<GmailDraftCreateResult> createDraft(
    GmailDraftCreateRequest request, {
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    createCalls += 1;
    return GmailDraftCreateResult.ok({
      'status': 'executed',
      'action_type': 'gmail_draft_create',
      'provider': ConnectorProviderType.gmail.storageValue,
      'account_id': request.accountId,
      'recipient_count': request.draft.recipientCount,
      'attachment_count': request.draft.attachmentCount,
      'content_char_count': request.draft.body.length,
      'draft_status': AgentEmailDraftStatus.providerDraftCreated.jsonName,
    });
  }
}

class _RecordingGmailSendClient implements GmailSendClient {
  int sendCalls = 0;
  GmailSendErrorType? failure;
  Future<void> Function()? beforeFailure;

  @override
  Future<GmailSendValidationResult> validateSend(
    GmailSendRequest request,
  ) async {
    return const GmailSendValidationResult.ok();
  }

  @override
  Future<GmailSendResult> send(
    GmailSendRequest request, {
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    sendCalls += 1;
    if (failure case final failure?) {
      await beforeFailure?.call();
      return GmailSendResult.failed(failure);
    }
    return GmailSendResult.ok({
      'status': 'executed',
      'action_type': 'gmail_send',
      'provider': ConnectorProviderType.gmail.storageValue,
      'account_id': request.accountId,
      'recipient_count': request.draft.recipientCount,
      'attachment_count': request.draft.attachmentCount,
      'content_char_count': request.draft.body.length,
      'draft_status': AgentEmailDraftStatus.sent.jsonName,
    });
  }
}

class _FakePathProviderPlatform extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _FakePathProviderPlatform(this.root);

  final String root;

  String _ensure(String name) {
    final directory = Directory(p.join(root, name));
    if (!directory.existsSync()) {
      directory.createSync(recursive: true);
    }
    return directory.path;
  }

  @override
  Future<String?> getTemporaryPath() async => _ensure('tmp');

  @override
  Future<String?> getApplicationSupportPath() async => _ensure('support');

  @override
  Future<String?> getApplicationDocumentsPath() async => _ensure('docs');

  @override
  Future<String?> getApplicationCachePath() async => _ensure('cache');
}

AgentEmailDraft _emailDraft() {
  return const AgentEmailDraft(
    to: ['recipient@example.test'],
    subject: 'Synthetic draft subject',
    body: 'Synthetic draft body for provider confirmation.',
    status: AgentEmailDraftStatus.ready,
  );
}

ConnectorMetadataSyncItem _searchThreadItem({
  required String providerItemId,
  required String subject,
}) {
  return ConnectorMetadataSyncItem(
    kind: ConnectorItemKind.thread,
    providerItemId: providerItemId,
    title: subject,
    mimeType: 'application/vnd.google.gmail.thread',
    providerCreatedAt: DateTime.utc(2026, 6, 25, 8),
    providerUpdatedAt: DateTime.utc(2026, 6, 25, 9),
    snippet: 'Synthetic ambiguous thread snippet.',
    stableHashSource: '$providerItemId:stable',
    versionToken: '$providerItemId-history',
    metadata: const {
      'labelIds': ['INBOX'],
      'labelCount': 1,
      'messageCount': 2,
      'senderDisplaySummary': 'Synthetic Sender @example.test',
    },
  );
}
