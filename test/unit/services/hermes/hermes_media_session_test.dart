// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:dio/dio.dart';
import 'package:unboundchat/services/hermes/hermes_transfer_admission.dart';

import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/utils/log_ref.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/services/hermes/hermes_relay_client.dart';
import 'package:unboundchat/services/hermes/hermes_relay_media.dart';
import 'package:unboundchat/services/hermes/hermes_relay_protocol.dart';
import 'package:unboundchat/services/hermes/hermes_relay_session.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';

import '../../../helpers/test_database.dart';
import '../../../helpers/controlled_hermes_media_repository.dart';
import '../../../helpers/hermes_media_relay_fixture.dart';

const _id = mediaRelayFixtureId;
const _version = mediaVaultFixtureVersion;
final _hash = mediaVaultFixtureSha256;
final _protocol = mediaRelayFixtureProtocol;
String _channel(int n) => mediaRelayFixtureChannel(n);

void main() {
  late AppDatabase db;
  late DriftHermesMessengerRepository repository;
  late ControlledHermesMediaRepository controlledRepository;
  late MediaRelayFixture relay;
  late MediaVaultFixture vault;
  late HermesRelaySession session;
  String? currentAccount;
  setUp(() async {
    db = createTestDatabase();
    currentAccount = 'synthetic';
    repository = DriftHermesMessengerRepository(db);
    controlledRepository = ControlledHermesMediaRepository(repository);
    relay = MediaRelayFixture();
    vault = MediaVaultFixture();
    session = HermesRelaySession(
      repository: controlledRepository,
      relay: relay,
      mediaVault: vault,
      outboxRetryDelays: const [Duration(milliseconds: 20)],
      acceptedCapabilities: {
        ...hermesRelaySupportedCapabilities,
        HermesRelayProtocolCapability.privateMedia,
      },
      identityGuard: SyncIdentityGuard(
        identity: LocalDataIdentity.authenticated('synthetic'),
        currentSupabaseUserId: () => currentAccount,
      ),
    );
    await db
        .into(db.hermesMediaAssets)
        .insert(
          HermesMediaAssetsCompanion.insert(
            assetId: _version.assetId,
            generation: 1,
            direction: HermesMessageDirection.outbound,
            kind: HermesMediaKind.document,
            mimeType: 'text/plain',
            displayName: 'Synthetic.txt',
            plaintextSize: const Value(3),
            plaintextSha256: Value(_hash),
            localName: '${_version.assetId}.uhm',
            localCiphertextSize: const Value(163),
            localCiphertextSha256: Value('ab' * 32),
            envelopeVersion: const Value(1),
            keyVersion: const Value(1),
            state: HermesMediaAssetState.ready,
            createdAt: DateTime.now(),
            updatedAt: DateTime.now(),
          ),
        );
    await session.start(localDeviceId: _id);
  });
  tearDown(() async {
    await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    await db.close();
  });
  Future<HermesQueuedText> queue(int channel) async {
    final conversation = await repository.findConversationId(
      gatewayId: _id,
      channelId: _channel(channel),
    );
    expect(conversation, isNotNull);
    return repository.queueMedia(
      conversationId: conversation!,
      asset: _version,
      caption: 'Synthetic',
    );
  }

  for (final interruption in ['topology', 'reconnect']) {
    test(
      'streamed upload survives $interruption while gateway is not ready',
      () async {
        final firstChunk = Completer<void>();
        final nextChunk = Completer<void>();
        final bytesDone = Completer<Object?>();
        final adapter = HermesTransferHttpClientAdapter(
          baseUri: Uri.parse('https://relay.example.test'),
          delegate: _UploadAdapter(firstChunk, nextChunk),
        );
        relay.media.consumeUpload = (source) async {
          final uri = Uri.parse(
            'https://relay.example.test/v1/relay/gateways/$_id/media',
          );
          final options = RequestOptions(
            path: uri.toString(),
            method: 'POST',
            extra: hermesTransferDispatchIntent('POST', uri, null),
          );
          try {
            await adapter.fetch(options, source.map(Uint8List.fromList), null);
            bytesDone.complete(null);
          } catch (error) {
            bytesDone.complete(error);
            rethrow;
          }
        };
        await queue(0);
        await firstChunk.future;
        relay.registrationEntered = Completer<void>();
        relay.registrationRelease = Completer<void>();
        Future<void>? refresh;
        if (interruption == 'topology') {
          refresh = session.synchronizeNow();
        } else {
          await relay.sockets.last.close();
        }
        await relay.registrationEntered!.future;
        nextChunk.complete();
        try {
          expect(
            await bytesDone.future.timeout(const Duration(seconds: 2)),
            isNull,
          );
        } finally {
          relay.registrationRelease!.complete();
        }
        await refresh;
        await _until(() => relay.media.uploads.isNotEmpty);
        relay.media.release(0);
        await _until(() => relay.media.sent.isNotEmpty);
        await session.waitForIdle();
        expect(relay.media.uploads, hasLength(1));
        expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
      },
    );
  }

  Future<void> withoutProfile() async {
    await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    relay.protocol = HermesRelayProtocolDescriptor.fromJson({
      'protocolVersion': 2,
      'capabilities': [
        'typed_text_actions',
        'typed_text_events',
        'history_gaps',
      ],
      'actions': ['send_text'],
      'eventTypes': ['message_created', 'message_edited'],
    });
    session = HermesRelaySession(
      repository: controlledRepository,
      relay: relay,
      outboxRetryDelays: const [Duration(milliseconds: 20)],
      identityGuard: SyncIdentityGuard(
        identity: LocalDataIdentity.authenticated('synthetic'),
        currentSupabaseUserId: () => currentAccount,
      ),
    );
    await session.start(localDeviceId: _id);
  }

  test(
    'diagnostic media guard reports the missing profile on send and Retry',
    () async {
      await withoutProfile();
      final events = <(String, Map<String, Object?>?)>[];
      AppLogger.instance.installBreadcrumbSink((name, {category, type, data}) {
        if (name.startsWith('sync.hermes_outbox.')) events.add((name, data));
      });
      addTearDown(AppLogger.instance.clearBreadcrumbSink);
      final queued = await queue(0);
      await _until(
        () async =>
            (await db.select(db.hermesOutboxItems).getSingle()).state ==
            HermesOutboxState.failed,
      );
      await session.waitForIdle();
      await repository.retryMessage(queued.localMessageId);
      await _until(
        () async =>
            (await db.select(db.hermesOutboxItems).getSingle()).state ==
            HermesOutboxState.failed,
      );
      await session.waitForIdle();
      expect(relay.media.contextCalls, 0);
      expect(events.where((e) => e.$1.endsWith('.started')), hasLength(2));
      expect(
        events.where((e) => e.$2?['reason'] == 'media_profile_unavailable'),
        hasLength(2),
      );
      expect(
        events.where((e) => e.$2?['outcome'] == 'permanent'),
        hasLength(2),
      );
      expect(events.toString(), isNot(contains('Synthetic')));
    },
  );

  test('diagnostic media guard reports a missing vault', () async {
    await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    session = HermesRelaySession(
      repository: controlledRepository,
      relay: relay,
      acceptedCapabilities: {
        ...hermesRelaySupportedCapabilities,
        HermesRelayProtocolCapability.privateMedia,
      },
      identityGuard: SyncIdentityGuard(
        identity: LocalDataIdentity.authenticated('synthetic'),
        currentSupabaseUserId: () => currentAccount,
      ),
    );
    await session.start(localDeviceId: _id);
    final events = <Map<String, Object?>?>[];
    AppLogger.instance.installBreadcrumbSink((name, {category, type, data}) {
      if (name == LogEvents.syncHermesOutboxFailed.id) events.add(data);
    });
    addTearDown(AppLogger.instance.clearBreadcrumbSink);
    await queue(0);
    await _until(() => events.isNotEmpty);
    await session.waitForIdle();
    expect(events.single?['reason'], 'media_vault_unavailable');
    expect(relay.media.contextCalls, 0);
  });

  test(
    'stale text without a profile reads the actual profile before retry',
    () async {
      await withoutProfile();
      relay.textFailures = 1;
      final reads = relay.profileReads;
      final conversation = await repository.findConversationId(
        gatewayId: _id,
        channelId: _channel(0),
      );
      await repository.queueText(conversationId: conversation!, text: 'stock');
      await _until(() => relay.textSent.length >= 2);
      await session.waitForIdle();
      expect(relay.profileReads, greaterThan(reads));
      expect(relay.textProfiles, [(null, null, null), (_id, _id, 2)]);
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
    },
  );

  for (final withProfile in [false, true]) {
    test(
      'V2 text ${withProfile ? "with" : "without"} profile uses its real tuple',
      () async {
        if (!withProfile) await withoutProfile();
        final conversation = await repository.findConversationId(
          gatewayId: _id,
          channelId: _channel(0),
        );
        await repository.queueText(
          conversationId: conversation!,
          text: 'stock',
        );
        await _until(() => relay.textSent.isNotEmpty);
        await session.waitForIdle();
        expect(
          relay.textProfiles.single,
          withProfile ? (_id, _id, 1) : (null, null, null),
        );
      },
    );
  }

  for (final status in [502, 429]) {
    test('$status then stale profile still refreshes and sends', () async {
      relay.textErrors.addAll([
        HermesRelayTransportException(
          HermesRelayTransportFailure.remoteRejected,
          statusCode: status,
        ),
        const HermesRelayTransportException(
          HermesRelayTransportFailure.remoteRejected,
          statusCode: 409,
          code: HermesRelayErrorCode.staleCapabilityProfile,
        ),
      ]);
      final reads = relay.profileReads;
      final conversation = await repository.findConversationId(
        gatewayId: _id,
        channelId: _channel(0),
      );
      await repository.queueText(conversationId: conversation!, text: 'stock');
      await _until(() => relay.textSent.length >= 2);
      await session.waitForIdle();
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(relay.textSent, hasLength(3));
      expect(relay.profileReads, greaterThan(reads));
      expect(relay.textProfiles.last, (_id, _id, 2));
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
    });
  }

  test(
    'network timeouts do not reset the one stale-profile recovery',
    () async {
      relay.textErrors.addAll(const [
        HermesRelayTransportException(HermesRelayTransportFailure.timedOut),
        HermesRelayTransportException(
          HermesRelayTransportFailure.remoteRejected,
          statusCode: 409,
          code: HermesRelayErrorCode.staleCapabilityProfile,
        ),
        HermesRelayTransportException(HermesRelayTransportFailure.timedOut),
        HermesRelayTransportException(
          HermesRelayTransportFailure.remoteRejected,
          statusCode: 409,
          code: HermesRelayErrorCode.staleCapabilityProfile,
        ),
      ]);
      final reads = relay.profileReads;
      final conversation = await repository.findConversationId(
        gatewayId: _id,
        channelId: _channel(0),
      );
      await repository.queueText(conversationId: conversation!, text: 'stock');
      await _until(() => relay.textSent.length >= 4);
      await session.waitForIdle();
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(relay.profileReads, greaterThan(reads));
      expect(relay.textSent, hasLength(4));
      expect(
        (await db.select(db.hermesOutboxItems).getSingle()).state,
        HermesOutboxState.failed,
      );
    },
  );

  for (final failures in [1, 4]) {
    test(
      'stale text profile refreshes once and ${failures == 1 ? "succeeds" : "stops visibly"}',
      () async {
        relay.textFailures = failures;
        final reads = relay.profileReads;
        final conversation = await repository.findConversationId(
          gatewayId: _id,
          channelId: _channel(0),
        );
        final queued = await repository.queueText(
          conversationId: conversation!,
          text: 'stock',
        );
        await _until(() => relay.textSent.length >= 2);
        await session.waitForIdle();
        await Future<void>.delayed(const Duration(milliseconds: 120));
        expect(relay.textSent, hasLength(2));
        expect(relay.profileReads, greaterThan(reads));
        expect(relay.textProfiles, [(_id, _id, 1), (_id, _id, 2)]);
        expect(
          relay.textSent.map((a) => a.clientMessageId),
          everyElement(queued.clientMessageId),
        );
        final rows = await db.select(db.hermesOutboxItems).get();
        if (failures == 1) {
          expect(rows, isEmpty);
        } else {
          expect(rows.single.state, HermesOutboxState.failed);
          expect(
            (await repository.watchConversationDelivery(conversation).first)
                .messages[queued.localMessageId]!
                .status,
            HermesMessageDeliveryStatus.notSent,
          );
        }
      },
    );
  }

  for (final phase in ['context', 'send']) {
    for (final code in [
      HermesRelayErrorCode.staleCapabilityProfile,
      HermesRelayErrorCode.deviceGenerationMismatch,
    ]) {
      test(
        'media $phase ${code.name} refreshes admission with original IDs',
        () async {
          final failure = HermesRelayMediaHttpFailure(409, code: code);
          if (phase == 'context') {
            relay.media.contextFailure = failure;
          } else {
            relay.media.sendFailure = failure;
          }
          relay.media.onAdmissionFailure = () => relay.revision++;
          final queued = await queue(0);
          await _until(() => relay.media.uploads.isNotEmpty);
          final original = relay.media.uploads.single;
          relay.media.release(0);
          await _until(() => relay.media.sent.isNotEmpty);
          await session.waitForIdle();
          final finalMedia = (await repository.loadOutboundMedia(
            queued.localMessageId,
          ))!;
          expect(relay.revision, 2);
          expect(relay.media.contextCalls, greaterThanOrEqualTo(2));
          expect(relay.media.uploads, hasLength(1));
          expect(finalMedia.mediaActionId, original.action);
          expect(
            relay.media.sent.single.json['clientMessageId'],
            queued.clientMessageId,
          );
          expect(
            relay.media.sent.single.json['mediaActionId'],
            original.action,
          );
          expect(finalMedia.state, HermesMediaTransferState.ready);
          if (phase == 'send') {
            expect(finalMedia.remoteStartedAt, isNotNull);
            expect(relay.media.statusCalls, greaterThanOrEqualTo(1));
          }
        },
      );
    }
  }

  for (final code in [
    HermesRelayErrorCode.staleCapabilityProfile,
    HermesRelayErrorCode.deviceGenerationMismatch,
  ]) {
    test('media upload ${code.name} replays only the original IDs', () async {
      relay.media.onAdmissionFailure = () => relay.revision++;
      final queued = await queue(0);
      await _until(() => relay.media.uploads.length == 1);
      final first = relay.media.uploads.single;
      final before = (await repository.loadOutboundMedia(
        queued.localMessageId,
      ))!;
      expect(before.remoteStartedAt, isNotNull);
      relay.media.failUpload(0, HermesRelayMediaHttpFailure(409, code: code));
      await _until(() => relay.media.uploads.length == 2);
      final retry = relay.media.uploads.last;
      expect(retry.action, first.action);
      expect(retry.intent.json, first.intent.json);
      expect(retry.intent.json['clientMessageId'], queued.clientMessageId);
      relay.media.release(1);
      await _until(() => relay.media.sent.length == 1);
      await session.waitForIdle();
      final after = (await repository.loadOutboundMedia(
        queued.localMessageId,
      ))!;
      expect(relay.revision, 2);
      expect(relay.media.contextCalls, greaterThanOrEqualTo(2));
      expect(relay.media.statusCalls, greaterThanOrEqualTo(1));
      expect(after.mediaActionId, before.mediaActionId);
      expect(after.remoteStartedAt, before.remoteStartedAt);
      expect(relay.media.sent.single.json['mediaActionId'], first.action);
      expect(
        relay.media.sent.single.json['clientMessageId'],
        queued.clientMessageId,
      );
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
      expect(vault.open, 0);
    });

    test(
      'media status ${code.name} reconciles the original accepted send',
      () async {
        relay.media.loseFirstSendReply = true;
        relay.media.statusAdmissionFailure = HermesRelayMediaHttpFailure(
          409,
          code: code,
        );
        relay.media.onAdmissionFailure = () => relay.revision++;
        final queued = await queue(0);
        await _until(() => relay.media.uploads.length == 1);
        final first = relay.media.uploads.single;
        relay.media.release(0);
        await _until(() => relay.media.statusCalls >= 2);
        await session.waitForIdle();
        final after = (await repository.loadOutboundMedia(
          queued.localMessageId,
        ))!;
        expect(relay.revision, 2);
        expect(relay.media.contextCalls, greaterThanOrEqualTo(3));
        expect(relay.media.uploads, hasLength(1));
        expect(relay.media.sent, hasLength(1));
        expect(after.mediaActionId, first.action);
        expect(after.remoteStartedAt, isNotNull);
        expect(relay.media.sent.single.json['mediaActionId'], first.action);
        expect(
          relay.media.sent.single.json['clientMessageId'],
          queued.clientMessageId,
        );
        expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
        expect(vault.open, 0);
      },
    );
  }

  test('media channel_archived preserves channel-loss outcome', () async {
    relay.media.contextFailure = const HermesRelayMediaHttpFailure(
      409,
      code: HermesRelayErrorCode.channelArchived,
    );
    final queued = await queue(0);
    await _until(() => relay.media.contextCalls > 0);
    await session.waitForIdle();
    final item = (await db.select(db.hermesOutboxItems).get()).single;
    expect(item.state, HermesOutboxState.failed);
    expect(item.reasonCode, HermesOutboxReasonCode.channelArchived);
    expect(queued.localMessageId, greaterThan(0));
    expect(relay.media.uploads, isEmpty);
  });

  for (final phase in ['upload', 'send']) {
    for (final status in [429, 503]) {
      test('media $phase HTTP $status honors Retry-After', () async {
        final events = <Map<String, Object?>?>[];
        AppLogger.instance.installBreadcrumbSink((
          name, {
          category,
          type,
          data,
        }) {
          if (name == LogEvents.syncHermesOutboxDegraded.id) {
            events.add(data);
          }
        });
        addTearDown(AppLogger.instance.clearBreadcrumbSink);
        final failure = await _decodeHttpFailure(
          status,
          'rate_limited',
          retryAfter: '120',
        );
        if (phase == 'send') relay.media.sendFailure = failure;
        final before = DateTime.now();
        final queued = await queue(0);
        await _until(() => relay.media.uploads.length == 1);
        final original = relay.media.uploads.single;
        if (phase == 'upload') {
          relay.media.failUpload(0, failure);
        } else {
          relay.media.release(0);
        }
        await session.waitForIdle();
        final item = await db.select(db.hermesOutboxItems).getSingle();
        expect(item.state, HermesOutboxState.backoff);
        expect(
          item.nextAttemptAt!.difference(before).inSeconds,
          greaterThanOrEqualTo(119),
        );
        final transfer = (await repository.loadOutboundMedia(
          queued.localMessageId,
        ))!;
        expect(transfer.mediaActionId, original.action);
        expect(original.intent.clientMessageId, queued.clientMessageId);
        expect(vault.open, 0);
        expect(events, hasLength(1));
        expect(
          events.single?['reason'],
          status == 429 ? 'quota' : 'network_unavailable',
        );
        expect(
          item.reasonCode,
          status == 429
              ? HermesOutboxReasonCode.quota
              : HermesOutboxReasonCode.networkUnavailable,
        );
        expect(
          events.single?['requestStage'],
          phase == 'send' ? 'submit' : 'upload',
        );
        expect(
          events.single?['errorCode'],
          status == 429
              ? 'provider_rate_limited'
              : 'provider_service_unavailable',
        );
        expect(events.toString(), isNot(contains('private sentinel')));
      });
    }
  }

  test(
    'ready media send 429 with an unknown code keeps a send limit and recovers',
    () async {
      final events = <Map<String, Object?>?>[];
      AppLogger.instance.installBreadcrumbSink((name, {category, type, data}) {
        if (name == LogEvents.syncHermesOutboxDegraded.id) events.add(data);
      });
      addTearDown(AppLogger.instance.clearBreadcrumbSink);
      relay.media.sendFailure = await _decodeHttpFailure(
        429,
        'synthetic_unknown_code',
        retryAfter: '2',
      );
      final before = DateTime.now();
      final queued = await queue(0);
      await _until(() => relay.media.uploads.length == 1);
      final original = relay.media.uploads.single;
      relay.media.release(0);
      await _until(() => events.isNotEmpty);

      final item = await db.select(db.hermesOutboxItems).getSingle();
      expect(item.state, HermesOutboxState.backoff);
      expect(item.reasonCode, HermesOutboxReasonCode.quota);
      expect(item.retryCount, 1);
      // Retry-After (2 s) outweighs the 20 ms local backoff; the row keeps
      // whole seconds, so at least 1 s remains.
      expect(
        item.nextAttemptAt!.difference(before),
        greaterThanOrEqualTo(const Duration(seconds: 1)),
      );
      expect(relay.media.sent, isEmpty);
      expect(events.single?['reason'], 'quota');
      expect(events.single?['requestStage'], 'submit');
      expect(events.single?['failureClass'], 'throttled');
      expect(events.single?['relayCode'], 'none');
      expect(events.single?['statusCode'], '429');

      await _until(() => relay.media.sent.length == 1);
      expect(
        DateTime.now().isBefore(item.nextAttemptAt!),
        isFalse,
        reason: 'the retry must wait for Retry-After',
      );
      await session.waitForIdle();
      expect(relay.media.uploads, hasLength(1));
      expect(relay.media.sent.single.json['mediaActionId'], original.action);
      expect(
        relay.media.sent.single.json['clientMessageId'],
        queued.clientMessageId,
      );
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
      expect(events, hasLength(1));
      expect(events.toString(), isNot(contains('private sentinel')));
      expect(events.toString(), isNot(contains('synthetic_unknown_code')));
    },
  );

  for (final boundary in MediaRepositoryBoundary.values) {
    test(
      'stale ${boundary.name} settles media and releases later channel text',
      () async {
        final events = <Map<String, Object?>?>[];
        AppLogger.instance.installBreadcrumbSink((
          name, {
          category,
          type,
          data,
        }) {
          if (name == LogEvents.syncHermesOutboxCancelled.id) events.add(data);
        });
        addTearDown(AppLogger.instance.clearBreadcrumbSink);
        controlledRepository.boundary = boundary;
        final queued = await queue(0);
        try {
          if (boundary != MediaRepositoryBoundary.preparation) {
            await _until(() => relay.media.uploads.length == 1);
            relay.media.release(0);
          }
          await controlledRepository.reached.future;
          final before = (await repository.loadOutboundMedia(
            queued.localMessageId,
          ))!;
          expect(
            before.remoteStartedAt == null,
            boundary == MediaRepositoryBoundary.preparation,
          );
          final conversation = (await repository.findConversationId(
            gatewayId: _id,
            channelId: _channel(0),
          ))!;
          final later = await repository.queueText(
            conversationId: conversation,
            text: 'Synthetic later text',
          );
          expect(relay.textSent, isEmpty);
          relay.revision++;
          await session.synchronizeNow();
          controlledRepository.release.complete();
          if (boundary == MediaRepositoryBoundary.preparation) {
            await _until(() => relay.media.uploads.length == 1);
            relay.media.release(0);
          }
          await _until(
            () => relay.textSent.length == 1 && relay.media.sent.length == 1,
          );
          await session.waitForIdle();
          expect(
            events.any(
              (data) =>
                  data?['outcome'] == 'released' &&
                  (data?['reason'] as String).startsWith('media_'),
            ),
            isTrue,
          );
          expect(relay.media.uploads, hasLength(1));
          expect(relay.media.sent, hasLength(1));
          expect(
            relay.media.sent.single.json['mediaActionId'],
            before.mediaActionId,
          );
          expect(
            relay.media.sent.single.json['clientMessageId'],
            queued.clientMessageId,
          );
          expect(relay.textSent.single.clientMessageId, later.clientMessageId);
          expect(relay.textSent.single.channelId, _channel(0));
          expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
        } finally {
          if (!controlledRepository.release.isCompleted) {
            controlledRepository.release.complete();
          }
        }
      },
    );
  }

  for (final (label, state) in [
    ('pending reply', HermesRelayMediaActionState.inProgress),
    ('exception', null),
    (
      'retryable reply with a mismatched digest',
      HermesRelayMediaActionState.retryable,
    ),
  ]) {
    test(
      'outbound media status $label has a distinct receipt in both log exports',
      () async {
        const sentinel = 'synthetic private status exception message';
        final mismatched = state == HermesRelayMediaActionState.retryable;
        final logger = await _installReceiptLogger();
        final queued = await queue(0);
        await _until(() => relay.media.uploads.length == 1);
        final upload = relay.media.uploads.single;
        final nextStatus = Completer<void>();
        relay.media.statusOverride = () {
          relay.media.statusRelease = nextStatus;
          if (state == null) throw StateError(sentinel);
          return HermesRelayMediaActionStatus.fromJson({
            'protocolVersion': 2,
            'type': 'media_action_status',
            'gatewayId': _id,
            'mediaActionId': upload.action,
            'mediaId': upload.action,
            'state': state.wireName,
            'uploadIntent': {
              ...upload.intent.json,
              if (mismatched) 'declaredSha256': '00' * 32,
            },
            'sendIntent': null,
            'verifiedSha256': null,
            'acceptedResult': null,
          });
        };
        upload.done.completeError(
          const HermesRelayTransportException(
            HermesRelayTransportFailure.timedOut,
            statusCode: 504,
          ),
        );
        try {
          await _until(() => relay.media.statusCalls == 2);
          final claim = await db.select(db.hermesOutboxItems).getSingle();
          expect(claim.retryCount, 3);
          final transfer = (await repository.loadOutboundMedia(
            queued.localMessageId,
          ))!;
          expect(transfer.remoteStartedAt, isNotNull);
          expect(relay.media.uploads, hasLength(1));
          expect(relay.media.sent, isEmpty);
          await logger.waitForPendingWrites();
          for (final log in [
            await logger.getLogContent(),
            await logger.getSupportLogContent(),
          ]) {
            final line = _receiptLine(
              log,
              LogEvents.syncHermesOutboxDegraded.id,
              queued,
            );
            expect(line, contains(' outcome=retryable '));
            final reason = mismatched
                ? 'malformed_success'
                : 'network_unavailable';
            expect(line, contains(' reason=$reason '));
            expect(log, isNot(contains(sentinel)));
            if (state == null) {
              expect(line, contains(' failureCategory=StateError '));
              expect(line, contains(' errorRuntimeType=StateError'));
              expect(line, contains(' errorCode=unknown_sync '));
              expect(line, isNot(contains(' status=')));
            } else if (mismatched) {
              expect(line, isNot(contains(' status=')));
            } else {
              _expectNoExceptionFields(line);
              expect(line, contains(' status=in_progress'));
            }
            expect(line, contains(' phase=status'));
          }
        } finally {
          nextStatus.complete();
        }
        await session.waitForIdle();
        expect(relay.media.uploads, hasLength(1));
        expect(relay.media.sent.single.json['mediaActionId'], upload.action);
        expect(relay.media.sent.single.json['mediaId'], upload.action);
        expect(
          relay.media.sent.single.json['clientMessageId'],
          queued.clientMessageId,
        );
        expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
        final conversation = (await repository.findConversationId(
          gatewayId: _id,
          channelId: _channel(0),
        ))!;
        final delivery = await repository
            .watchConversationDelivery(conversation)
            .first;
        expect(
          delivery.messages[queued.localMessageId]?.status,
          HermesMessageDeliveryStatus.sent,
        );
      },
    );
  }

  test(
    'stale media context releases its unsent claim without reconstruction',
    () async {
      final logger = await _installReceiptLogger();
      final held = Completer<void>();
      relay.media.contextRelease = held;
      final queued = await queue(0);
      await _until(() => relay.media.contextCalls == 1);
      final original = (await repository.loadOutboundMedia(
        queued.localMessageId,
      ))!;
      expect(original.remoteStartedAt, isNull);
      relay.revision++;
      await session.synchronizeNow();
      relay.media.contextRelease = null;
      held.complete();
      await _until(() => relay.media.uploads.length == 1);
      expect(relay.media.uploads.single.action, original.mediaActionId);
      relay.media.release(0);
      await session.waitForIdle();
      expect(
        relay.media.sent.single.json['clientMessageId'],
        queued.clientMessageId,
      );
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
      await logger.waitForPendingWrites();
      for (final log in [
        await logger.getLogContent(),
        await logger.getSupportLogContent(),
      ]) {
        final line = _receiptLine(
          log,
          LogEvents.syncHermesOutboxCancelled.id,
          queued,
        );
        expect(line, contains(' outcome=released '));
        expect(line, contains(' reason=media_context_owner_changed '));
        _expectNoExceptionFields(line);
      }
    },
  );

  test(
    'stale media status keeps its remote-started IDs and resumes without restart',
    () async {
      final heldStatus = Completer<void>();
      relay.media.statusRelease = heldStatus;
      relay.media.loseFirstSendReply = true;
      final queued = await queue(0);
      await _until(() => relay.media.uploads.length == 1);
      final actionId = relay.media.uploads.single.action;
      relay.media.release(0);
      await _until(() => relay.media.statusCalls == 1);
      final heldClaim = await db.select(db.hermesOutboxItems).getSingle();
      expect(heldClaim.state, HermesOutboxState.attempting);
      expect(heldClaim.retryCount, 1);
      final original = (await repository.loadOutboundMedia(
        queued.localMessageId,
      ))!;
      expect(original.remoteStartedAt, isNotNull);
      relay.revision++;
      await session.synchronizeNow();
      relay.media.statusRelease = null;
      heldStatus.complete();
      await _until(() => relay.media.statusCalls >= 2);
      await session.waitForIdle();
      expect(relay.media.uploads, hasLength(1));
      expect(relay.media.sent, hasLength(1));
      expect(
        relay.media.sent.single.json['clientMessageId'],
        queued.clientMessageId,
      );
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
      final reconciled = (await repository.loadOutboundMedia(
        queued.localMessageId,
      ))!;
      expect(reconciled.mediaActionId, actionId);
      expect(reconciled.state, HermesMediaTransferState.ready);
      expect(reconciled.remoteStartedAt, original.remoteStartedAt);
    },
  );

  test(
    'four outbox slots share two actual uploads and hold reads until settlement',
    () async {
      for (var n = 0; n < 4; n++) {
        await queue(n);
      }
      await _until(() => relay.media.uploads.length == 2);
      expect(vault.open, 2);
      expect(
        (await db.select(db.hermesOutboxItems).get()).where(
          (r) => r.state == HermesOutboxState.attempting,
        ),
        hasLength(4),
      );
      relay.media.release(0);
      await _until(() => relay.media.uploads.length == 3);
      expect(vault.open, 2);
      relay.media.release(1);
      await _until(() => relay.media.uploads.length == 4);
      relay.media.release(2);
      relay.media.release(3);
      await session.waitForIdle();
      expect(relay.media.sent, hasLength(4));
      expect(vault.open, 0);
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
    },
  );

  test(
    'dispose releases every waiting transfer and active read lease',
    () async {
      for (var n = 0; n < 4; n++) {
        await queue(n);
      }
      await _until(() => relay.media.uploads.length == 2);
      await _until(
        () async =>
            (await db.select(db.hermesOutboxItems).get())
                .where((row) => row.state == HermesOutboxState.attempting)
                .length ==
            4,
      );
      expect(vault.open, 2);
      await session
          .dispose(cause: HermesSocketRetireCause.lifecycle)
          .timeout(const Duration(seconds: 2));
      expect(vault.open, 0);
      expect(relay.media.uploads, hasLength(2));
      expect(relay.media.sent, isEmpty);
    },
  );

  test('cancelled upload cannot send its late ready response', () async {
    final queued = await queue(0);
    await _until(() => relay.media.uploads.length == 1);
    await repository.cancelMessage(queued.localMessageId);
    relay.media.release(0);
    await _until(() => relay.media.cancellations == 1);
    await session.waitForIdle();
    expect(relay.media.sent, isEmpty);
    expect(
      (await repository.loadOutboundMedia(queued.localMessageId))!.cancelState,
      HermesMediaCancelState.cancelled,
    );
    expect(vault.open, 0);
  });

  test(
    'cancel while waiting for a file slot stays local and sends no DELETE',
    () async {
      final queued = <HermesQueuedText>[];
      for (var n = 0; n < 4; n++) {
        queued.add(await queue(n));
      }
      await _until(() => relay.media.uploads.length == 2);
      final waiting = (await repository.loadOutboundMedia(
        queued[2].localMessageId,
      ))!;
      expect(waiting.remoteStartedAt, isNull);
      await repository.cancelMessage(queued[2].localMessageId);
      relay.media.release(0);
      relay.media.release(1);
      await _until(() => relay.media.uploads.length == 3);
      relay.media.release(2);
      await session.waitForIdle();
      expect(relay.media.sent, hasLength(3));
      expect(relay.media.cancellations, 0);
      expect(
        relay.media.sent.any(
          (s) => s.json['clientMessageId'] == queued[2].clientMessageId,
        ),
        isFalse,
      );
    },
  );

  test(
    'lost send reply reconciles committed status without sending twice',
    () async {
      relay.media.loseFirstSendReply = true;
      await queue(0);
      await _until(() => relay.media.uploads.length == 1);
      relay.media.release(0);
      await _until(() => relay.media.statusCalls == 1);
      await session.waitForIdle();
      expect(relay.media.sent, hasLength(1));
      expect(relay.media.uploads, hasLength(1));
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
      expect(
        (await db.select(db.messages).getSingle()).status,
        MessageStatus.sent,
      );
      expect(vault.open, 0);
    },
  );

  test(
    'lost authorization during cancel keeps unknown debt and stops transfers',
    () async {
      relay.media.rejectCancellation = true;
      final queued = await queue(0);
      await _until(() => relay.media.uploads.length == 1);
      await repository.cancelMessage(queued.localMessageId);
      await _until(() => relay.media.cancellations == 1);
      await session.waitForIdle();
      expect(relay.media.sent, isEmpty);
      expect(
        (await repository.loadOutboundMedia(
          queued.localMessageId,
        ))!.cancelState,
        HermesMediaCancelState.outcomeUnknown,
      );
      expect(vault.open, 0);
    },
  );

  for (final phase in ['context', 'delete', 'status']) {
    for (final code in ['account_deleting', 'account_deleted']) {
      test(
        'cancellation $phase HTTP $code observes terminal account',
        () async {
          final events = <Map<String, Object?>?>[];
          AppLogger.instance.installBreadcrumbSink((
            name, {
            category,
            type,
            data,
          }) {
            if (name == LogEvents.storageHermesMediaDegraded.id) {
              events.add(data);
            }
          });
          addTearDown(AppLogger.instance.clearBreadcrumbSink);
          final queued = await queue(0);
          await _until(() => relay.media.uploads.length == 1);
          final failure = await _decodeHttpFailure(409, code);
          switch (phase) {
            case 'context':
              relay.media.contextFailure = failure;
            case 'delete':
              relay.media.cancelFailure = failure;
            case 'status':
              relay.media.cancelFailure = const HermesRelayMediaHttpFailure(
                409,
              );
              relay.media.statusFailure = failure;
          }
          await repository.cancelMessage(queued.localMessageId);
          relay.media.release(0);
          await _until(
            () => phase == 'context'
                ? relay.media.contextFailure == null
                : relay.media.cancellations > 0,
          );
          await session.waitForIdle();
          final gateway = await db.select(db.hermesGatewayAccounts).getSingle();
          expect(gateway.availability, HermesGatewayAvailability.unavailable);
          expect(relay.media.sent, isEmpty);
          expect(
            (await repository.loadOutboundMedia(
              queued.localMessageId,
            ))!.cancelState,
            phase == 'context'
                ? HermesMediaCancelState.requested
                : HermesMediaCancelState.outcomeUnknown,
          );
          expect(
            events.any((data) => data?['relayCode'] == 'account_deleting'),
            isTrue,
          );
        },
      );
    }
  }

  for (final gone in [404, 410]) {
    test('a $gone status after a 409 DELETE settles cancel debt', () async {
      final warnings = <String>[];
      final observed = <Map<String, Object?>?>[];
      AppLogger.instance.installBreadcrumbSink((
        eventName, {
        category,
        type,
        data,
      }) {
        if (eventName == LogEvents.storageHermesMediaDegraded.id) {
          warnings.add(eventName);
        }
        if (eventName == LogEvents.storageHermesMediaCancelObserved.id) {
          observed.add(data);
        }
      });
      addTearDown(AppLogger.instance.clearBreadcrumbSink);
      relay.media.cancelFailure = const HermesRelayMediaHttpFailure(409);
      relay.media.statusFailure = HermesRelayMediaHttpFailure(gone);
      final queued = await queue(0);
      await _until(() => relay.media.uploads.length == 1);
      await repository.cancelMessage(queued.localMessageId);
      relay.media.release(0);
      await _until(() => relay.media.statusCalls == 1);
      await session.waitForIdle();
      expect(
        (await repository.loadOutboundMedia(
          queued.localMessageId,
        ))!.cancelState,
        HermesMediaCancelState.cancelled,
      );
      expect(relay.media.sent, isEmpty);
      expect(warnings, isEmpty);
      expect(observed, hasLength(1));
      expect(observed.single?['phase'], 'status');
      expect(observed.single?['statusCode'], '$gone');
      expect(relay.media.cancellations, 1);
      expect(relay.media.statusCalls, 1);
    });
  }

  test('account switch rejects the old upload result', () async {
    await queue(0);
    await _until(() => relay.media.uploads.length == 1);
    currentAccount = 'different-account';
    relay.media.release(0);
    await session.waitForIdle();
    expect(relay.media.sent, isEmpty);
    expect(
      (await db.select(db.messages).getSingle()).status,
      isNot(MessageStatus.sent),
    );
    expect(vault.open, 0);
  });

  test('restore quarantine blocks an in-flight upload from sending', () async {
    final queued = await queue(0);
    await _until(() => relay.media.uploads.length == 1);
    await repository.quarantineRestoredCandidate();
    relay.media.release(0);
    await session.waitForIdle();
    expect(relay.media.sent, isEmpty);
    expect(
      (await repository.loadOutboundMedia(
        queued.localMessageId,
      ))!.restoreQuarantined,
      isTrue,
    );
    expect(
      (await db.select(db.hermesOutboxItems).getSingle()).state,
      HermesOutboxState.needsReview,
    );
  });

  test(
    'sign-out waits for the held transport and releases its file last',
    () async {
      await queue(0);
      await _until(() => relay.media.uploads.length == 1);
      relay.media.holdOnStop = true;
      var disposed = false;
      final disposing = session
          .dispose(cause: HermesSocketRetireCause.lifecycle)
          .then((_) {
            disposed = true;
          });
      await Future<void>.delayed(Duration.zero);
      expect(disposed, isFalse);
      expect(vault.open, 1);
      relay.media.release(0);
      await disposing;
      expect(vault.open, 0);
      expect(relay.media.sent, isEmpty);
    },
  );

  for (final retryAfter in [null, '120']) {
    test(
      'unsettled cancellation debt backs off with Retry-After $retryAfter',
      () async {
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
        var clock = DateTime.utc(2026, 9, 22, 11);
        final timers = _ManualTimers();
        session = HermesRelaySession(
          repository: repository,
          relay: relay,
          mediaVault: vault,
          outboxRetryDelays: const [Duration(milliseconds: 20)],
          acceptedCapabilities: {
            ...hermesRelaySupportedCapabilities,
            HermesRelayProtocolCapability.privateMedia,
          },
          identityGuard: SyncIdentityGuard(
            identity: LocalDataIdentity.authenticated('synthetic'),
            currentSupabaseUserId: () => currentAccount,
          ),
          now: () => clock,
          timerFactory: timers.call,
        );
        await session.start(localDeviceId: _id);
        final warnings = <Map<String, Object?>?>[];
        AppLogger.instance.installBreadcrumbSink((
          eventName, {
          category,
          type,
          data,
        }) {
          if (eventName == LogEvents.storageHermesMediaDegraded.id) {
            warnings.add(data);
          }
        });
        addTearDown(AppLogger.instance.clearBreadcrumbSink);
        // A relay fault: every DELETE fails with 503, forever. (404/410 mean
        // the upload is already gone and settle the debt instead.)
        relay.media.cancelFailure = await _decodeHttpFailure(
          503,
          'temporarily_unavailable',
          retryAfter: retryAfter,
        );
        final queued = await queue(0);
        await _until(() => relay.media.uploads.length == 1);
        await repository.cancelMessage(queued.localMessageId);
        relay.media.release(0);

        final delays = <int>[];
        final passTimes = <int>[];
        for (var pass = 0; pass < 14; pass++) {
          await _until(() => timers.active.length == 1);
          final timer = timers.active.single;
          delays.add(timer.delay.inSeconds);
          clock = clock.add(timer.delay);
          passTimes.add(
            clock.difference(DateTime.utc(2026, 9, 22, 11)).inSeconds,
          );
          final cancellations = relay.media.cancellations;
          timer.fire();
          await _until(() => relay.media.cancellations == cancellations + 1);
          await _until(() => timers.active.isNotEmpty);
        }

        // The old loop re-ran every second for the app's lifetime and logged a
        // warning each time.
        expect(
          delays,
          retryAfter == null
              ? [0, 1, 2, 4, 8, 16, 32, 64, 128, 256, 300, 300, 300, 300]
              : [
                  0,
                  120,
                  120,
                  120,
                  120,
                  120,
                  120,
                  120,
                  128,
                  256,
                  300,
                  300,
                  300,
                  300,
                ],
        );
        expect(passTimes.last, retryAfter == null ? 1711 : 2424);
        // First failure, then at most one summary per five minutes.
        expect(warnings, hasLength(retryAfter == null ? 6 : 8));
        expect(warnings.first?['reason'], 'interrupted');
        expect(warnings.first?['statusCode'], '503');
        expect(warnings.first?['failureClass'], 'throttled');
        if (retryAfter != null) {
          expect(warnings.first?['retryAfterMs'], '120000');
        }
        expect(warnings.toString(), isNot(contains('private sentinel')));
        expect(warnings.skip(1).map((data) => data?['reason']).toSet(), {
          'repeated',
        });
        expect(warnings.last?['failureCount'], '14');
        expect(
          (await repository.loadOutboundMedia(
            queued.localMessageId,
          ))!.cancelState,
          HermesMediaCancelState.outcomeUnknown,
        );
      },
    );
  }

  test(
    'a held upload lets later text and photo in its chat reach transport',
    () async {
      final a = await queue(0);
      await _until(() => relay.media.uploads.length == 1);
      final conversation = await repository.findConversationId(
        gatewayId: _id,
        channelId: _channel(0),
      );
      final b = await repository.queueText(
        conversationId: conversation!,
        text: 'synthetic independent text',
      );
      final c = await queue(0);
      // A's upload stays held while B is sent and C's upload starts.
      await _until(
        () => relay.textSent.isNotEmpty && relay.media.uploads.length == 2,
      );
      expect(relay.textSent.single.clientMessageId, b.clientMessageId);
      expect(relay.media.uploads.map((u) => u.intent.json['clientMessageId']), [
        a.clientMessageId,
        c.clientMessageId,
      ]);
      expect(relay.media.sent, isEmpty);

      relay.media.release(1);
      await _until(() => relay.media.sent.length == 1);
      relay.media.release(0);
      await _until(() => relay.media.sent.length == 2);
      await session.waitForIdle();
      expect(relay.media.sent.map((intent) => intent.json['clientMessageId']), [
        c.clientMessageId,
        a.clientMessageId,
      ]);
      expect(relay.textSent, hasLength(1));
      expect(relay.media.uploads, hasLength(2));
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
    },
  );

  Future<HermesQueuedText> queueText(int channel) async => repository.queueText(
    conversationId: (await repository.findConversationId(
      gatewayId: _id,
      channelId: _channel(channel),
    ))!,
    text: 'synthetic independent text',
  );
  Future<String?> relayIdOf(HermesQueuedText message) async =>
      (await (db.select(db.hermesMessageBindings)
                ..where((t) => t.localMessageId.equals(message.localMessageId)))
              .getSingle())
          .relayMessageId;
  Iterable<Object?> sentMedia() =>
      relay.media.sent.map((intent) => intent.json['clientMessageId']);

  /// Holds photo A at its upload or at its media send, then queues text B
  /// and photo C in the same chat and waits until both are accepted.
  Future<(HermesQueuedText, HermesQueuedText, HermesQueuedText)> holdPhoto(
    Completer<void>? sendHeld,
  ) async {
    relay.media.sendRelease = sendHeld;
    final a = await queue(0);
    await _until(() => relay.media.uploads.length == 1);
    if (sendHeld != null) {
      relay.media.release(0);
      await _until(() => relay.media.sent.length == 1);
      // Only A's send stays held.
      relay.media.sendRelease = null;
    }
    final b = await queueText(0);
    final c = await queue(0);
    await _until(() => relay.media.uploads.length == 2);
    relay.media.release(1);
    await _until(
      () async =>
          await relayIdOf(b) == b.clientMessageId &&
          await relayIdOf(c) == c.clientMessageId,
    );
    expect(relay.textSent.single.clientMessageId, b.clientMessageId);
    expect(await relayIdOf(a), isNull);
    return (a, b, c);
  }

  test('a held media send lets later text and photo in its chat go', () async {
    final held = Completer<void>();
    final (a, b, c) = await holdPhoto(held);
    expect(sentMedia(), [a.clientMessageId, c.clientMessageId]);
    held.complete();
    await session.waitForIdle();
    for (final message in [a, b, c]) {
      expect(await relayIdOf(message), message.clientMessageId);
    }
    expect(sentMedia(), [a.clientMessageId, c.clientMessageId]);
    expect(relay.media.uploads, hasLength(2));
    expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
  });

  test('a held text lets later photo and text in its chat go', () async {
    final release = Completer<void>();
    relay.beforeTextDispatch = () {
      relay.beforeTextDispatch = null;
      return release.future;
    };
    final a = await queueText(0);
    await _until(() => relay.textEntered.length == 1);
    final b = await queue(0);
    final c = await queueText(0);
    await _until(() => relay.media.uploads.length == 1);
    relay.media.release(0);
    await _until(
      () => relay.media.sent.length == 1 && relay.textSent.length == 1,
    );
    expect(relay.textSent.single.clientMessageId, c.clientMessageId);
    expect(sentMedia(), [b.clientMessageId]);
    release.complete();
    await session.waitForIdle();
    expect(relay.textEntered.map((t) => t.clientMessageId), [
      a.clientMessageId,
      c.clientMessageId,
    ]);
    for (final message in [a, b, c]) {
      expect(await relayIdOf(message), message.clientMessageId);
    }
    expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
  });

  for (final accepted in [true, false]) {
    test('a cancelled held photo keeps its own late '
        '${accepted ? 'acceptance' : 'media_quota_exceeded'}', () async {
      final held = Completer<void>();
      final (a, b, c) = await holdPhoto(accepted ? held : null);
      final before = await (db.select(db.hermesOutboxItems)).getSingle();
      await repository.cancelMessage(a.localMessageId);
      final cancelled = await (db.select(db.hermesOutboxItems)).getSingle();
      expect(cancelled.attemptFence, greaterThan(before.attemptFence));
      if (accepted) {
        held.complete();
      } else {
        relay.media.failUpload(
          0,
          await _decodeHttpFailure(429, 'media_quota_exceeded'),
        );
      }
      await session.waitForIdle();
      // A local cancel cannot retract what the relay already accepted.
      expect(await relayIdOf(a), accepted ? a.clientMessageId : isNull);
      if (!accepted) {
        final row = await (db.select(db.hermesOutboxItems)).getSingle();
        expect(row.state, HermesOutboxState.cancelled);
      }
      for (final message in [b, c]) {
        expect(await relayIdOf(message), message.clientMessageId);
      }
      expect(sentMedia().where((id) => id == c.clientMessageId), hasLength(1));
      expect(relay.textSent, hasLength(1));
    });
  }

  test('a text waits for capacity, then takes a freed slot', () async {
    await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    session = HermesRelaySession(
      repository: controlledRepository,
      relay: relay,
      mediaVault: vault,
      outboxRetryDelays: const [Duration(milliseconds: 20)],
      maxConcurrentOutboxCalls: 2,
      acceptedCapabilities: {
        ...hermesRelaySupportedCapabilities,
        HermesRelayProtocolCapability.privateMedia,
      },
      identityGuard: SyncIdentityGuard(
        identity: LocalDataIdentity.authenticated('synthetic'),
        currentSupabaseUserId: () => currentAccount,
      ),
    );
    await session.start(localDeviceId: _id);
    final a = await queue(0);
    final b = await queue(1);
    await _until(() => relay.media.uploads.length == 2);
    final c = await queueText(0);
    await session.synchronizeNow();
    final contextCalls = relay.media.contextCalls;
    // Both slots are held: C waits unclaimed, and nothing spins.
    for (var n = 0; n < 20; n++) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(relay.textEntered, isEmpty);
    expect(relay.media.contextCalls, contextCalls);
    final waiting = (await db.select(db.hermesOutboxItems).get()).last;
    expect(waiting.state, HermesOutboxState.queued);
    expect(waiting.attemptFence, 0);
    expect(waiting.retryCount, 0);

    int uploadOf(HermesQueuedText photo) => relay.media.uploads.indexWhere(
      (u) => u.intent.json['clientMessageId'] == photo.clientMessageId,
    );
    relay.media.release(uploadOf(b));
    await _until(() async => await relayIdOf(c) == c.clientMessageId);
    expect(sentMedia(), [b.clientMessageId]);
    expect(await relayIdOf(a), isNull);
    relay.media.release(uploadOf(a));
    await session.waitForIdle();
    expect(await relayIdOf(a), a.clientMessageId);
    expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
  });
}

