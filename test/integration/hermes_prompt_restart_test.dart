// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_interactive_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_prompt.dart';
import 'package:unboundchat/features/hermes/hermes_recovery.dart';

const _deviceId = '11111111-1111-4111-8111-111111111111';
const _generation = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
const _answerId = '22222222-2222-4222-8222-222222222222';

void main() {
  test('timeout and restart permit one exact-ID replay only', () async {
    final tempDir = await Directory.systemTemp.createTemp(
      'hermes_prompt_restart_',
    );
    addTearDown(() => tempDir.delete(recursive: true));
    final file = File('${tempDir.path}/hermes.sqlite');

    var db = AppDatabase.forTesting(NativeDatabase(file));
    addTearDown(() => db.close());
    var repository = DriftHermesMessengerRepository(
      db,
      promptAnswerIdGenerator: () => _answerId,
    );
    final messageId = await _seedPrompt(repository, db);
    final first = await repository.preparePromptAnswer(
      target: await repository.loadPromptAnswerTarget(messageId),
      optionId: 'once',
      deviceId: _deviceId,
      deviceGeneration: _generation,
    );
    await repository.finishPromptAnswerAttempt(
      first,
      const HermesPromptAnswerOutcome.unknown(),
    );
    await db.close();

    db = AppDatabase.forTesting(NativeDatabase(file));
    repository = DriftHermesMessengerRepository(
      db,
      promptAnswerIdGenerator: () => '33333333-3333-4333-8333-333333333333',
    );
    await repository.recoverInterruptedPromptAnswers();
    final replays = await repository.claimResumablePromptAnswers(
      gatewayId: 'gateway-1',
      deviceId: _deviceId,
      deviceGeneration: _generation,
    );
    expect(replays, hasLength(1), reason: 'restart must claim one replay');
    final replay = replays.single;
    expect(replay.answerId, _answerId);
    expect(replay.optionId, 'once');
    expect(replay.retryCount, 1);
    await db.close();

    db = AppDatabase.forTesting(NativeDatabase(file));
    repository = DriftHermesMessengerRepository(db);
    await repository.recoverInterruptedPromptAnswers();
    expect(
      await repository.claimResumablePromptAnswers(
        gatewayId: 'gateway-1',
        deviceId: _deviceId,
        deviceGeneration: _generation,
      ),
      isEmpty,
    );
    final saved = await db.select(db.hermesMessagePromptStates).getSingle();
    expect(saved.pendingAnswerId, _answerId);
    expect(saved.pendingRetryCount, 1);
    expect(saved.pendingState, HermesStoredPromptPendingState.submitUnknown);
  });

  test('unsent restart claims retain each actual HTTP slot', () async {
    final tempDir = await Directory.systemTemp.createTemp(
      'hermes_prompt_unsent_restart_',
    );
    addTearDown(() => tempDir.delete(recursive: true));
    final file = File('${tempDir.path}/hermes.sqlite');

    var db = AppDatabase.forTesting(NativeDatabase(file));
    addTearDown(() => db.close());
    var repository = DriftHermesMessengerRepository(
      db,
      promptAnswerIdGenerator: () => _answerId,
    );
    final messageId = await _seedPrompt(repository, db);
    final prepared = await repository.preparePromptAnswer(
      target: await repository.loadPromptAnswerTarget(messageId),
      optionId: 'once',
      deviceId: _deviceId,
      deviceGeneration: _generation,
    );
    await repository.finishPromptAnswerAttempt(
      prepared,
      const HermesPromptAnswerOutcome.notSent(),
    );
    await db.close();

    db = AppDatabase.forTesting(NativeDatabase(file));
    repository = DriftHermesMessengerRepository(db);
    var firstSlot = (await repository.claimResumablePromptAnswers(
      gatewayId: 'gateway-1',
      deviceId: _deviceId,
      deviceGeneration: _generation,
    )).single;
    expect(firstSlot.answerId, _answerId);
    expect(firstSlot.retryCount, 0);
    await repository.finishPromptAnswerAttempt(
      firstSlot,
      const HermesPromptAnswerOutcome.notSent(),
    );
    await db.close();

    db = AppDatabase.forTesting(NativeDatabase(file));
    repository = DriftHermesMessengerRepository(db);
    firstSlot = (await repository.claimResumablePromptAnswers(
      gatewayId: 'gateway-1',
      deviceId: _deviceId,
      deviceGeneration: _generation,
    )).single;
    expect(firstSlot.retryCount, 0);
    await repository.finishPromptAnswerAttempt(
      firstSlot,
      const HermesPromptAnswerOutcome.unknown(),
    );
    final replaySlot = (await repository.claimResumablePromptAnswers(
      gatewayId: 'gateway-1',
      deviceId: _deviceId,
      deviceGeneration: _generation,
    )).single;
    expect(replaySlot.retryCount, 1);
    await repository.finishPromptAnswerAttempt(
      replaySlot,
      const HermesPromptAnswerOutcome.notSent(),
    );
    await db.close();

    db = AppDatabase.forTesting(NativeDatabase(file));
    repository = DriftHermesMessengerRepository(db);
    final reclaimedReplay = (await repository.claimResumablePromptAnswers(
      gatewayId: 'gateway-1',
      deviceId: _deviceId,
      deviceGeneration: _generation,
    )).single;
    expect(reclaimedReplay.retryCount, 1);
    await db.close();

    db = AppDatabase.forTesting(NativeDatabase(file));
    repository = DriftHermesMessengerRepository(db);
    await repository.recoverInterruptedPromptAnswers();
    expect(
      await repository.claimResumablePromptAnswers(
        gatewayId: 'gateway-1',
        deviceId: _deviceId,
        deviceGeneration: _generation,
      ),
      isEmpty,
    );
    final saved = await db.select(db.hermesMessagePromptStates).getSingle();
    expect(saved.pendingAnswerId, _answerId);
    expect(saved.pendingRetryCount, 1);
    expect(saved.pendingState, HermesStoredPromptPendingState.submitUnknown);
  });
}

