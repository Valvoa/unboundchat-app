// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_media_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_media_playback.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_message_history.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/features/hermes/hermes_missed_messages_provider.dart';
import 'package:unboundchat/features/hermes/hermes_recovery.dart';

import '../../helpers/service_failure_logs.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_database.dart';

const _gateway = '11111111-1111-4111-8111-111111111111';
const _version = HermesMediaAssetVersion(
  '22222222-2222-4222-8222-222222222222',
  1,
);
const _identity = HermesMediaRemoteIdentity(
  accountGeneration: _gateway,
  gatewayGeneration: _gateway,
  deviceId: _gateway,
  deviceGeneration: _gateway,
);

void _expectNoPendingRow(WidgetTester tester) {
  final pending = find.byType(HermesPendingMedia);
  expect(
    find.descendant(of: pending, matching: find.byType(Text)),
    findsNothing,
  );
  expect(
    find.descendant(of: pending, matching: find.byType(TextButton)),
    findsNothing,
  );
  expect(tester.getSize(pending), Size.zero);
}

class _UnusedVault implements HermesMediaVaultPort {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Rendering must not open the recording');
}

void main() {
  setUp(initTestPreferences);

  for (final failBeforeSettlement in [false, true]) {
    testWidgets(
      'own voice receipt stays hidden except for failure: $failBeforeSettlement',
      (tester) async {
        final logs = captureServiceFailureLogs();
        late AppDatabase db;
        late DriftHermesMessengerRepository repository;
        addTearDown(() => tester.runAsync(db.close));
        late int conversation;
        late HermesQueuedText queued;
        late HermesRemoteEvent echo;
        await tester.runAsync(() async {
          db = createTestDatabase();
          repository = DriftHermesMessengerRepository(db);
          await repository.adoptRecipient(
            const HermesRecipientAdoption(
              gatewayId: _gateway,
              registeredRecipientId: _gateway,
              registeredDeviceGeneration: _gateway,
              protocol: HermesRecipientProtocol.version2,
              expectedStoredEpoch: null,
            ),
          );
          await repository.applyTopologySnapshot(
            const HermesTopologySnapshot(
              localDeviceId: _gateway,
              gateways: [
                HermesTopologyGateway(
                  gatewayId: _gateway,
                  channels: [
                    HermesTopologyChannel(
                      channelId: _gateway,
                      displayName: 'Synthetic',
                      archived: false,
                    ),
                  ],
                ),
              ],
            ),
          );
          conversation = (await repository.findConversationId(
            gatewayId: _gateway,
            channelId: _gateway,
          ))!;
          // SQL proof only: this test exercises receipt publication and rendering,
          // never file verification or native playback.
          await db
              .into(db.hermesMediaAssets)
              .insert(
                HermesMediaAssetsCompanion.insert(
                  assetId: _version.assetId,
                  generation: _version.generation,
                  direction: HermesMessageDirection.outbound,
                  kind: HermesMediaKind.voice,
                  mimeType: 'audio/wav',
                  displayName: 'voice.wav',
                  plaintextSize: const Value(100),
                  plaintextSha256: Value('ab' * 32),
                  localCiphertextSize: const Value(260),
                  localCiphertextSha256: Value('cd' * 32),
                  envelopeVersion: const Value(1),
                  keyVersion: const Value(1),
                  localName: '${_version.assetId}.uhm',
                  state: HermesMediaAssetState.ready,
                  createdAt: DateTime.now(),
                  updatedAt: DateTime.now(),
                ),
              );
          queued = await repository.queueMedia(
            conversationId: conversation,
            asset: _version,
          );
          echo = HermesRemoteEvent(
            kind: HermesRemoteEventKind.message,
            channelId: _gateway,
            eventId: '33333333-3333-4333-8333-333333333333',
            relayMessageId: queued.clientMessageId,
            clientMessageId: queued.clientMessageId,
            sequence: 1,
            direction: HermesMessageDirection.outbound,
            text: '',
            createdAt: DateTime.now(),
            media: HermesMediaEvent(
              mediaId: _version.assetId,
              kind: HermesMediaKind.voice,
              mimeType: 'audio/wav',
              displayName: 'voice.wav',
              size: 100,
              sha256: 'ab' * 32,
              deviceId: _gateway,
              deviceGeneration: _gateway,
              capabilityRevision: 1,
              responsibility: HermesMediaResponsibility.mediaRequired,
            ),
          );
        });
        final messages = (await tester.runAsync(
          () => repository.watchConversationMessages(conversation).first,
        ))!;
        expect(messages.single.content, isEmpty);
        final pending = StreamController<List<HermesPendingMediaFile>>();
        addTearDown(pending.close);
        final media = await tester.runAsync(
          () => repository.watchMessageMedia(queued.localMessageId).first,
        );
        final historyController = HermesMessageHistoryController();
        final actions = <bool>[];
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              hermesMissedMessagesProvider(
                conversation,
              ).overrideWith((ref) => Stream.value(const [])),
              hermesMediaPickerProvider.overrideWithValue(null),
              hermesMediaVaultProvider.overrideWithValue(_UnusedVault()),
              hermesMessageMediaProvider.overrideWith(
                (ref, id) => Stream.value(media),
              ),
              hermesPendingMediaProvider(
                conversation,
              ).overrideWith((ref) => pending.stream),
              hermesPendingMediaActionProvider.overrideWithValue((
                file,
                decline, {
                callerIsCurrent,
              }) async {
                actions.add(decline);
              }),
            ],
            child: Scaffold(
              body: Column(
                children: [
                  Expanded(
                    child: HermesMessageHistory(
                      messages: messages,
                      controller: historyController,
                      mediaEnabled: true,
                      deliveryByMessageId: {
                        queued.localMessageId: HermesMessageDelivery(
                          localMessageId: queued.localMessageId,
                          status: HermesMessageDeliveryStatus.sending,
                          canRetry: false,
                          canCancel: true,
                        ),
                      },
                    ),
                  ),
                  HermesPendingMedia(conversationId: conversation),
                ],
              ),
            ),
          ),
        );
        Future<void> flush() async {
          await tester.pump();
          await tester.pump();
        }

        await flush();
        expect(find.byType(HermesMediaPlayback), findsOneWidget);
        expect(find.text('voice.wav'), findsNothing);
        _expectNoPendingRow(tester);
        late HermesMediaReceipt receipt;
        late HermesGatewayRecoverySnapshot recovery;
        await tester.runAsync(() async {
          final attempt = (await repository.claimEligibleOutboxAttempts(
            _gateway,
          )).attempts.single;
          final transfer = (await repository.prepareOutboundMedia(
            outbox: attempt,
            identity: _identity,
          ))!;
          await repository.finishOutboundMedia(
            outbox: attempt,
            transfer: transfer,
            state: HermesMediaTransferState.ready,
            relayMediaId: _version.assetId,
            acceptance: HermesOutboxAcceptance(
              relayMessageId: queued.clientMessageId,
              eventId: echo.eventId,
              sequence: 1,
            ),
          );
          recovery = (await repository.loadGatewayRecovery(_gateway))!;
          receipt = (await repository.prepareMediaReceipt(
            recovery: recovery.fence,
            identity: _identity,
            event: echo,
          ))!;
          final files = await repository.watchPendingMedia(conversation).first;
          expect(files.single.transferring, isTrue);
          expect(files.single.settling, isFalse);
          expect(files.single.asset.version, _version);
          pending.add(files);
        });
        await flush();
        expect(find.byType(HermesMediaPlayback), findsOneWidget);
        expect(find.text('voice.wav'), findsNothing);
        _expectNoPendingRow(tester);

        if (failBeforeSettlement) {
          await tester.runAsync(() async {
            await repository.finishMediaReceipt(
              receipt,
              failure: HermesMediaReasonCode.unavailable,
            );
            final files = await repository
                .watchPendingMedia(conversation)
                .first;
            expect(files.single.transferring, isFalse);
            expect(files.single.settling, isFalse);
            pending.add(files);
          });
          await flush();
          expect(find.byType(HermesMediaPlayback), findsOneWidget);
          expect(find.text('voice.wav'), findsNothing);
          expect(find.text('File unavailable'), findsOneWidget);
          await tester.tap(find.text('Retry'));
          await tester.pump();
          await tester.tap(find.text('Skip this file'));
          await tester.pump();
          expect(actions, [false, true]);
          expect(
            logs.where((line) => line.contains('state=waiting')),
            contains(contains('visible=true')),
          );
          await tester.runAsync(() async {
            expect(
              await repository.requestRecipientMediaHistory(
                gatewayId: _gateway,
                receiptId: receipt.id,
                transferFence: receipt.transferFence,
                identity: _identity,
                assetVersion: _version,
                requireCurrent: () {},
              ),
              isTrue,
            );
            receipt = (await repository.prepareMediaReceipt(
              recovery: recovery.fence,
              identity: _identity,
              event: echo,
            ))!;
            pending.add(await repository.watchPendingMedia(conversation).first);
          });
          await flush();
          _expectNoPendingRow(tester);
        }

        await tester.runAsync(() async {
          await repository.finishMediaReceipt(receipt, verified: receipt.asset);
          final files = await repository.watchPendingMedia(conversation).first;
          expect(files.single.transferring, isFalse);
          expect(files.single.settling, isTrue);
          pending.add(files);
        });
        await flush();
        expect(find.byType(HermesMediaPlayback), findsOneWidget);
        expect(find.text('voice.wav'), findsNothing);
        _expectNoPendingRow(tester);

        await tester.runAsync(() async {
          await repository.persistNormalRealPage(
            HermesRecoveryRealPage(
              fence: recovery.fence,
              requestedAfterCursor: 0,
              nextCursor: 1,
              events: [echo.withMediaReceipt(receipt)],
            ),
          );
          pending.add(await repository.watchPendingMedia(conversation).first);
        });
        await flush();
        expect(find.byType(HermesMediaPlayback), findsOneWidget);
        expect(find.text('voice.wav'), findsNothing);
        _expectNoPendingRow(tester);
        expect(
          logs.where((line) => line.contains('route=voice_receipt')),
          isNotEmpty,
        );
        for (final state in ['transferring', 'settling']) {
          expect(
            logs.where((line) => line.contains('state=$state')),
            contains(contains('visible=false')),
          );
        }
        expect(logs.any((line) => line.contains('voice.wav')), isFalse);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        historyController.dispose();
      },
    );
  }

  for (final direction in HermesMessageDirection.values) {
    for (final kind in [HermesMediaKind.voice, HermesMediaKind.document]) {
      testWidgets('pending media preserves recovery: $direction $kind', (
        tester,
      ) async {
        final logs = captureServiceFailureLogs();
        final pending = StreamController<List<HermesPendingMediaFile>>();
        addTearDown(pending.close);
        HermesPendingMediaFile file(
          bool transferring, {
          bool settling = false,
        }) => HermesPendingMediaFile(
          receiptId: 1,
          transferFence: 2,
          gatewayId: _gateway,
          transferring: transferring,
          settling: settling,
          asset: HermesStoredMedia(
            version: _version,
            direction: direction,
            kind: kind,
            mimeType: kind == HermesMediaKind.voice
                ? 'audio/wav'
                : 'text/plain',
            displayName: kind == HermesMediaKind.voice
                ? 'voice.wav'
                : 'file.txt',
            state: HermesMediaAssetState.ready,
            size: 100,
            sha256: null,
            ciphertextSize: null,
            ciphertextSha256: null,
          ),
        );
        final actions = <bool>[];
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              hermesPendingMediaProvider(
                3,
              ).overrideWith((ref) => pending.stream),
              hermesPendingMediaActionProvider.overrideWithValue((
                file,
                decline, {
                callerIsCurrent,
              }) async {
                actions.add(decline);
              }),
            ],
            child: const Scaffold(body: HermesPendingMedia(conversationId: 3)),
          ),
        );
        pending.add([file(true)]);
        await tester.pump();
        await tester.pump();
        expect(find.text('voice.wav'), findsNothing);
        final ownVoice =
            direction == HermesMessageDirection.outbound &&
            kind == HermesMediaKind.voice;
        if (ownVoice) {
          _expectNoPendingRow(tester);
        } else {
          expect(find.text('Loading...'), findsOneWidget);
          expect(find.text('Skip this file'), findsOneWidget);
          expect(
            tester
                .widget<TextButton>(find.widgetWithText(TextButton, 'Retry'))
                .onPressed,
            isNull,
          );
        }
        expect(
          find.text('file.txt'),
          kind == HermesMediaKind.document ? findsOneWidget : findsNothing,
        );
        pending.add([file(false, settling: true)]);
        await tester.pump();
        await tester.pump();
        if (ownVoice) {
          _expectNoPendingRow(tester);
        } else {
          expect(find.text('File unavailable'), findsOneWidget);
          expect(find.text('Retry'), findsOneWidget);
          expect(find.text('Skip this file'), findsOneWidget);
        }
        expect(
          find.text('file.txt'),
          kind == HermesMediaKind.document ? findsOneWidget : findsNothing,
        );
        pending.add([file(false)]);
        await tester.pump();
        await tester.pump();
        expect(find.text('voice.wav'), findsNothing);
        expect(find.text('File unavailable'), findsOneWidget);
        await tester.tap(find.text('Retry'));
        await tester.pump();
        expect(actions, [false]);
        await tester.tap(find.text('Skip this file'));
        await tester.pump();
        expect(actions, [false, true]);
        final observations = logs
            .where(
              (line) =>
                  line.contains('event=ui.hermes_media_pending.observed ') &&
                  !line.contains('state=absent'),
            )
            .toList();
        expect(observations, hasLength(3));
        expect(observations.first, contains('visible=${!ownVoice}'));
        expect(observations[1], contains('state=settling'));
        expect(observations[1], contains('visible=${!ownVoice}'));
        expect(observations.last, contains('visible=true'));
        expect(logs.any((line) => line.contains('voice.wav')), isFalse);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      });
    }
  }

  testWidgets('agent words containing voice.wav stay visible', (tester) async {
    final message = Message(
      id: 7,
      conversationId: 3,
      role: MessageRole.assistant,
      content: 'I received voice.wav. Here is the transcription.',
      status: MessageStatus.sent,
      createdAt: DateTime.now(),
      webSearchUsed: false,
      localRevision: 1,
      pendingSync: false,
      isDeleted: false,
    );
    final controller = HermesMessageHistoryController();
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          hermesMissedMessagesProvider(
            3,
          ).overrideWith((ref) => Stream.value(const [])),
          hermesMediaVaultProvider.overrideWithValue(null),
          hermesMediaPickerProvider.overrideWithValue(null),
          hermesMessageMediaProvider.overrideWith(
            (ref, id) => Stream.value(null),
          ),
        ],
        child: Scaffold(
          body: HermesMessageHistory(
            messages: [message],
            controller: controller,
            mediaEnabled: true,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('I received voice.wav.'), findsWidgets);
    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
  });
}
