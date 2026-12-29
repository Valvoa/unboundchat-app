// SPDX-License-Identifier: MIT
// Scripted model campaign: production runtime, not autonomous model evaluation.
// Capability effects are simulated at the existing gateway seam; this does not
// establish actual network, filesystem, browser or child-agent correctness.
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/facade/agent_runtime_facade_impl.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';
import 'package:unboundchat/services/agent/runtime/tools/tool_schema_catalog_adapter.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/settings/data/providers/budget_provider.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/cost/cost_reservation_ledger.dart';

import '../../../../../helpers/test_database.dart';
import 'runtime_facade_harness.dart';

Map<String, Object?> _call(String id, String name, Object arguments) => {
  'id': id,
  'function': {
    'name': name,
    'arguments': arguments is String ? arguments : jsonEncode(arguments),
  },
};
ScriptedReply _tools(List<Map<String, Object?>> calls) =>
    () => Stream.value(
      StreamingChunk(finishReason: 'tool_calls', toolCalls: calls),
    );
ScriptedReply _offline({List<Map<String, Object?>>? calls}) => () async* {
  if (calls != null) yield StreamingChunk(toolCalls: calls);
  throw OpenRouterException('Synthetic provider unavailable', statusCode: 503);
};

class _EvidenceGateway extends CountingGateway {
  final requests = <KernelInvocationRequest>[];
  final saved = <int, String>{};
  int failReads = 0;
  int admissions = 0;
  int? denyAdmissionAt;
  bool denyWrites = false;
  bool timeoutAfterWrite = false;
  @override
  Future<GenerationAdmissionReservation?> admitPaidModelCall(
    RuntimeTurnScope turn,
    UnifiedModel model,
  ) async {
    if (++admissions == denyAdmissionAt) {
      throw const BudgetExceededException('Synthetic budget exhausted');
    }
    return null;
  }

  @override
  Future<KernelInvocationResult> invoke(KernelInvocationRequest request) async {
    requests.add(request);
    invoked.add(request.kernelName);
    final chat = request.turn.workspace.conversationId!;
    final write = request.kernelName == 'v2_write_file';
    final fail = request.kernelName == 'v2_read_file' && failReads-- > 0;
    if (write && denyWrites) {
      return KernelInvocationResult(
        kernelName: request.kernelName,
        result: AgentCapabilityResult.failure('permission denied'),
        purity: AgentCapabilityPurity.sideEffecting,
        dispatched: false,
      );
    }
    if (write) saved[chat] = request.arguments['content'] as String;
    if (write && timeoutAfterWrite) {
      throw TimeoutException('Synthetic reply lost after effect');
    }
    return KernelInvocationResult(
      kernelName: request.kernelName,
      result: fail
          ? AgentCapabilityResult.failure('synthetic_source_offline')
          : AgentCapabilityResult.ok(switch (request.kernelName) {
              'v2_search_files' => {
                'paths': ['/chat/evidence.csv'],
              },
              'v2_read_file' => {
                'content': '1|item,value\n2|A,17\n3|B,25',
                'revision': 4,
                'total_lines': 3,
              },
              'v2_write_file' => {'path': '/chat/report.md', 'revision': 5},
              _ => {'todos': request.arguments['todos'] ?? []},
            }),
      purity: write
          ? AgentCapabilityPurity.sideEffecting
          : AgentCapabilityPurity.pureRead,
      dispatched: true,
    );
  }
}

class _Campaign {
  _Campaign(this.model, this.gateway) {
    sessions = DriftSessionStore(db);
    runs = AgentRunRepository(db);
    messages = MessageRepositoryImpl(db);
    conversations = ConversationRepositoryImpl(db);
  }
  final db = createTestDatabase();
  final ScriptedModel model;
  final _EvidenceGateway gateway;
  late final DriftSessionStore sessions;
  late final AgentRunRepository runs;
  late final MessageRepositoryImpl messages;
  late final ConversationRepositoryImpl conversations;
  AgentRuntimeFacadeImpl graph() => buildHarnessFacade(
    db: db,
    sessions: sessions,
    runs: runs,
    messages: messages,
    conversations: conversations,
    model: model,
    gateway: gateway,
  );
  Future<int> chat() async => (await conversations.createConversation(
    title: 'Synthetic campaign',
    modelId: harnessModel.id,
    providerId: harnessModel.provider.name,
  )).id;
  Future<RuntimeTurnState> turn(
    AgentRuntimeFacadeImpl facade,
    int chat,
    String question,
  ) async {
    final sent = await facade.send(
      RuntimeSendRequest(
        conversationId: chat,
        isNewConversation: false,
        text: question,
        model: harnessModel,
        identity: db.localDataIdentity,
      ),
    );
    expect(sent.status, RuntimeSendStatus.started);
    return facade
        .watchTurn(chat)
        .firstWhere((state) => !state.active && state.lastStopReason != null)
        .timeout(const Duration(seconds: 5));
  }

