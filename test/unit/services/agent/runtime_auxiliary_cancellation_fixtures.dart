// SPDX-License-Identifier: MIT
part of 'turn_loop_request_cancellation_test.dart';

class _SummaryFiles extends Fake implements WorkspaceFileStore {}

class _RefusedSummaryGateway extends _Gateway {
  @override
  Future<GenerationAdmissionReservation?> admitPaidModelCall(
    RuntimeTurnScope turn,
    UnifiedModel model,
  ) async => throw const BudgetExceededException('Synthetic summary refusal');
}

class _HeldSummaryResolver extends _Resolver {
  _HeldSummaryResolver(super.service);
  final entered = Completer<void>();
  final held = Completer<AgentModelService?>();

  @override
  Future<AgentModelService?> serviceFor(UnifiedModel model) {
    entered.complete();
    return held.future;
  }
}

Future<AgentRunCancellationToken> _summaryOwner(
  LocalDataWorkAdmissionBarrier barrier,
) async {
  const identity = LocalDataIdentity.guest();
  final generation = barrier.captureGeneration(identity);
  final token = AgentRunCancellationToken(
    runId: 1,
    syncId: 'run-1',
    localDataIdentity: identity,
    admissionBarrier: barrier,
    accountWriteAllowed: (_) {
      try {
        barrier.requireGeneration(identity, generation);
        return true;
      } on LocalDataWorkAdmissionException {
        return false;
      }
    },
  );
  final privacy = RuntimePrivacyFixture(identity, barrier: barrier);
  token.bindPrivacyPolicy(await privacy.read(identity));
  return token;
}

Future<List<SessionMessage>> _summaryHistory(
  DriftSessionStore store,
  int sessionId,
) => store.append(sessionId, [
  for (var i = 0; i < 50; i++)
    SessionMessageDraft(
      role: i.isEven ? SessionRole.user : SessionRole.assistant,
      kind: SessionMessageKind.normal,
      content: [SessionTextPart('Synthetic history $i')],
    ),
]);

TurnRequest _summaryRequest(RuntimeTurnScope scope) => TurnRequest(
  scope: scope,
  prompt: FrozenPrompt(
    systemPrompt: 'Synthetic instructions',
    stableChars: 22,
    toolSchemas: const [],
    surface: scope.surface.toManifest(),
    inputsFingerprint: 'summary',
    modelKey: scope.model.uniqueKey,
    frozenAt: DateTime.utc(2026),
  ),
  newInput: const [],
  policy: TurnPolicy.live,
  steering: SteeringQueueImpl(),
);

