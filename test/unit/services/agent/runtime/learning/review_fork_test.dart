// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart' show Value;
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/privacy/ai_transfer_client_admission.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart' show AgentRunStatus;
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';

import 'package:unboundchat/features/agent/domain/runtime/runtime_settings.dart';

import 'learning_rig.dart';

void main() {
  for (final blocked in [false, true]) {
    test(
      'review ${blocked ? 'consent refusal' : 'model failure'} reports stable terminal reason',
      () async {
        final rig = await LearningRig.create();
        rig.model.live.add((_) => text('Synthetic answer.'));
        final parent = await rig.liveTurn('Synthetic question.');
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        rig.model.reviewFallback = (_) {
          if (blocked) {
            throw const AiTransferAdmissionException(
              AiTransferAdmissionFailure.permissionRequired,
            );
          }
          throw StateError('PRIVATE_REVIEW_CANARY');
        };
        await rig.coordinator.onTurnFinished(
          turn: parent.scope,
          outcome: parent.withTriggers(skills: true),
          prompt: parent.prompt,
        );
        await rig.coordinator.idle();
        final job = await rig.onlyJob();
        expect(job.status, 'failed');
        final terminal = logs.singleWhere(
          (line) => line.contains(
            'event=agent.runtime_learning_job.${blocked ? 'blocked' : 'failed'}',
          ),
        );
        expect(
          terminal,
          contains('reason=${blocked ? 'consent_blocked' : 'model_failed'}'),
        );
        expect(terminal, contains('errorCode=${job.errorCode}'));
        expect(terminal, isNot(contains('errorCode=unknown_general')));
        if (blocked) {
          expect(job.errorCode, 'ai_transfer_permission_required');
          expect(
            logs.join(),
            isNot(contains('event=agent.runtime_learning_job.failed')),
          );
        }
        expect(terminal, contains('elapsedMs='));
        expect(logs.join(), isNot(contains('PRIVATE_REVIEW_CANARY')));
      },
    );
  }

  test("the fork sends the parent's exact prompt and tool bytes on the same "
      'model, with the parent rows as its prefix', () async {
    final rig = await LearningRig.create();
    rig.model.live.add((_) => text('Here is the answer.'));
    final parent = await rig.liveTurn('Research the topic');
    rig.model.review.add((_) => text('Nothing to save.'));

    await rig.coordinator.onTurnFinished(
      turn: parent.scope,
      outcome: parent.withTriggers(skills: true),
      prompt: parent.prompt,
    );
    await rig.coordinator.idle();

    final live = rig.model.liveRequests.single;
    final review = rig.model.reviewRequests.single;
    expect(review.modelId, live.modelId);
    expect(review.system, live.system);
    expect(review.system, parent.prompt.systemPrompt);
    expect(jsonEncode(review.tools), jsonEncode(live.tools));
    expect(jsonEncode(review.tools), jsonEncode(parent.prompt.toolSchemas));
    final liveBytes = [
      for (final message in live.messages) jsonEncode(message.toJson()),
    ];
    final reviewBytes = [
      for (final message in review.messages) jsonEncode(message.toJson()),
    ];
    // The parent's whole request is a byte-identical prefix of the fork's.
    expect(reviewBytes.take(liveBytes.length), liveBytes);
    expect(review.messages, hasLength(live.messages.length + 2));
    expect(
      review.messages[live.messages.length].content,
      'Here is the answer.',
    );
    expect(review.lastUser, startsWith('Review the conversation above'));
    expect(
      review.lastUser,
      endsWith(
        'You can only call skill management tools. Other tools will be '
        'denied at runtime — do not attempt them.',
      ),
    );
  });

  test('the job row is persisted and started before the fork runs', () async {
    final rig = await LearningRig.create();
    rig.model.live.add((_) => text('Answer.'));
    final parent = await rig.liveTurn('Hello');
    AgentLearningJob? atFirstReviewCall;
    rig.model.review.add((_) async {
      atFirstReviewCall = (await rig.allJobs()).single;
      return text('Nothing to save.');
    });

    await rig.coordinator.onTurnFinished(
      turn: parent.scope,
      outcome: parent.withTriggers(skills: true),
      prompt: parent.prompt,
    );
    // The fork is detached; the row already exists when the call returns.
    final right = await rig.onlyJob();
    final lastSeq = (await rig.sessions.lastActive(parent.scope.session.id))!;
    expect(right.status, anyOf('pending', 'running'));
    expect(right.kind, 'skillReview');
    expect(right.snapshotThroughSeq, lastSeq.seq);
    expect(right.modelKey, rigModel.uniqueKey);
    expect(right.turnRunId, parent.scope.run.id);

    await rig.coordinator.idle();
    expect(atFirstReviewCall, isNotNull);
    expect(atFirstReviewCall!.status, 'running');
    expect(atFirstReviewCall!.attempts, 1);
    final done = await rig.onlyJob();
    expect(done.status, 'completed');
    expect(done.reviewRunId, isNotNull);
    final reviewRun = await rig.runs.getRun(done.reviewRunId!);
    expect(reviewRun.runType, 'agent_v2_review');
    expect(reviewRun.parentRunId, parent.scope.run.id);
    expect(reviewRun.status, AgentRunStatus.completed);
    expect(rig.gateway.registered, contains(reviewRun.id));
  });

  test('a skills-only review may not call memory or write tools', () async {
    final rig = await LearningRig.create();
    rig.model.live.add((_) => text('Answer.'));
    final parent = await rig.liveTurn('Hello');
    rig.model.review
      ..add((_) => toolCall('write_file', {'path': '/chat/x', 'content': 'y'}))
      ..add(
        (_) => toolCall('memory', {
          'action': 'add',
          'target': 'memory',
          'content': 'fact',
        }),
      )
      ..add((_) => toolCall('read_file', {'path': '/chat/notes.md'}))
      ..add((_) => text('Nothing to save.'));

    await rig.coordinator.onTurnFinished(
      turn: parent.scope,
      outcome: parent.withTriggers(skills: true),
      prompt: parent.prompt,
    );
    await rig.coordinator.idle();

    expect(rig.gateway.invoked, isNot(contains('v2_write_file')));
    expect(rig.gateway.invoked, isNot(contains('v2_memory')));
    expect(rig.gateway.invoked, contains('v2_read_file'));
    expect((await rig.memory.loadState()).memoryEntries, isEmpty);
    final reviewRun = await rig.runs.getRun((await rig.onlyJob()).reviewRunId!);
    final reviewSession = await rig.sessions.getSessionByUuid(
      rig.runs.decodeMetadata(reviewRun.metadata)['sessionUuid'] as String,
    );
    final reviewRows = await rig.sessions.messagesForRun(
      reviewSession!.id,
      reviewRun.id,
    );
    final denial = reviewRows.firstWhere(
      (row) => row.role == SessionRole.tool && row.toolName == 'write_file',
    );
    expect(
      (denial.content.single as SessionTextPart).text,
      contains('Background review denied non-whitelisted tool: write_file.'),
    );
    expect(
      (denial.content.single as SessionTextPart).text,
      contains('Do not retry write_file.'),
    );
    // Advertising is untouched: every request still carries every tool.
    final names = [
      for (final tool in rig.model.reviewRequests.last.tools!)
        (tool['function'] as Map)['name'],
    ];
    expect(names, containsAll(['memory', 'write_file', 'skill_manage']));
  });

  test('a memory review may call the memory tool', () async {
    final rig = await LearningRig.create();
    rig.model.live.add((_) => text('Answer.'));
    final parent = await rig.liveTurn('I live in Zagreb.');
    rig.model.review
      ..add(
        (_) => toolCall('memory', {
          'action': 'add',
          'target': 'user',
          'content': 'Lives in Zagreb.',
        }),
      )
      ..add((_) => text('Saved.'));

    await rig.coordinator.onTurnFinished(
      turn: parent.scope,
      outcome: parent.withTriggers(memory: true),
      prompt: parent.prompt,
    );
    await rig.coordinator.idle();

    expect(
      rig.model.reviewRequests.first.lastUser,
      contains('memory and skill management tools'),
    );
    expect(rig.gateway.invoked, contains('v2_memory'));
    expect((await rig.memory.loadState()).userEntries, ['Lives in Zagreb.']);
    expect((await rig.onlyJob()).kind, 'memoryReview');
  });

  test('a review stops after 16 iterations', () async {
    final rig = await LearningRig.create();
    rig.model.live.add((_) => text('Answer.'));
    final parent = await rig.liveTurn('Hello');
    rig.model.reviewFallback = (_) => toolCall('skills_list', {});

    await rig.coordinator.onTurnFinished(
      turn: parent.scope,
      outcome: parent.withTriggers(skills: true),
      prompt: parent.prompt,
    );
    await rig.coordinator.idle();

    expect(rig.model.reviewRequests, hasLength(16));
    final job = await rig.onlyJob();
    expect(job.status, 'completed');
    expect(jsonDecode(job.resultJson!)['stopReason'], 'iterationCapNoSummary');
  });

  test(
    'a new live turn cancels the running review and it is not retried',
    () async {
      final rig = await LearningRig.create();
      rig.model.live.add((_) => text('Answer.'));
      final parent = await rig.liveTurn('Hello');
      final entered = Completer<void>();
      final gate = Completer<void>();
      rig.model.review.add((_) async {
        entered.complete();
        await gate.future;
        return toolCall('skills_list', {});
      });

      await rig.coordinator.onTurnFinished(
        turn: parent.scope,
        outcome: parent.withTriggers(skills: true),
        prompt: parent.prompt,
      );
      await entered.future;
      await rig.coordinator.cancelForConversation(rig.conversationId);
      expect((await rig.onlyJob()).status, 'cancelled');
      gate.complete();
      await rig.coordinator.idle();

      final job = await rig.onlyJob();
      expect(job.status, 'cancelled');
      expect(rig.model.reviewRequests, hasLength(1));
      expect(rig.gateway.invoked, isNot(contains('v2_skills_list')));
      final reviewRun = await rig.runs.getRun(job.reviewRunId!);
      expect(reviewRun.status, AgentRunStatus.cancelled);

      await rig.buildCoordinator().resumePendingJobs();
      expect(rig.model.reviewRequests, hasLength(1));
    },
  );

  for (final disableAfterStartup in [false, true]) {
    test(
      'disabled background learning skips recovery (late=$disableAfterStartup)',
      () async {
        final rig = await LearningRig.create();
        rig.model.live.add((_) => text('Answer.'));
        final parent = await rig.liveTurn('Hello');
        final job = await rig.jobs.insertPending(
          kind: 'skillReview',
          conversationId: rig.conversationId,
          sessionId: parent.scope.session.id,
          turnRunId: parent.scope.run.id,
          modelKey: rigModel.uniqueKey,
          reviewSkills: true,
        );
        await rig.jobs.writeResult(job.id, {
          'actions': [
            {'kind': 'memoryAdded', 'label': 'Synthetic earlier action'},
            {'kind': 'memoryAdded', 'label': 'Synthetic resolved action'},
          ],
          'skillBase': {'earlier-skill': 1},
          'resolved': [1],
        });
        final startup = Completer<void>();
        final coordinator = rig.buildCoordinator(
          startupSettled: () => startup.future,
        );
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        if (!disableAfterStartup) {
          rig.settings = const AgentRuntimeSettings(
            backgroundLearningEnabled: false,
          );
        }
        await coordinator.resumePendingJobs();
        await pumpEventQueue();
        rig.settings = const AgentRuntimeSettings(
          backgroundLearningEnabled: false,
        );
        startup.complete();
        await coordinator.idle();
        final skipped = await rig.jobs.byId(job.id);
        expect(skipped.status, 'skipped');
        final saved = rig.jobs.decodeResult(skipped);
        expect(saved['actions'], hasLength(2));
        expect(saved['skillBase'], {'earlier-skill': 1});
        expect(saved['resolved'], [1]);
        expect(rig.model.reviewRequests, isEmpty);
        expect(
          lines.join('\n'),
          contains('agent.runtime_learning_job.blocked'),
        );
        expect(lines.join('\n'), contains('reason=learning_disabled'));
      },
    );
  }

  test('a restart retries an interrupted job once, then gives up', () async {
    final rig = await LearningRig.create();
    rig.model.live.add((_) => text('Answer.'));
    final parent = await rig.liveTurn('Hello');
    final last = await rig.sessions.lastActive(parent.scope.session.id);
    Future<AgentLearningJob> interrupted(int attempts) => rig.jobs
        .insertPending(
          kind: 'skillReview',
          conversationId: rig.conversationId,
          sessionId: parent.scope.session.id,
          turnRunId: parent.scope.run.id,
          snapshotThroughSeq: last!.seq,
          modelKey: rigModel.uniqueKey,
          reviewSkills: true,
        )
        .then((job) async {
          await (rig.db.update(
            rig.db.agentLearningJobs,
          )..where((t) => t.id.equals(job.id))).write(
            AgentLearningJobsCompanion(
              status: const Value('running'),
              attempts: Value(attempts),
            ),
          );
          return rig.jobs.byId(job.id);
        });
    final once = await interrupted(1);
    final twice = await interrupted(2);
    rig.model.review.add((_) => text('Nothing to save.'));

    // A new process: a fresh coordinator over the same database.
    final restarted = rig.buildCoordinator();
    await restarted.resumePendingJobs();
    await restarted.idle();

    final retried = await rig.jobs.byId(once.id);
    expect(retried.status, 'completed');
    expect(retried.attempts, 2);
    final exhausted = await rig.jobs.byId(twice.id);
    expect(exhausted.status, 'failed');
    expect(exhausted.errorCode, AppErrorCode.agentLearningRetryExhausted);
    expect(rig.model.reviewRequests, hasLength(1));
    expect(rig.model.reviewRequests.single.system, parent.prompt.systemPrompt);
  });

  test(
    'a retried job waits for the startup run sweep before it forks',
    () async {
      final rig = await LearningRig.create();
      rig.model.live.add((_) => text('Answer.'));
      final parent = await rig.liveTurn('Hello');
      final last = await rig.sessions.lastActive(parent.scope.session.id);
      await rig.jobs.insertPending(
        kind: 'skillReview',
        conversationId: rig.conversationId,
        sessionId: parent.scope.session.id,
        turnRunId: parent.scope.run.id,
        snapshotThroughSeq: last!.seq,
        modelKey: rigModel.uniqueKey,
        reviewSkills: true,
      );
      final settled = Completer<void>();
      final restarted = rig.buildCoordinator(
        startupSettled: () => settled.future,
      );

      await restarted.resumePendingJobs();
      await pumpEventQueue();
      expect(rig.model.reviewRequests, isEmpty);
      expect((await rig.onlyJob()).status, 'pending');

      settled.complete();
      await restarted.idle();
      expect(rig.model.reviewRequests, hasLength(1));
      expect((await rig.onlyJob()).status, 'completed');
    },
  );

  test('a review whose input exceeds 0.75 × context is skipped', () async {
    final rig = await LearningRig.create();
    rig.model.live.add((_) => text('Answer.'));
    final parent = await rig.liveTurn('Hello');
    rig.resolver.contextLength = 400; // budget 300 tokens < tool schemas

    await rig.coordinator.onTurnFinished(
      turn: parent.scope,
      outcome: parent.withTriggers(skills: true),
      prompt: parent.prompt,
    );
    await rig.coordinator.idle();

    final job = await rig.onlyJob();
    expect(job.status, 'skipped');
    expect(job.errorCode, AppErrorCode.agentLearningInputCapExceeded);
    expect(rig.model.reviewRequests, isEmpty);
  });

  test(
    'the aggregate input budget stops the fork after the crossing request',
    () async {
      final rig = await LearningRig.create();
      rig.model.live.add((_) => text('Answer.'));
      final parent = await rig.liveTurn('Hello');
      rig.resolver.contextLength = 40000; // budget 30,000 tokens
      rig.model.review.add(
        (_) => toolCall('skills_list', {}, promptTokens: 30000),
      );
      rig.model.reviewFallback = (_) => text('Nothing to save.');

      await rig.coordinator.onTurnFinished(
        turn: parent.scope,
        outcome: parent.withTriggers(skills: true),
        prompt: parent.prompt,
      );
      await rig.coordinator.idle();

      final job = await rig.onlyJob();
      expect(job.status, 'completed');
      expect(jsonDecode(job.resultJson!)['inputBudgetExhausted'], isTrue);
      // The crossing request's tool call still ran; no second request was made.
      expect(rig.gateway.invoked, contains('v2_skills_list'));
      expect(rig.model.reviewRequests, hasLength(1));
    },
  );

  test('review rows stay in the review session, never the chat', () async {
    final rig = await LearningRig.create();
    rig.model.live.add((_) => text('Answer.'));
    final parent = await rig.liveTurn('Hello');
    final before = await rig.sessions.activeMessages(parent.scope.session.id);
    rig.model.review
      ..add((_) => toolCall('skills_list', {}))
      ..add((_) => text('Nothing to save.'));

    await rig.coordinator.onTurnFinished(
      turn: parent.scope,
      outcome: parent.withTriggers(skills: true),
      prompt: parent.prompt,
    );
    await rig.coordinator.idle();

    final after = await rig.sessions.activeMessages(parent.scope.session.id);
    expect(after.map((row) => row.id), before.map((row) => row.id));
    expect(after.where((row) => row.role == SessionRole.tool), isEmpty);
  });
}