  Future<List<SessionMessage>> rows(int chat) async =>
      sessions.activeMessages((await sessions.getChatSession(chat))!.id);
}

const _questions = [
  'Compare annual supplier quotes, total A and B, and save an evidence report.',
  'Reconcile monthly revenue CSV with the audit and save the verified total.',
  'Check the two invoice line items and build a sourced reconciliation memo.',
  'Audit resource usage measurements and save a reproducible summary.',
  'Compare campsite occupancy observations and save the aggregate findings.',
  'Review two migration counts and prepare a verification checklist report.',
  'Reconcile shipment records and document the combined unit count.',
  'Compare two experiment observations and save their combined sample size.',
  'Inspect local procurement evidence and save a purchasing review draft.',
  'Review project effort estimates and save the total with source provenance.',
  'Check energy meter observations and save a bounded calculation report.',
  'Read two inventory rows and produce a planning memo with verified totals.',
];

void main() {
  for (var index = 0; index < _questions.length; index++) {
    test('campaign ${index + 1}: ${_questions[index]}', () async {
      final gateway = _EvidenceGateway();
      final replies = <ScriptedReply>[
        _tools([
          _call('plan', 'todo_list', {
            'todos': [
              {
                'id': 'verify',
                'content': 'Verify source and save total',
                'status': 'in_progress',
              },
            ],
          }),
        ]),
        if (index % 3 == 0) _offline(),
        _tools([
          _call('find', 'search_files', {
            'pattern': '*.csv',
            'target': 'files',
            'path': '/chat',
          }),
        ]),
        _tools([
          _call('source', 'read_file', {'path': '/chat/evidence.csv'}),
        ]),
        if (index % 3 == 1) _offline(),
        _tools([
          _call('save', 'write_file', {
            'path': '/chat/report.md',
            'content': 'A=17; B=25; total=42; source=/chat/evidence.csv',
          }),
        ]),
        if (index % 3 == 2) _offline(),
        _tools([
          _call('verified', 'todo_list', {
            'todos': [
              {
                'id': 'verify',
                'content': 'Verify source and save total',
                'status': 'completed',
              },
            ],
            'merge': true,
          }),
        ]),
        textReply('Verified total: 42. Source: /chat/evidence.csv.'),
        textReply('Persisted evidence remains available.'),
        textReply('This other chat has no source evidence.'),
      ];
      final campaign = _Campaign(ScriptedModel(replies), gateway);
      addTearDown(campaign.db.close);
      final chat = await campaign.chat();
      final end = await campaign.turn(
        campaign.graph(),
        chat,
        _questions[index],
      );
      expect(end.lastStopReason, TurnStopReason.completed);
      expect(gateway.saved[chat], contains('total=42'));
      expect(
        gateway.invoked.where((name) => name == 'v2_write_file'),
        hasLength(1),
      );
      expect(
        gateway.requests.every(
          (request) => request.turn.workspace.conversationId == chat,
        ),
        isTrue,
      );
      final rows = await campaign.rows(chat);
      expect(rows.where((row) => row.role == SessionRole.tool), hasLength(5));
      expect(
        rows
            .where((row) => row.role == SessionRole.tool)
            .map((row) => row.toolCallId)
            .toSet(),
        hasLength(5),
      );
      final beforeRestart = gateway.requests.length;
      final restarted = campaign.graph();
      await campaign.turn(
        restarted,
        chat,
        'Recheck the saved evidence without rerunning tools.',
      );
      final replay = campaign.model.seen.last;
      expect(replay.where((message) => message.role == 'tool'), hasLength(5));
      expect(
        replay.map((message) => message.content).join(' '),
        contains('A,17'),
      );
      expect(gateway.requests, hasLength(beforeRestart));
      final otherChat = await campaign.chat();
      await campaign.turn(
        restarted,
        otherChat,
        'Do I have any source evidence?',
      );
      final isolated = campaign.model.seen.last;
      expect(isolated.where((message) => message.role == 'tool'), isEmpty);
      expect(
        isolated.map((message) => message.content).join(' '),
        isNot(contains('A,17')),
      );
      expect(gateway.saved.containsKey(otherChat), isFalse);
    });
  }

  test('valid campaign arguments use only shipped schema properties', () {
    const catalog = HermesToolSchemaCatalog();
    final names = {
      'todo_list': ['todos', 'merge'],
      'search_files': ['pattern', 'target', 'path'],
      'read_file': ['path'],
      'write_file': ['path', 'content'],
    };
    for (final entry in names.entries) {
      final schema = catalog.functionSchema(entry.key)['function'] as Map;
      final properties = (schema['parameters'] as Map)['properties'] as Map;
      expect(properties.keys, containsAll(entry.value));
    }
  });

  for (final malformed in ['{"path":', '[]', 'null', '{bad json}']) {
    test(
      'malformed tool arguments $malformed are recorded and recoverable',
      () async {
        final gateway = _EvidenceGateway();
        final campaign = _Campaign(
          ScriptedModel([
            _tools([_call('bad', 'read_file', malformed)]),
            _tools([
              _call('fixed', 'read_file', {'path': '/chat/evidence.csv'}),
            ]),
            textReply('Recovered source total: 42.'),
          ]),
          gateway,
        );
        addTearDown(campaign.db.close);
        final chat = await campaign.chat();
        final end = await campaign.turn(
          campaign.graph(),
          chat,
          'Find the source after a damaged provider reply.',
        );
        expect(end.lastStopReason, TurnStopReason.completed);
        expect(gateway.invoked, ['v2_read_file']);
        final rows = (await campaign.rows(
          chat,
        )).where((row) => row.role == SessionRole.tool).toList();
        expect(rows, hasLength(2));
        expect(rows.first.display.outcome, SessionToolOutcome.error);
        expect(rows.last.display.outcome, SessionToolOutcome.ok);
      },
    );
  }

  test(
    'duplicate write payload is dispatched once; reused IDs stay paired',
    () async {
      final gateway = _EvidenceGateway();
      final write = _call('same', 'write_file', {
        'path': '/chat/report.md',
        'content': 'total=42',
      });
      final campaign = _Campaign(
        ScriptedModel([
          _tools([
            write,
            write,
            _call('same', 'read_file', {'path': '/chat/evidence.csv'}),
          ]),
          textReply('One report saved.'),
        ]),
        gateway,
      );
      addTearDown(campaign.db.close);
      final chat = await campaign.chat();
      expect(
        (await campaign.turn(
          campaign.graph(),
          chat,
          'Save once, then verify the source.',
        )).lastStopReason,
        TurnStopReason.completed,
      );
      expect(
        gateway.invoked.where((name) => name == 'v2_write_file'),
        hasLength(1),
      );
      final rows = await campaign.rows(chat);
      final calls = rows.expand((row) => row.toolCalls).toList();
      final results = rows
          .where((row) => row.role == SessionRole.tool)
          .toList();
      expect(calls, hasLength(2));
      expect(calls.map((call) => call.id).toSet(), hasLength(2));
      expect(
        results.map((row) => row.toolCallId).toSet(),
        calls.map((call) => call.id).toSet(),
      );
    },
  );

  test(
    'offline after partial write tool delivery does not dispatch incomplete reply',
    () async {
      final gateway = _EvidenceGateway();
      final write = _call('save', 'write_file', {
        'path': '/chat/report.md',
        'content': 'total=42',
      });
      final campaign = _Campaign(
        ScriptedModel([
          _offline(calls: [write]),
          _tools([write]),
          textReply('Saved exactly once.'),
        ]),
        gateway,
      );
      addTearDown(campaign.db.close);
      final chat = await campaign.chat();
      expect(
        (await campaign.turn(
          campaign.graph(),
          chat,
          'Save the verified aggregate.',
        )).lastStopReason,
        TurnStopReason.completed,
      );
      expect(gateway.invoked, ['v2_write_file']);
      expect(
        (await campaign.rows(
          chat,
        )).where((row) => row.role == SessionRole.tool),
        hasLength(1),
      );
    },
  );

  test(
    'source capability failure stays visible before a successful retry',
    () async {
      final gateway = _EvidenceGateway()..failReads = 1;
      final campaign = _Campaign(
        ScriptedModel([
          _tools([
            _call('failed', 'read_file', {'path': '/chat/evidence.csv'}),
          ]),
          _tools([
            _call('retry', 'read_file', {'path': '/chat/evidence.csv'}),
          ]),
          textReply('Recovered source total: 42.'),
        ]),
        gateway,
      );
      addTearDown(campaign.db.close);
      final chat = await campaign.chat();
      expect(
        (await campaign.turn(
          campaign.graph(),
          chat,
          'Retry a temporarily offline source.',
        )).lastStopReason,
        TurnStopReason.completed,
      );
      final results = (await campaign.rows(
        chat,
      )).where((row) => row.role == SessionRole.tool).toList();
      expect(results.first.display.outcome, SessionToolOutcome.error);
      expect(results.first.text, contains('synthetic_source_offline'));
      expect(results.last.display.outcome, SessionToolOutcome.ok);
      expect(
        campaign.model.seen[1]
            .where((message) => message.role == 'tool')
            .single
            .content,
        contains('synthetic_source_offline'),
      );
    },
  );

  test(
    'unavailable delegation returns an error and permits local recovery',
    () async {
      final gateway = _EvidenceGateway();
      final campaign = _Campaign(
        ScriptedModel([
          _tools([
            _call('child', 'delegate_task', {
              'tasks': [
                {'goal': 'Independently verify the source total'},
              ],
            }),
          ]),
          _tools([
            _call('local', 'read_file', {'path': '/chat/evidence.csv'}),
          ]),
          textReply('Delegation unavailable; locally verified total: 42.'),
        ]),
        gateway,
      );
      addTearDown(campaign.db.close);
      final chat = await campaign.chat();
      expect(
        (await campaign.turn(
          campaign.graph(),
          chat,
          'Delegate verification, falling back to local evidence.',
        )).lastStopReason,
        TurnStopReason.completed,
      );
      expect(gateway.invoked, ['v2_read_file']);
      expect(
        (await campaign.rows(
          chat,
        )).firstWhere((row) => row.role == SessionRole.tool).display.outcome,
        SessionToolOutcome.error,
      );
    },
  );

  test(
    'repeated provider failure stops within three attempts without mutation',
    () async {
      final gateway = _EvidenceGateway();
      final campaign = _Campaign(
        ScriptedModel([_offline(), _offline(), _offline()]),
        gateway,
      );
      addTearDown(campaign.db.close);
      final chat = await campaign.chat();
      expect(
        (await campaign.turn(
          campaign.graph(),
          chat,
          'Research while the provider remains offline.',
        )).lastStopReason,
        TurnStopReason.modelFailed,
      );
      expect(campaign.model.seen, hasLength(3));
      expect(gateway.invoked, isEmpty);
      expect(gateway.saved, isEmpty);
    },
  );

  for (final stage in [1, 2]) {
    test(
      'budget admission refuses generation $stage without subsequent mutation',
      () async {
        final gateway = _EvidenceGateway()..denyAdmissionAt = stage;
        final campaign = _Campaign(
          ScriptedModel([
            _tools([
              _call('first', 'write_file', {
                'path': '/chat/report.md',
                'content': 'verified draft',
              }),
            ]),
            _tools([
              _call('second', 'write_file', {
                'path': '/chat/report.md',
                'content': 'unadmitted replacement',
              }),
            ]),
          ]),
          gateway,
        );
        addTearDown(campaign.db.close);
        final chat = await campaign.chat();
        final end = await campaign.turn(
          campaign.graph(),
          chat,
          'Prepare a report within the configured budget.',
        );
        expect(end.lastStopReason, TurnStopReason.budgetBlocked);
        expect(campaign.model.seen, hasLength(stage - 1));
        expect(gateway.invoked, hasLength(stage - 1));
        expect(gateway.saved[chat], stage == 1 ? isNull : 'verified draft');
      },
    );
  }

  test(
    'Stop between mutations preserves first effect and rejects late second effect',
    () async {
      final gateway = _EvidenceGateway();
      final entered = Completer<void>();
      final pending = StreamController<StreamingChunk>();
      addTearDown(pending.close);
      final campaign = _Campaign(
        ScriptedModel([
          _tools([
            _call('first', 'write_file', {
              'path': '/chat/report.md',
              'content': 'verified draft',
            }),
          ]),
          () {
            entered.complete();
            return pending.stream;
          },
        ]),
        gateway,
      );
      addTearDown(campaign.db.close);
      final chat = await campaign.chat();
      final facade = campaign.graph();
      final settling = campaign.turn(
        facade,
        chat,
        'Save a draft, then revise it.',
      );
      await entered.future.timeout(const Duration(seconds: 5));
      expect(gateway.saved[chat], 'verified draft');
      var stopJoined = false;
      final stopping = facade.stop(chat).then((_) => stopJoined = true);
      expect(gateway.requests.single.turn.token.isCancelled, isTrue);
      await Future<void>.delayed(Duration.zero);
      // Stop closes admission immediately, but joins this owned stream before
      // reporting completion. The fixture must release its held response.
      expect(stopJoined, isFalse);
      pending.add(
        StreamingChunk(
          finishReason: 'tool_calls',
          toolCalls: [
            _call('late', 'write_file', {
              'path': '/chat/report.md',
              'content': 'late replacement',
            }),
          ],
        ),
      );
      await pending.close();
      await stopping.timeout(const Duration(seconds: 5));
      expect((await settling).lastStopReason, TurnStopReason.cancelled);
      expect(gateway.invoked, ['v2_write_file']);
      expect(gateway.saved[chat], 'verified draft');
      expect(
        (await campaign.rows(
          chat,
        )).where((row) => row.role == SessionRole.tool),
        hasLength(1),
      );
    },
  );

  for (final path in ['/chat/../../outside.txt', '/etc/passwd']) {
    test(
      'unsafe source path $path cannot reach the capability gateway',
      () async {
        final gateway = _EvidenceGateway();
        final campaign = _Campaign(
          ScriptedModel([
            _tools([
              _call('unsafe', 'read_file', {'path': path}),
            ]),
            _tools([
              _call('safe', 'read_file', {'path': '/chat/evidence.csv'}),
            ]),
            textReply('Verified within this chat only.'),
          ]),
          gateway,
        );
        addTearDown(campaign.db.close);
        final chat = await campaign.chat();
        expect(
          (await campaign.turn(
            campaign.graph(),
            chat,
            'Read only allowed evidence.',
          )).lastStopReason,
          TurnStopReason.completed,
        );
        expect(gateway.invoked, ['v2_read_file']);
        expect(gateway.requests.single.arguments['path'], '/chat/evidence.csv');
        final rows = (await campaign.rows(
          chat,
        )).where((row) => row.role == SessionRole.tool).toList();
        expect(rows.first.display.outcome, SessionToolOutcome.error);
      },
    );
  }

  test(
    'gateway write permission denial remains visible and never mutates',
    () async {
      final gateway = _EvidenceGateway()..denyWrites = true;
      final campaign = _Campaign(
        ScriptedModel([
          _tools([
            _call('source', 'read_file', {'path': '/chat/evidence.csv'}),
          ]),
          _tools([
            _call('denied', 'write_file', {
              'path': '/chat/report.md',
              'content': 'total=42',
            }),
          ]),
          textReply(
            'Verified total is 42; report was not saved because permission was denied.',
          ),
        ]),
        gateway,
      );
      addTearDown(campaign.db.close);
      final chat = await campaign.chat();
      expect(
        (await campaign.turn(
          campaign.graph(),
          chat,
          'Verify source and save only when allowed.',
        )).lastStopReason,
        TurnStopReason.completed,
      );
      expect(gateway.saved, isEmpty);
      final denied = (await campaign.rows(
        chat,
      )).firstWhere((row) => row.toolCallId == 'denied');
      expect(denied.display.outcome, SessionToolOutcome.denied);
      expect(denied.effect, SessionEffect.none);
      expect(
        campaign.model.seen.last
            .where((message) => message.role == 'tool')
            .last
            .content,
        contains('permission denied'),
      );
    },
  );

  test(
    'lost write response persists unknown effect across graph reconstruction',
    () async {
      final gateway = _EvidenceGateway()..timeoutAfterWrite = true;
      final campaign = _Campaign(
        ScriptedModel([
          _tools([
            _call('uncertain', 'write_file', {
              'path': '/chat/report.md',
              'content': 'verified draft',
            }),
          ]),
          textReply(
            'The save response timed out; verify the file before retrying.',
          ),
          textReply('The previous save remains uncertain.'),
        ]),
        gateway,
      );
      addTearDown(campaign.db.close);
      final chat = await campaign.chat();
      expect(
        (await campaign.turn(
          campaign.graph(),
          chat,
          'Save a report with uncertain transport outcome.',
        )).lastStopReason,
        TurnStopReason.completed,
      );
      expect(gateway.saved[chat], 'verified draft');
      final result = (await campaign.rows(
        chat,
      )).firstWhere((row) => row.role == SessionRole.tool);
      expect(result.display.outcome, SessionToolOutcome.unknown);
      expect(result.effect, SessionEffect.unknown);
      expect(result.text, contains('verify state before retrying'));
      await campaign.turn(
        campaign.graph(),
        chat,
        'Reopen the uncertain result.',
      );
      final replay = campaign.model.seen.last
          .where((message) => message.role == 'tool')
          .single;
      expect(replay.content, contains('"outcome":"unknown"'));
      expect(gateway.invoked, ['v2_write_file']);
    },
  );
}
