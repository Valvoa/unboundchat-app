// SPDX-License-Identifier: MIT
part of 'turn_loop_test.dart';

void sessionSaveTests() {
  Future<(AppDatabase, DriftSessionStore, _Rig, TurnLoopImpl)> setup(
    List<Object> chunks, {
    List<RuntimeToolSpec> specs = const [],
  }) async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final conversationId = await db
        .into(db.conversations)
        .insert(ConversationsCompanion.insert(title: 'Save test'));
    final assistantId = await db
        .into(db.messages)
        .insert(
          MessagesCompanion.insert(
            conversationId: conversationId,
            role: MessageRole.assistant,
            content: '',
            status: MessageStatus.streaming,
          ),
        );
    await db
        .into(db.agentRuns)
        .insert(
          AgentRunsCompanion.insert(
            assistantMessageId: Value(assistantId),
            syncId: const Value('run-1'),
            title: 'Save test',
            query: 'test',
            status: AgentRunStatus.running,
            conversationId: Value(conversationId),
          ),
        );
    final store = DriftSessionStore(db);
    final rig = _Rig(chunks, specs: specs);
    rig.store.session = await store.openChatSession(conversationId);
    rig.persistedRun = await db.select(db.agentRuns).getSingle();
    final dispatcher = RuntimeToolDispatcherImpl(
      registry: _Registry(),
      gateway: rig.gateway,
      store: store,
      files: _Files(),
    );
    final loop = TurnLoopImpl(
      store: store,
      models: _Resolver(rig.service),
      gateway: rig.gateway,
      rounds: ToolRoundExecutor(store: store, dispatcher: dispatcher),
      context: rig.context,
      texts: _Texts(),
    );
    return (db, store, rig, loop);
  }

  test(
    'failed steer append returns original message identities and flags',
    () async {
      final (db, store, rig, loop) = await setup(
        [_toolChunk('read_file'), const StreamingChunk(content: 'done')],
        specs: [readSpec],
      );
      await db.customStatement('''
      CREATE TRIGGER fail_steer BEFORE INSERT ON agent_session_messages
      WHEN NEW.kind = 'steer'
      BEGIN SELECT RAISE(ABORT, 'private steer sentinel'); END
    ''');
      rig.service.onCall = (count) {
        if (count == 1) {
          rig.steering.push('first', chatMessageId: 11);
          rig.steering.push('second', chatMessageId: 12, plainWebSearch: true);
        }
      };
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final outcome = await loop.start(rig.request()).outcome;
      expect(outcome.reason, TurnStopReason.persistenceFailed);
      expect(outcome.pendingSteers.map((s) => s.chatMessageId), [11, 12]);
      expect(outcome.pendingSteers.map((s) => s.text), ['first', 'second']);
      expect(outcome.pendingSteers.last.plainWebSearch, isTrue);
      expect(
        (await store.activeMessages(
          rig.store.session.id,
        )).where((r) => r.kind == SessionMessageKind.steer),
        isEmpty,
      );
      expect(lines.join('\n'), contains('agent.runtime_session_write.failed'));
      expect(lines.join('\n'), isNot(contains('private steer sentinel')));
    },
  );

  test(
    '150 distinct long citations finish and reopen within the budget',
    () async {
      final (_, store, rig, loop) = await setup([
        StreamingChunk(
          content: 'whole answer',
          finishReason: 'stop',
          citations: List.generate(
            150,
            (i) => WebSearchCitation(
              url: 'https://example.org/$i',
              title: '界' * 180,
            ),
          ),
        ),
      ]);
      final outcome = await loop.start(rig.request()).outcome;
      expect(outcome.reason, TurnStopReason.completed);
      final rows = await store.activeMessages(rig.store.session.id);
      final answer = rows.last;
      expect(answer.text, 'whole answer');
      expect(answer.display.citations, isNotEmpty);
      expect(
        answer.display.extra['citationsOmitted'],
        150 - answer.display.citations.length,
      );
    },
  );

  test(
    'long provider tool ids and names save through the real store',
    () async {
      final (_, store, rig, loop) = await setup(
        [
          _saveToolChunk([
            ('z' * 1000, 'read_file', '{"path":"/chat/a"}'),
            ('bad', 'unknown' * 100, '{}'),
          ]),
          const StreamingChunk(content: 'whole answer', finishReason: 'stop'),
        ],
        specs: [readSpec],
      );
      final outcome = await loop.start(rig.request()).outcome;
      expect(outcome.reason, TurnStopReason.completed);
      expect(rig.gateway.invocations, 1);
      final rows = await store.activeMessages(rig.store.session.id);
      final calls = rows.firstWhere((r) => r.hasToolCalls).toolCalls;
      final results = rows.where((r) => r.role == SessionRole.tool).toList();
      expect(results.map((r) => r.toolCallId), calls.map((c) => c.id));
      expect(
        results.every(
          (r) => r.toolCallId!.length <= 200 && r.toolName!.length <= 128,
        ),
        isTrue,
      );
      expect(rows.last.text, 'whole answer');
    },
  );

  test(
    'full legacy state cannot make the usage anchor fail the answer',
    () async {
      final (_, store, rig, loop) = await setup([
        const StreamingChunk(
          content: 'whole answer',
          finishReason: 'stop',
          usage: TokenUsage(
            promptTokens: 123,
            completionTokens: 1,
            totalTokens: 124,
          ),
        ),
      ]);
      await store.patchSession(
        rig.store.session.id,
        AgentSessionStatePatch(stateUpdates: {'controlPadding': 'x' * 65490}),
      );
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final outcome = await loop.start(rig.request()).outcome;
      expect(outcome.reason, TurnStopReason.completed);
      expect(outcome.finalText, 'whole answer');
      expect(
        (await store.activeMessages(rig.store.session.id)).last.text,
        'whole answer',
      );
      final session = (await store.getSession(rig.store.session.id))!;
      expect(session.lastPromptTokens, isNull);
      expect(session.state.containsKey('lastModelKey'), isFalse);
      expect(lines.join('\n'), contains('agent.runtime_bookkeeping.degraded'));
      expect(lines.join('\n'), contains('agent_session_state_too_large'));
      expect(lines.join('\n'), isNot(contains('whole answer')));
    },
  );

  for (final manyJobs in [false, true]) {
    test('${manyJobs ? '15 SSH jobs' : 'one long SSH command'} over 4 KiB '
        'remain saved for wait and kill after dispatcher restart', () async {
      final specs = [
        for (final name in ['terminal', 'process'])
          RuntimeToolSpec(
            name: name,
            functionSchema: const {
              'function': {
                'parameters': {
                  'properties': {
                    'target': {
                      'enum': ['pc'],
                      'default': 'pc',
                    },
                  },
                },
              },
            },
            binding: const KernelAdapterBinding('process'),
            parallelClass: ToolParallelClass.barrier,
            effectClass: ToolEffectClass.external,
            kernelNames: const {
              'agent_ssh_job_start',
              'agent_ssh_job_status',
              'agent_ssh_job_stop',
            },
            familyId: 'remote_ssh',
          ),
      ];
      final (_, store, rig, _) = await setup([], specs: specs);
      if (manyJobs) {
        await store.patchSession(
          rig.store.session.id,
          AgentSessionStatePatch(
            stateUpdates: {
              'adapter.process.jobs': {
                for (var i = 0; i < 14; i++)
                  'ssh_old_$i': {
                    'targetId': 'pc',
                    'jobId': 'old-$i',
                    'command': 'x' * 180,
                    'kind': 'job',
                    'pty': false,
                    'startedAt': DateTime.now().toUtc().toIso8601String(),
                  },
              },
            },
          ),
        );
      }
      rig.store.session = (await store.getSession(rig.store.session.id))!;
      await store.append(rig.store.session.id, [
        const SessionMessageDraft(
          role: SessionRole.assistant,
          kind: SessionMessageKind.normal,
          content: [],
          toolCalls: [
            SessionToolCall(id: 'start', name: 'terminal', argumentsJson: '{}'),
          ],
        ),
      ]);
      final adapter = SshToolAdapter(files: _Files.new, bridge: _SshBridge());
      RuntimeToolDispatcherImpl dispatcher() => RuntimeToolDispatcherImpl(
        registry: _BookkeepingRegistry(adapter),
        gateway: rig.gateway,
        store: store,
        files: _Files(),
      );
      rig.gateway.resultData = {'job_id': 'new-job', 'running': false};
      final started = await dispatcher().dispatchRaw(
        rig.request().scope,
        toolCallId: 'start',
        toolName: 'terminal',
        arguments: {
          'command': 'x' * (manyJobs ? 180 : 4200),
          'background': true,
        },
      );
      expect(started.outcome, SessionToolOutcome.ok);
      final id = jsonDecode(started.content)['session_id'] as String;
      rig.store.session = (await store.getSession(rig.store.session.id))!;
      final jobs = rig.store.session.state['adapter.process.jobs'] as Map;
      expect(utf8.encode(jsonEncode(jobs)).length, greaterThan(4096));
      expect(jobs, hasLength(manyJobs ? 15 : 1));
      expect((jobs[id] as Map)['jobId'], 'new-job');
      // A fresh dispatcher must rebuild its cache from saved state.
      final reopened = dispatcher();
      for (final action in ['wait', 'kill']) {
        await store.append(rig.store.session.id, [
          SessionMessageDraft(
            role: SessionRole.assistant,
            kind: SessionMessageKind.normal,
            content: const [],
            toolCalls: [
              SessionToolCall(id: action, name: 'process', argumentsJson: '{}'),
            ],
          ),
        ]);
        final result = await reopened.dispatchRaw(
          rig.request().scope,
          toolCallId: action,
          toolName: 'process',
          arguments: {'action': action, 'session_id': id},
        );
        expect(result.outcome, SessionToolOutcome.ok);
        final invocation =
            ((rig.gateway.lastContinuation!['pendingTools'] as List).single
                    as Map)['function']
                as Map;
        expect(
          invocation['name'],
          action == 'wait' ? 'agent_ssh_job_status' : 'agent_ssh_job_stop',
        );
        expect(
          (jsonDecode(invocation['arguments'] as String) as Map)['job_id'],
          'new-job',
        );
      }
      final remaining =
          (await store.getSession(
                rig.store.session.id,
              ))!.state['adapter.process.jobs']
              as Map;
      expect(remaining.containsKey(id), isFalse);
      expect(remaining, hasLength(manyJobs ? 14 : 0));
    });
  }

  test(
    'adapter write over the session limit reports an unknown effect',
    () async {
      const spec = RuntimeToolSpec(
        name: 'bookkeeping',
        functionSchema: {},
        binding: KernelAdapterBinding('bookkeeping'),
        parallelClass: ToolParallelClass.barrier,
        effectClass: ToolEffectClass.external,
        kernelNames: {},
        familyId: 'bookkeeping',
      );
      final (_, store, rig, _) = await setup([], specs: [spec]);
      final adapter = _BookkeepingAdapter();
      final dispatcher = RuntimeToolDispatcherImpl(
        registry: _BookkeepingRegistry(adapter),
        gateway: rig.gateway,
        store: store,
        files: _Files(),
      );
      final outcome = await dispatcher.dispatchRaw(
        rig.request().scope,
        toolCallId: 'state-1',
        toolName: 'bookkeeping',
        arguments: const {},
      );
      expect(outcome.outcome, SessionToolOutcome.error);
      expect(outcome.effect, SessionEffect.unknown);
      expect(adapter.afterRejectedWrite, isNull);
      expect(
        (await store.getSession(
          rig.store.session.id,
        ))!.state['adapter.bookkeeping.jobs'],
        'small',
      );
    },
  );

  test('write failure keeps answer and reports a safe typed cause', () async {
    final (db, store, rig, loop) = await setup(
      [
        _saveToolChunk([('call', 'read_file', '{"path":"/chat/a"}')]),
        const StreamingChunk(content: 'whole answer', finishReason: 'stop'),
      ],
      specs: [readSpec],
    );
    await db.customStatement("""
      CREATE TRIGGER fail_answer BEFORE INSERT ON agent_session_messages
      WHEN NEW.role = 'assistant' AND NEW.tool_calls_json IS NULL
      BEGIN SELECT RAISE(ABORT, 'private injected database detail'); END
    """);
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final failed = await loop.start(rig.request()).outcome;
    expect(failed.reason, TurnStopReason.persistenceFailed);
    expect(failed.finalText, 'whole answer');
    expect(rig.gateway.invocations, 1);
    expect(lines.join('\n'), contains('agent.runtime_session_write.failed'));
    expect(lines.join('\n'), contains('agent_session_sql_failed'));
    expect(lines.join('\n'), contains('sqlResultCode'));
    expect(
      lines.join('\n'),
      isNot(contains('private injected database detail')),
    );
    expect(lines.join('\n'), isNot(contains('whole answer')));
    expect(rig.service.calls, 2);
    expect(
      (await store.activeMessages(
        rig.store.session.id,
      )).where((r) => r.role == SessionRole.assistant && !r.hasToolCalls),
      isEmpty,
    );
    expect(
      (await store.getSession(
        rig.store.session.id,
      ))!.state.containsKey('interruptedRunSyncId'),
      isFalse,
    );
  });
}

StreamingChunk _saveToolChunk(List<(String, String, String)> calls) =>
    StreamingChunk(
      finishReason: 'tool_calls',
      toolCalls: [
        for (final call in calls)
          {
            'id': call.$1,
            'type': 'function',
            'function': {'name': call.$2, 'arguments': call.$3},
          },
      ],
    );

class _BookkeepingRegistry extends Fake implements ToolRegistry {
  _BookkeepingRegistry(this.value);
  final ToolAdapter value;
  @override
  ToolAdapter? adapter(String id) => value;
}

class _BookkeepingAdapter extends Fake implements ToolAdapter {
  Object? afterRejectedWrite;
  @override
  Future<ToolExecutionOutcome> execute(ToolInvocationContext ctx) async {
    await ctx.state.write('jobs', 'small');
    await ctx.state.write('jobs', 'sensitive value' * 6000);
    afterRejectedWrite = ctx.state.read('jobs');
    return const ToolExecutionOutcome(
      content: 'tool result',
      outcome: SessionToolOutcome.ok,
      effect: SessionEffect.none,
    );
  }
}

class _SshBridge extends Fake implements RunWorkspaceBridge {}