Future<int> _seedPrompt(
  DriftHermesMessengerRepository repository,
  AppDatabase db,
) async {
  await repository.bindChannel(
    gatewayId: 'gateway-1',
    localDeviceId: _deviceId,
    channelId: 'channel-1',
    displayName: 'Helper',
  );
  await repository.adoptRecipient(
    const HermesRecipientAdoption(
      gatewayId: 'gateway-1',
      registeredRecipientId: _deviceId,
      registeredDeviceGeneration: _generation,
      protocol: HermesRecipientProtocol.version2,
      expectedStoredEpoch: HermesStoredRecipientEpoch(
        recipientId: _deviceId,
        deviceGeneration: null,
      ),
    ),
  );
  await repository.applyTopologySnapshot(
    const HermesTopologySnapshot(
      localDeviceId: _deviceId,
      gateways: [
        HermesTopologyGateway(
          gatewayId: 'gateway-1',
          channels: [
            HermesTopologyChannel(
              channelId: 'channel-1',
              displayName: 'Helper',
              archived: false,
            ),
          ],
        ),
      ],
    ),
  );
  await repository.applyRemoteEventBatch(
    gatewayId: 'gateway-1',
    nextCursor: 1,
    events: [
      HermesRemoteEvent(
        kind: HermesRemoteEventKind.message,
        channelId: 'channel-1',
        eventId: 'prompt-event',
        relayMessageId: 'prompt-message',
        sequence: 1,
        direction: HermesMessageDirection.inbound,
        text: 'Allow this action?',
        createdAt: DateTime.utc(2026, 9, 9),
        prompt: HermesPrompt(
          body: 'Allow this action?',
          promptId: 'abcdef.12345678',
          kind: HermesPromptKind.approval,
          options: const [
            HermesPromptOption(
              id: 'once',
              label: 'Allow Once',
              style: HermesPromptOptionStyle.primary,
            ),
            HermesPromptOption(
              id: 'deny',
              label: 'Deny',
              style: HermesPromptOptionStyle.danger,
            ),
          ],
          state: HermesPromptState.open,
          ownerEvidence: HermesPromptOwnerEvidence.matching,
          selectedOptionId: null,
        ),
      ),
    ],
  );
  return (await db.select(db.messages).getSingle()).id;
}