/// Records every timer the session arms so a test fires them by hand.
final class _ManualTimers {
  final all = <_ManualTimer>[];

  Timer call(Duration delay, void Function() callback) {
    final timer = _ManualTimer(delay, callback);
    all.add(timer);
    return timer;
  }

  List<_ManualTimer> get active =>
      all.where((timer) => timer.isActive).toList(growable: false);
}

final class _ManualTimer implements Timer {
  _ManualTimer(this.delay, this._callback);

  final Duration delay;
  void Function()? _callback;

  @override
  bool get isActive => _callback != null;

  @override
  int get tick => 0;

  @override
  void cancel() => _callback = null;

  void fire() {
    final callback = _callback;
    _callback = null;
    callback?.call();
  }
}

Future<AppLogger> _installReceiptLogger() async {
  final previous = AppLogger.instance;
  final directory = await Directory.systemTemp.createTemp('hermes_receipts');
  final file = await File('${directory.path}/app_logs.txt').create();
  final logger = AppLogger.forTesting(logFile: file);
  AppLogger.instanceForTesting = logger;
  addTearDown(() async {
    AppLogger.instanceForTesting = previous;
    await logger.waitForPendingWrites();
    await directory.delete(recursive: true);
  });
  return logger;
}

String _receiptLine(String log, String event, HermesQueuedText queued) {
  final clientRef = LogRef.uuid(queued.clientMessageId).token;
  final matches = const LineSplitter()
      .convert(log)
      .where(
        (line) =>
            line.contains(' event=$event ') &&
            line.contains(' clientMessageId=$clientRef '),
      );
  expect(matches, hasLength(1));
  return matches.single;
}

