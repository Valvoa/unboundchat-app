// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_repository.dart';
import 'package:unboundchat/features/hermes/hermes_recovery.dart';
import 'package:unboundchat/services/hermes/hermes_conversation_wire.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_event_projection.dart';
import 'package:unboundchat/services/hermes/hermes_relay_protocol_v3.dart';

import '../../../helpers/test_database.dart';

const _binding = 'gw-0123456789abcdef0123456789abcdef';

/// The real OpenClaw connector (through its snapshot bridge) and an app
/// repository bound to its agent conversation.
class _Fixture {
  _Fixture(this._exchange, this.db, this.repository, this.agent);

  final Future<Map<String, dynamic>> Function(Map<String, dynamic>) _exchange;
  final AppDatabase db;
  final DriftHermesMessengerRepository repository;
  final HermesConversationSnapshotEntry agent;

  Future<Map<String, dynamic>> exchange(Map<String, dynamic> input) =>
      _exchange(input);

  /// Applies a connector event page the way recovery does. Every event must
  /// project; one refusal here fails the whole page, not one row.
  Future<List<Map<String, dynamic>>> applyPage(
    Map<String, dynamic> page, {
    int after = 0,
  }) async {
    final events = [
      for (final raw in page['events'] as List)
        Map<String, dynamic>.from(raw as Map),
    ];
    final projected = [
      for (final event in events) hermesE2eRemoteEvent(event, _binding),
    ];
    final recovery = (await repository.loadGatewayRecovery(_binding))!;
    final applied = await repository.persistNormalRealPage(
      HermesRecoveryRealPage(
        fence: recovery.fence,
        requestedAfterCursor: after,
        nextCursor: projected.last.sequence,
        events: projected,
      ),
    );
    expect(applied.receiveCursor, after + events.length);
    return events;
  }
}

Future<_Fixture> _start(String prefix) async {
  final directory = await Directory.systemTemp.createTemp(prefix);
  final child = await Process.start('bun', [
    'connector/test/e2e-layer/openclaw-snapshot-bridge.ts',
  ]);
  final errors = utf8.decoder.bind(child.stderr).join();
  final output = StreamIterator(
    child.stdout.transform(utf8.decoder).transform(const LineSplitter()),
  );
  addTearDown(() async {
    await child.stdin.close();
    expect(await child.exitCode, 0, reason: await errors);
    await output.cancel();
    await directory.delete(recursive: true);
  });
  Future<Map<String, dynamic>> exchange(Map<String, dynamic> input) async {
    child.stdin.writeln(jsonEncode(input));
    expect(await output.moveNext(), isTrue);
    return jsonDecode(output.current) as Map<String, dynamic>;
  }

  final initial = await exchange({
    'directory': directory.path,
    'binding': _binding,
  });
  final page = (initial['snapshot'] as List).single as Map<String, dynamic>;
  final scope = initial['scope'] as Map<String, dynamic>;
  final entries = [
    for (final raw in page['conversations'] as List)
      hermesConversationSnapshotEntry(
        HermesRelayV3ConversationDescriptor.fromJson(
          Map<String, dynamic>.from(raw as Map),
        ),
      ),
  ];
  final agent = entries.singleWhere(
    (e) => e.origin == HermesConversationOrigin.agentThread,
  );
  final db = createTestDatabase();
  final repository = DriftHermesMessengerRepository(db);
  addTearDown(() async {
    await repository.settleIconAssignments();
    await db.close();
  });
  await repository.bindChannel(
    gatewayId: _binding,
    localDeviceId: scope['deviceId'] as String,
    channelId: agent.address.rootChannelId,
    displayName: 'OpenClaw',
  );
  await repository.adoptE2eScope(
    _binding,
    scope['deviceId'] as String,
    scope['deviceGeneration'] as String,
  );
  repository.setConversationAdmission(
    _binding,
    HermesConversationGatewayAdmission(
      deviceGeneration: scope['deviceGeneration'] as String,
      capabilityRevision: scope['capabilityRevision'] as int,
      rootChannelIds: [agent.address.rootChannelId],
    ),
  );
  await repository.applyConversationSnapshot(
    HermesConversationSnapshot(
      gatewayId: _binding,
      deviceGeneration: scope['deviceGeneration'] as String,
      capabilityRevision: scope['capabilityRevision'] as int,
      topologyRevision: page['topologyRevision'] as int,
      conversations: entries,
    ),
  );
  return _Fixture(exchange, db, repository, agent);
}

