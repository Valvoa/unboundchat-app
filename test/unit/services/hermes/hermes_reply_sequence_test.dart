// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_recovery.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_event_projection.dart';

import '../../../helpers/test_database.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'real connector stock turn acknowledgements and streamed reply apply',
    () async {
      final directory = await Directory.systemTemp.createTemp('hermes-reply-');
      addTearDown(() => directory.delete(recursive: true));
      final result = await Process.run('bun', [
        'connector/test/e2e-layer/reply-sequence-bridge.ts',
        directory.path,
      ]);
      expect(result.exitCode, 0, reason: '${result.stderr}');
      final sequence =
          jsonDecode(result.stdout as String) as Map<String, dynamic>;
      final events = sequence['page']['events'] as List;
      final first = events.first as Map<String, dynamic>;
      final gateway = first['gatewayId'] as String;
      final db = createTestDatabase();
      final repository = DriftHermesMessengerRepository(db);
      addTearDown(() async {
        await repository.settleIconAssignments();
        await db.close();
      });
      await repository.bindChannel(
        gatewayId: gateway,
        localDeviceId: '11111111-1111-4111-8111-111111111111',
        channelId: first['conversationId'] as String,
        displayName: 'Agent',
      );
      final snapshot = await repository.adoptRecipient(
        HermesRecipientAdoption(
          gatewayId: gateway,
          registeredRecipientId: '11111111-1111-4111-8111-111111111111',
          registeredDeviceGeneration: '22222222-2222-4222-8222-222222222222',
          protocol: HermesRecipientProtocol.version2,
          expectedStoredEpoch: const HermesStoredRecipientEpoch(
            recipientId: '11111111-1111-4111-8111-111111111111',
            deviceGeneration: null,
          ),
        ),
      );
      final applied = await repository.persistNormalRealPage(
        HermesRecoveryRealPage(
          fence: snapshot.fence,
          requestedAfterCursor: 0,
          nextCursor: events.length,
          events: [
            for (final raw in events)
              hermesE2eRemoteEvent(
                Map<String, dynamic>.from(raw as Map),
                gateway,
              ),
          ],
        ),
      );
      expect(applied.receiveCursor, 8);
      expect(applied.pendingAckCursor, 8);
      final messages = await db.select(db.messages).get();
      expect(messages, hasLength(2));
      expect(messages.map((m) => m.role), [
        MessageRole.user,
        MessageRole.assistant,
      ]);
      expect(messages.last.content, 'PONG');
    },
  );
}