void _expectNoExceptionFields(String line) {
  for (final field in [
    'origin',
    'name',
    'failureCategory',
    'errorCode',
    'errorRuntimeType',
  ]) {
    expect(line, isNot(contains(' $field=')));
  }
}

Future<void> _until(FutureOr<bool> Function() condition) async {
  for (var n = 0; n < 300; n++) {
    if (await condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  fail('synthetic media work did not reach its expected state');
}

final class _UploadAdapter implements HttpClientAdapter {
  _UploadAdapter(this.first, this.next);
  final Completer<void> first;
  final Completer<void> next;
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    await for (final chunk in requestStream!) {
      expect(chunk, isNotEmpty);
      if (!first.isCompleted) {
        first.complete();
        await next.future;
      }
    }
    return ResponseBody.fromString('{}', 200);
  }

  @override
  void close({bool force = false}) {}
}

Future<HermesRelayMediaHttpFailure> _decodeHttpFailure(
  int status,
  String code, {
  String? retryAfter,
}) async {
  final dio = Dio()
    ..httpClientAdapter = _FailureAdapter(status, code, retryAfter);
  final http = HermesRelayMediaHttp(
    dio: dio,
    bearer: () async => 'synthetic',
    verifyIdentity: () {},
    uri: (parts, {query}) =>
        Uri.https('relay.example.test', parts.join('/'), query),
  );
  try {
    await http.context(
      HermesRelayMediaRequest(
        gatewayId: _id,
        deviceId: _id,
        deviceGeneration: _id,
        capabilityRevision: 1,
        protocol: _protocol,
      ),
    );
  } on HermesRelayMediaHttpFailure catch (error) {
    return error;
  } finally {
    dio.close();
  }
  throw StateError('Expected HTTP refusal');
}

final class _FailureAdapter implements HttpClientAdapter {
  _FailureAdapter(this.status, this.code, this.retryAfter);
  final int status;
  final String code;
  final String? retryAfter;
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => ResponseBody.fromString(
    jsonEncode({'error': code, 'detail': 'private sentinel'}),
    status,
    headers: {
      if (retryAfter != null) 'retry-after': [retryAfter!],
    },
  );
  @override
  void close({bool force = false}) {}
}
