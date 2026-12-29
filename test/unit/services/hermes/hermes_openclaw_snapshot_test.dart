// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_repository.dart';
import 'package:unboundchat/features/hermes/hermes_recovery.dart';
import 'package:unboundchat/services/hermes/hermes_conversation_wire.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_event_projection.dart';
import 'package:unboundchat/services/hermes/hermes_relay_protocol_v3.dart';

import '../../../helpers/test_database.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final root in [false, true]) {
    test(
      'hosted OpenClaw root=$root snapshot, phone send and streamed reply apply',
      () async {
        const binding = 'gw-0123456789abcdef0123456789abcdef';
        final directory = await Directory.systemTemp.createTemp('oc-snapshot-');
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
        Future<Map<String, dynamic>> exchange(
          Map<String, dynamic> input,
        ) async {
          child.stdin.writeln(jsonEncode(input));
          expect(await output.moveNext(), isTrue);
          return jsonDecode(output.current) as Map<String, dynamic>;
        }

        final initial = await exchange({
          'directory': directory.path,
          'binding': binding,
        });
        final page =
            (initial['snapshot'] as List).single as Map<String, dynamic>;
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
          (e) =>
              e.origin ==
              (root
                  ? HermesConversationOrigin.legacy
                  : HermesConversationOrigin.agentThread),
        );
        expect(agent.address.gatewayId, binding);
        expect(agent.revision, 1);
        expect(
          agent.threadId,
          root ? null : agent.address.remoteConversationId,
        );
        expect(
          agent.legacyChannelId,
          root ? agent.address.remoteConversationId : null,
        );
        final db = createTestDatabase();
        final repository = DriftHermesMessengerRepository(db);
        addTearDown(() async {
          await repository.settleIconAssignments();
          await db.close();
        });
        await repository.bindChannel(
          gatewayId: binding,
          localDeviceId: scope['deviceId'] as String,
          channelId: agent.address.rootChannelId,
          displayName: 'OpenClaw',
        );
        await repository.adoptE2eScope(
          binding,
          scope['deviceId'] as String,
          scope['deviceGeneration'] as String,
        );
        repository.setConversationAdmission(
          binding,
          HermesConversationGatewayAdmission(
            deviceGeneration: scope['deviceGeneration'] as String,
            capabilityRevision: scope['capabilityRevision'] as int,
            rootChannelIds: [agent.address.rootChannelId],
          ),
        );
        await repository.applyConversationSnapshot(
          HermesConversationSnapshot(
            gatewayId: binding,
            deviceGeneration: scope['deviceGeneration'] as String,
            capabilityRevision: scope['capabilityRevision'] as int,
            topologyRevision: page['topologyRevision'] as int,
            conversations: entries,
          ),
        );
        final local = await repository.findConversationId(
          gatewayId: binding,
          channelId: agent.address.remoteConversationId,
        );
        expect(local, isNotNull);
        final queued = await repository.queueText(
          conversationId: local!,
          text: 'phone canary',
        );
        final response = await exchange({
          'action': {
            'type': 'send_text',
            'channelId': agent.address.rootChannelId,
            'conversationId': agent.address.remoteConversationId,
            'clientMessageId': queued.clientMessageId,
            'text': 'phone canary',
          },
        });
        expect(response['sends'], 1);
        final refreshed = response['snapshot'] as Map<String, dynamic>;
        // Root addresses are immutable too. A subsequent metadata revision must
        // still apply strictly, without relying on descriptor quarantine.
        await repository.applyConversationSnapshot(
          HermesConversationSnapshot(
            gatewayId: binding,
            deviceGeneration: scope['deviceGeneration'] as String,
            capabilityRevision: scope['capabilityRevision'] as int,
            topologyRevision: refreshed['topologyRevision'] as int,
            conversations: [
              for (final raw in refreshed['conversations'] as List)
                hermesConversationSnapshotEntry(
                  HermesRelayV3ConversationDescriptor.fromJson(
                    Map<String, dynamic>.from(raw as Map),
                  ),
                ),
            ],
          ),
        );
        final events = response['page']['events'] as List;
        expect(events, hasLength(3));
        final recovery = (await repository.loadGatewayRecovery(binding))!;
        final applied = await repository.persistNormalRealPage(
          HermesRecoveryRealPage(
            fence: recovery.fence,
            requestedAfterCursor: 0,
            nextCursor: 3,
            events: [
              for (final raw in events)
                hermesE2eRemoteEvent(
                  Map<String, dynamic>.from(raw as Map),
                  binding,
                ),
            ],
          ),
        );
        expect(applied.receiveCursor, 3);
        final messages = await db.select(db.messages).get();
        expect(messages, hasLength(2));
        expect(messages.last.content, 'OpenClaw reply');
        expect(messages.every((m) => m.conversationId == local), isTrue);
      },
    );
  }
}