/// The app refuses an empty non-media text event, a user row over 4,096
/// characters, and a prompt edit that changes the card's body. Each refusal
/// fails the whole recovery page rather than one row. These drive the real
/// OpenClaw connector and apply its page.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'an OpenClaw Stop before the first token yields a page the app applies',
    () async {
      final fixture = await _start('oc-stop-');
      final local = await fixture.repository.findConversationId(
        gatewayId: _binding,
        channelId: fixture.agent.address.remoteConversationId,
      );
      final queued = await fixture.repository.queueText(
        conversationId: local!,
        text: 'stop canary',
      );
      final response = await fixture.exchange({
        'stopBeforeToken': true,
        'action': {
          'type': 'send_text',
          'channelId': fixture.agent.address.rootChannelId,
          'conversationId': fixture.agent.address.remoteConversationId,
          'clientMessageId': queued.clientMessageId,
          'text': 'stop canary',
        },
      });
      expect(response['stopped']['status'], 202);
      final events = await fixture.applyPage(
        response['page'] as Map<String, dynamic>,
      );
      final messages = await fixture.db.select(fixture.db.messages).get();
      expect(messages.map((m) => m.content), ['stop canary']);
      // Why the connector must never send one: the same event with empty
      // text is refused before any row is chosen, in either direction.
      for (final direction in ['hermes_to_app', 'app_to_hermes']) {
        expect(
          () => hermesE2eRemoteEvent({
            ...events.first,
            'direction': direction,
            'content': '',
          }, _binding),
          throwsA(isA<Exception>()),
        );
      }
    },
  );

  test('an OpenClaw user row of 4,097 characters yields a page the app '
      'applies; the row itself is not shown', () async {
    final fixture = await _start('oc-user-row-');
    final response = await fixture.exchange({'userRow': 4097});
    final events = await fixture.applyPage(
      response['page'] as Map<String, dynamic>,
    );
    final messages = await fixture.db.select(fixture.db.messages).get();
    expect(messages.map((m) => m.content), ['after the long row']);
    // Why the connector refuses it: the app admits a user row of at most
    // 4,096 characters, but an agent row may be longer.
    final row = events.single;
    expect(
      () => hermesE2eRemoteEvent({...row, 'content': 'u' * 4097}, _binding),
      throwsA(isA<Exception>()),
    );
    expect(
      hermesE2eRemoteEvent({...row, 'content': 'u' * 4096}, _binding).text,
      'u' * 4096,
    );
    expect(
      hermesE2eRemoteEvent({
        ...row,
        'direction': 'hermes_to_app',
        'content': 'u' * 4097,
      }, _binding).text,
      'u' * 4097,
    );
  });

  test('an OpenClaw card the Gateway fails keeps its command and closes, and '
      'the denial is a row the app applies', () async {
    final fixture = await _start('oc-denied-');
    final response = await fixture.exchange({'approvalDenied': true});
    final command = response['command'] as String;
    final reason = response['reason'] as String;
    await fixture.applyPage(response['shown'] as Map<String, dynamic>);
    final events = await fixture.applyPage(
      response['page'] as Map<String, dynamic>,
      after: response['after'] as int,
    );
    // The card edit (same body, closed), then the plain denial row.
    expect(events.map((e) => e['type']), ['message_edited', 'message_created']);
    final prompt = await fixture.db
        .select(fixture.db.hermesMessagePromptStates)
        .getSingle();
    expect(prompt.body, command);
    expect(prompt.serverState, HermesStoredPromptState.responseWindowClosed);
    expect(prompt.appliedEventId, events.first['eventId']);
    final messages = await fixture.db.select(fixture.db.messages).get();
    expect(messages.map((m) => m.content), [command, reason]);
  });
}
