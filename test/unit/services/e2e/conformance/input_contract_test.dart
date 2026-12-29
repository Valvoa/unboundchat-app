// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_repository.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';

void main() {
  final vectors = protocolMap(
    jsonDecode(
      File(
        'test/fixtures/hermes_e2e_hardening/vectors.json',
      ).readAsStringSync(),
    ),
  );
  final manifest = protocolMap(
    jsonDecode(
      File('test/fixtures/hermes_e2e_hardening/cases.json').readAsStringSync(),
    ),
  );
  const gateway = '11111111-1111-4111-8111-111111111111';
  const root = '22222222-2222-4222-8222-222222222222';
  const generation = '33333333-3333-4333-8333-333333333333';
  late AppDatabase db;
  late DriftHermesMessengerRepository repo;
  setUp(() async {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    repo = DriftHermesMessengerRepository(db);
    await repo.bindChannel(
      gatewayId: gateway,
      localDeviceId: generation,
      channelId: root,
      displayName: 'Contract root',
    );
    await db
        .update(db.hermesGatewayAccounts)
        .write(
          const HermesGatewayAccountsCompanion(
            deviceGeneration: Value(generation),
            availability: Value(HermesGatewayAvailability.available),
          ),
        );
    repo.setConversationAdmission(
      gateway,
      const HermesConversationGatewayAdmission(
        deviceGeneration: generation,
        capabilityRevision: 1,
        rootChannelIds: [root],
      ),
    );
  });
  tearDown(() => db.close());

  Future<String> snapshot() async {
    final tables = await db
        .customSelect(
          "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name",
        )
        .get();
    final rows = <String, dynamic>{};
    for (final table in tables) {
      final name = table.read<String>('name');
      rows[name] = (await db.customSelect('SELECT * FROM "$name"').get())
          .map((r) => r.data)
          .toList();
    }
    // Failure output contains only hashes, never the private first-message text.
    return hex(await sha256(utf8.encode(jsonEncode(rows))));
  }

  for (final vector in vectors['inputs']) {
    test(
      '${vector['id']}: real repository keeps all rows on refusal',
      () async {
        final expected = (manifest['cases'] as List).singleWhere(
          (v) => v['id'] == vector['id'],
        );
        final firstText =
            vector['firstText'] as String? ?? 'cross-stack-private';
        final created = (await repo.createConversationWithText(
          gateway,
          firstText,
        )).value!;
        final id = created.localConversationId;
        if (vector['operation'] == 'delete') {
          final before = await snapshot();
          final result = await repo.deleteConversation(id);
          expect(result.outcome, HermesConversationOutcome.rejected);
          expect(result.code, expected['errorCode']);
          expect(await snapshot(), before);
          expect(
            (await repo.loadConversationAddress(id)).outcome,
            HermesConversationOutcome.accepted,
          );
          expect(
            await db.select(db.hermesConversationMutations).get(),
            isEmpty,
          );
        } else {
          for (final title in vector['titles']) {
            final before = await snapshot();
            final result = await repo.renameConversation(
              id,
              title: title as String,
            );
            expect(result.outcome, HermesConversationOutcome.rejected);
            expect(result.code, expected['errorCode']);
            expect(await snapshot(), before);
          }
          final valid = await repo.renameConversation(
            id,
            title: 'A real title',
          );
          expect(valid.value, isNotNull);
          expect(
            await db.select(db.hermesConversationMutations).get(),
            hasLength(1),
          );
        }
      },
    );
  }
}
