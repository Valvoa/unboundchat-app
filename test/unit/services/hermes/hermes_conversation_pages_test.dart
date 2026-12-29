// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_repository.dart';
import 'package:unboundchat/services/hermes/hermes_conversation_wire.dart';
import 'package:unboundchat/services/hermes/hermes_relay_protocol_v3.dart';

import '../../../helpers/test_database.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final (engine, count) in [('hermes', 250), ('openclaw', 150)]) {
    test(
      '$engine encrypted snapshot pages $count conversations into Drift',
      () async {
        final directory = await Directory.systemTemp.createTemp(
          'conversation-pages-',
        );
        final child = await Process.start('bun', [
          'connector/test/e2e-layer/conversation-pages-bridge.ts',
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
        child.stdin.writeln(
          jsonEncode({
            'directory': directory.path,
            'engine': engine,
            'count': count,
          }),
        );
        expect(
          await output.moveNext(),
          isTrue,
          reason: 'Connector snapshot failed',
        );
        final result = jsonDecode(output.current) as Map<String, dynamic>;
        final pages = [
          for (final raw in result['pages'] as List)
            HermesRelayV3ConversationListPage.fromJson(
              Map<String, Object?>.from(raw as Map),
            ),
        ];
        expect(pages, hasLength((count / 100).ceil()));
        final scope = result['scope'] as Map<String, dynamic>;
        final binding = result['binding'] as String;
        final db = createTestDatabase();
        final repository = DriftHermesMessengerRepository(db);
        addTearDown(() async {
          await repository.settleIconAssignments();
          await db.close();
        });
        final root = pages.first.conversations.first.channelId;
        await repository.bindChannel(
          gatewayId: binding,
          localDeviceId: scope['deviceId'] as String,
          channelId: root,
          displayName: engine,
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
            rootChannelIds: [root],
          ),
        );
        HermesConversationSnapshot snapshot(
          List<HermesRelayV3ConversationDescriptor> entries,
          int revision,
        ) => HermesConversationSnapshot(
          gatewayId: binding,
          deviceGeneration: scope['deviceGeneration'] as String,
          capabilityRevision: scope['capabilityRevision'] as int,
          topologyRevision: revision,
          conversations: entries.map(hermesConversationSnapshotEntry).toList(),
        );

        // Seed a previously known conversation absent from the new snapshot and
        // one that is still present, but appears only on the final page.
        const absentId = '99999999-9999-4999-8999-999999999999';
        final absent = HermesRelayV3ConversationDescriptor.fromJson({
          ...pages.last.conversations.first.toJson(),
          'conversationId': absentId,
          'threadId': absentId,
          'legacyChannelId': null,
          'origin': 'agent_thread',
        });
        expect(
          (await repository.applyConversationSnapshot(
            snapshot([absent, pages.last.conversations.last], 0),
          )).outcome,
          HermesConversationOutcome.accepted,
        );
        final draft = (await repository.createConversationDraft(
          binding,
        )).value!;
        final entries = <HermesRelayV3ConversationDescriptor>[];
        final topology = pages.first.topologyRevision;
        for (final page in pages) {
          expect(page.topologyRevision, topology);
          entries.addAll(page.conversations);
          final complete = page.nextAfter == null;
          // The repository contract accepts the accumulated list when complete,
          // matching the app's E2E topology refresh rather than just the last page.
          final applied = await repository.applyConversationSnapshot(
            snapshot(entries, topology),
            complete: complete,
          );
          expect(applied.outcome, HermesConversationOutcome.accepted);
          final rows = await db.select(db.hermesChannelBindings).get();
          expect(
            rows.singleWhere((r) => r.channelId == absentId).availability,
            complete
                ? HermesChannelAvailability.missing
                : HermesChannelAvailability.available,
          );
          expect(
            rows
                .singleWhere(
                  (r) =>
                      r.channelId ==
                      pages.last.conversations.last.conversationId,
                )
                .availability,
            HermesChannelAvailability.available,
          );
          expect(
            rows
                .singleWhere(
                  (r) => r.conversationId == draft.localConversationId,
                )
                .availability,
            HermesChannelAvailability.available,
          );
          expect(
            (await db.select(db.hermesGatewayAccounts).getSingle())
                .conversationTopologyRevision,
            complete ? topology : 0,
          );
        }
        expect(entries, hasLength(count));
        // A delayed older complete snapshot cannot reconcile the newer list.
        expect(
          (await repository.applyConversationSnapshot(
            snapshot([], topology - 1),
          )).outcome,
          HermesConversationOutcome.accepted,
        );
        expect(
          (await db.select(db.hermesGatewayAccounts).getSingle())
              .conversationTopologyRevision,
          topology,
        );
        final rows = await db.select(db.hermesChannelBindings).get();
        expect(rows, hasLength(count + 2));
        expect(
          rows.where(
            (r) => r.availability == HermesChannelAvailability.available,
          ),
          hasLength(count + 1),
        );
      },
      // This runs real connector RPCs/encryption and durable database work.
      // Keep an integration hang bound; readiness itself awaits owned work.
      timeout: const Timeout(Duration(minutes: 2)),
    );
  }
}