void _registerAuxiliaryCancellationTests() {
  for (final failLate in [false, true]) {
    test(
      'auxiliary held lookup settles before replacement; late error=$failLate',
      () async {
        final db = createTestDatabase();
        addTearDown(db.close);
        final chat = await db
            .into(db.conversations)
            .insert(
              ConversationsCompanion.insert(title: 'Auxiliary captured owner'),
            );
        final store = DriftSessionStore(db);
        final session = await store.openChatSession(chat);
        final before = await _summaryHistory(store, session.id);
        final barrier = LocalDataWorkAdmissionBarrier(
          const LocalDataIdentity.guest(),
        );
        final scope = _scope(token: await _summaryOwner(barrier));
        addTearDown(scope.token.dispose);
        final adapter = _HeaderStallingAdapter();
        final dio = Dio()..httpClientAdapter = adapter;
        addTearDown(() => dio.close(force: true));
        final service = OpenRouterService(apiKey: 'synthetic', dio: dio);
        final resolver = _HeldSummaryResolver(service);
        final gateway = _Gateway();
        final context = FacadeTurnLoopContext(
          store: store,
          files: _SummaryFiles(),
          compressor: ContextCompressor(
            texts: const HermesPromptTextsAdapter(),
          ),
          models: resolver,
          gateway: gateway,
        );
        final pending = context.maybeCompress(
          _summaryRequest(scope),
          model: scope.model,
          forced: true,
        );
        final settled = pending.then<void>(
          (_) => fail('Cancelled summary completed'),
          onError: (Object error) =>
              expect(error, isA<AgentRunCancelledException>()),
        );
        final remove = barrier.addCloseHook(() async {
          scope.token.cancel();
          await settled;
        });
        addTearDown(remove);
        await resolver.entered.future.timeout(const Duration(seconds: 3));
        await barrier.closeAndWait().timeout(const Duration(seconds: 3));
        expect(resolver.held.isCompleted, isFalse);
        barrier.open(LocalDataIdentity.authenticated('synthetic-account-b'));
        await barrier.closeAndWait();
        barrier.open(const LocalDataIdentity.guest());
        expect(scope.token.accountWritesAllowed, isFalse);
        if (failLate) {
          resolver.held.completeError(
            StateError('Synthetic late lookup failure'),
          );
        } else {
          resolver.held.complete(service);
        }
        await Future<void>.delayed(Duration.zero);
        expect(adapter.fetchCount, 0);
        expect(gateway.settlements, 0);
        expect(
          (await store.activeMessages(session.id)).map((row) => row.id),
          before.map((row) => row.id),
        );
        expect((await store.getSession(session.id))!.compressionCount, 0);
      },
    );
  }

  test(
    'replacement cancels admitted auxiliary transport and settles cost once',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final chat = await db
          .into(db.conversations)
          .insert(
            ConversationsCompanion.insert(title: 'Auxiliary admitted owner'),
          );
      final store = DriftSessionStore(db);
      final session = await store.openChatSession(chat);
      final before = await _summaryHistory(store, session.id);
      final barrier = LocalDataWorkAdmissionBarrier(
        const LocalDataIdentity.guest(),
      );
      final scope = _scope(token: await _summaryOwner(barrier));
      addTearDown(scope.token.dispose);
      final adapter = _HeaderStallingAdapter();
      final dio = Dio()..httpClientAdapter = adapter;
      addTearDown(() => dio.close(force: true));
      final gateway = _Gateway();
      final context = FacadeTurnLoopContext(
        store: store,
        files: _SummaryFiles(),
        compressor: ContextCompressor(texts: const HermesPromptTextsAdapter()),
        models: _Resolver(OpenRouterService(apiKey: 'synthetic', dio: dio)),
        gateway: gateway,
      );
      final settled = context
          .maybeCompress(
            _summaryRequest(scope),
            model: scope.model,
            forced: true,
          )
          .then<void>(
            (_) => fail('Cancelled admitted summary completed'),
            onError: (Object error) =>
                expect(error, isA<AgentRunCancelledException>()),
          );
      final remove = barrier.addCloseHook(() async {
        scope.token.cancel();
        await settled;
      });
      addTearDown(remove);
      await adapter.dispatched.future.timeout(const Duration(seconds: 3));
      await barrier.closeAndWait().timeout(const Duration(seconds: 3));
      barrier.open(LocalDataIdentity.authenticated('synthetic-account-b'));
      expect(adapter.fetchCount, 1);
      expect(adapter.cancelCount, 1);
      expect(gateway.settlements, 1);
      expect(
        (await store.activeMessages(session.id)).map((row) => row.id),
        before.map((row) => row.id),
      );
      expect((await store.getSession(session.id))!.compressionCount, 0);
    },
  );

  for (final refuseBudget in [false, true]) {
    test(
      refuseBudget
          ? 'real summary admission refusal preserves transcript'
          : 'Stop aborts auxiliary provider before headers without compaction',
      () async {
        final db = createTestDatabase();
        addTearDown(db.close);
        final chat = await db
            .into(db.conversations)
            .insert(ConversationsCompanion.insert(title: 'Auxiliary request'));
        final store = DriftSessionStore(db);
        final session = await store.openChatSession(chat);
        final before = await store.append(session.id, [
          for (var i = 0; i < 50; i++)
            SessionMessageDraft(
              role: i.isEven ? SessionRole.user : SessionRole.assistant,
              kind: SessionMessageKind.normal,
              content: [SessionTextPart('Synthetic history $i')],
            ),
        ]);
        final scope = _scope();
        expect(scope.session.id, session.id);
        addTearDown(scope.token.dispose);
        final adapter = _HeaderStallingAdapter();
        final dio = Dio()..httpClientAdapter = adapter;
        addTearDown(() => dio.close(force: true));
        final gateway = refuseBudget ? _RefusedSummaryGateway() : _Gateway();
        final context = FacadeTurnLoopContext(
          store: store,
          files: _SummaryFiles(),
          compressor: ContextCompressor(
            texts: const HermesPromptTextsAdapter(),
          ),
          models: _Resolver(OpenRouterService(apiKey: 'synthetic', dio: dio)),
          gateway: gateway,
        );
        final pending = context.maybeCompress(
          _summaryRequest(scope),
          model: scope.model,
          forced: true,
        );
        final assertion = expectLater(
          pending,
          throwsA(
            refuseBudget
                ? isA<BudgetExceededException>()
                : isA<AgentRunCancelledException>(),
          ),
        );
        if (!refuseBudget) {
          await adapter.dispatched.future.timeout(const Duration(seconds: 3));
          scope.token.cancel();
        }
        await assertion.timeout(const Duration(seconds: 3));
        expect(adapter.fetchCount, refuseBudget ? 0 : 1);
        expect(adapter.cancelCount, refuseBudget ? 0 : 1);
        expect(gateway.settlements, refuseBudget ? 0 : 1);
        expect(
          (await store.activeMessages(session.id)).map((row) => row.id),
          before.map((row) => row.id),
        );
        expect((await store.getSession(session.id))!.compressionCount, 0);
      },
    );
  }
}
