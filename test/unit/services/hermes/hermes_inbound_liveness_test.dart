// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/services/hermes/hermes_relay_client.dart';
import 'package:unboundchat/services/hermes/hermes_relay_capabilities.dart';
import 'package:unboundchat/services/hermes/hermes_relay_media.dart';
import 'package:unboundchat/services/hermes/hermes_relay_protocol.dart';
import 'package:unboundchat/services/hermes/hermes_relay_session.dart';
import 'package:unboundchat/services/hermes/hermes_relay_wire.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';

import '../../../helpers/hermes_media_relay_fixture.dart'
    show MediaRelayFixture;
import '../../../helpers/test_database.dart';

const gateway = '11111111-1111-4111-8111-111111111111';
const channel = '33333333-3333-4333-8333-333333333333';
const eventId = '44444444-4444-4444-8444-444444444444';

Map<String, Object?> inboundEvent() => {
  'eventId': eventId,
  'sequence': 1,
  'createdAt': 1,
  'type': 'message_created',
  'gatewayId': gateway,
  'channelId': channel,
  'messageId': 'message-1',
  'direction': 'hermes_to_app',
  'content': '',
  'metadata': {
    'version': 3,
    'contentKind': 'media',
    'textFormat': 'plain',
    'media': {
      'mediaId': '32222222-2222-4222-8222-222222222222',
      'kind': 'document',
      'mime': 'text/plain',
      'filename': 'Synthetic.txt',
      'size': 3,
      'sha256': sha256.convert([1, 2, 3]).toString(),
    },
    'recipient': {
      'deviceId': gateway,
      'deviceGeneration': gateway,
      'capabilityRevisionAtEvent': 1,
      'responsibility': 'media_required',
    },
  },
};

Future<void> until(FutureOr<bool> Function() check) async {
  for (var i = 0; i < 300; i++) {
    if (await check()) return;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  fail('Expected work to settle while the inbound GET is still held');
}

/// Real repository and real Dio transport; only the physical socket is fake.
class InboundFixture {
  final AppDatabase db = createTestDatabase();
  DateTime now = DateTime.now();
  late DriftHermesMessengerRepository repository =
      DriftHermesMessengerRepository(db, now: () => now);
  final topology = MediaRelayFixture();
  final raw = HeldInboundAdapter();
  final vault = HeldInboundVault();
  late final Dio dio = Dio()..httpClientAdapter = raw;
  late final client = HermesRelayClient(
    baseUri: Uri.parse('https://relay.example.test'),
    dio: dio,
    auth: _Auth(),
  );
  late HermesRelaySession session;

  Future<void> start() async {
    session = HermesRelaySession(
      repository: repository,
      relay: _Relay(topology, client.media),
      mediaVault: vault,
      now: () => now,
      identityGuard: SyncIdentityGuard(
        identity: LocalDataIdentity.authenticated('synthetic'),
        currentSupabaseUserId: () => 'synthetic',
      ),
      acceptedCapabilities: {
        ...hermesRelaySupportedCapabilities,
        HermesRelayProtocolCapability.privateMedia,
      },
    );
    await session.start(localDeviceId: gateway);
  }

  Future<int> conversation() async => (await repository.findConversationId(
    gatewayId: gateway,
    channelId: channel,
  ))!;

  Future<void> restartInterrupted() async {
    await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    await db
        .update(db.hermesMessageMedia)
        .write(
          const HermesMessageMediaCompanion(
            transferState: Value(HermesMediaTransferState.attempting),
            inboundNextAttemptAt: Value(null),
          ),
        );
    repository = DriftHermesMessengerRepository(db, now: () => now);
    topology.events.clear();
    await start();
  }

  Future<void> close() async {
    raw.release();
    if (!vault.writer.release.isCompleted) vault.writer.release.complete();
    await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    dio.close();
    await db.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late InboundFixture f;
  setUp(() async {
    f = InboundFixture();
    await f.start();
  });
  tearDown(() => f.close());

  test(
    'startup publishes the session before a held inbound GET finishes',
    () async {
      await f.session.dispose(cause: HermesSocketRetireCause.lifecycle);
      f.topology.events.add(inboundEvent());
      var started = false;
      final starting = f.start().then((_) => started = true);
      await until(() => f.raw.gets == 1);
      try {
        expect(started, isTrue, reason: 'Skip must have a published session');
        await f.repository.queueText(
          conversationId: await f.conversation(),
          text: 'Synthetic startup text',
        );
        await until(() => f.topology.textSent.length == 1);
        final pending =
            (await f.repository.watchPendingMedia(await f.conversation()).first)
                .single;
        expect(
          await f.session.declineMediaReceipt(
            gatewayId: gateway,
            receiptId: pending.receiptId,
            transferFence: pending.transferFence,
          ),
          isTrue,
        );
        await until(() => f.raw.cancelled);
      } finally {
        f.raw.release();
        await starting;
      }
    },
  );

  for (final phase in ['file write', 'cleanup']) {
    test(
      'held $phase hits the attempt deadline; late work is fenced',
      () async {
        final deadlines = <ManualDeadline>[];
        f.raw.respondBytes = true;
        f.vault.writer.holdWrite = phase == 'file write';
        f.vault.writer.holdClose = phase == 'cleanup';
        f.topology.events.add(inboundEvent());
        final pulling = runZoned(
          f.session.synchronizeNow,
          zoneSpecification: ZoneSpecification(
            createTimer: (self, parent, zone, delay, callback) {
              if (delay == const Duration(minutes: 2)) {
                final timer = ManualDeadline(callback);
                deadlines.add(timer);
                return timer;
              }
              return parent.createTimer(zone, delay, callback);
            },
          ),
        );
        await until(
          () => phase == 'cleanup'
              ? f.vault.writer.closeEntered
              : f.vault.writer.writeEntered,
        );
        final old = await f.db.select(f.db.hermesMessageMedia).getSingle();
        final pending =
            (await f.repository.watchPendingMedia(await f.conversation()).first)
                .single;
        final oldWork = HermesMediaReceipt(
          id: old.id,
          asset: pending.asset,
          transferFence: old.transferFence,
          recovery: (await f.repository.loadGatewayRecovery(gateway))!.fence,
          identity: const HermesMediaRemoteIdentity(
            accountGeneration: gateway,
            gatewayGeneration: gateway,
            deviceId: gateway,
            deviceGeneration: gateway,
          ),
          event: HermesRelayEventDto.fromV2Json(
            inboundEvent(),
            effectiveCapabilities: {
              'typed_text_actions',
              'typed_text_events',
              'history_gaps',
              'private_media',
            },
          ).toRemoteEvent(),
          localDisposition: null,
        );
        try {
          expect(deadlines, hasLength(1));
          deadlines.single.fire();
          await until(
            () async =>
                (await f.db.select(f.db.hermesMessageMedia).getSingle())
                    .transferState ==
                HermesMediaTransferState.backoff,
          );
          await pulling;
          final timedOut = await f.db
              .select(f.db.hermesMessageMedia)
              .getSingle();
          expect(timedOut.transferFence, greaterThan(old.transferFence));
          expect(timedOut.transferReasonCode, HermesMediaReasonCode.timedOut);
          expect(
            (await f.repository.watchPendingMedia(await f.conversation()).first)
                .single
                .transferring,
            isFalse,
          );
          expect(f.vault.writer.cancelled, isTrue);
          expect(
            (await f.repository.loadGatewayRecovery(gateway))!.receiveCursor,
            0,
          );
          f.now = f.now.add(const Duration(seconds: 6));
          await f.session.synchronizeNow();
          final retry = await f.db.select(f.db.hermesMessageMedia).getSingle();
          expect(
            retry.transferState,
            HermesMediaTransferState.backoff,
            reason: 'A retry must not mark held old cleanup as attempting',
          );
          expect(f.raw.gets, 1);
          // A late result cannot turn UNKNOWN into a saved/acknowledged file.
          f.vault.writer.release.complete();
          await f.session.waitForIdle();
          final late = await f.db.select(f.db.hermesMessageMedia).getSingle();
          expect(late.transferFence, retry.transferFence);
          expect(late.transferState, HermesMediaTransferState.backoff);
          expect(late.localDisposition, isNull);
          expect(f.raw.acks, 0);
          await expectLater(
            f.repository.finishMediaReceipt(
              oldWork,
              failure: HermesMediaReasonCode.unavailable,
            ),
            throwsA(
              isA<HermesMessengerException>().having(
                (e) => e.reason,
                'stale receipt fence',
                HermesMessengerFailure.gatewayEpochMismatch,
              ),
            ),
          );
        } finally {
          if (!f.vault.writer.release.isCompleted) {
            f.vault.writer.release.complete();
          }
          await pulling;
        }
      },
    );
  }

  test('Skip settles while file cleanup stays held and text sends', () async {
    f.raw.respondBytes = true;
    f.vault.writer.holdClose = true;
    f.topology.events.add(inboundEvent());
    final pulling = f.session.synchronizeNow();
    await until(() => f.vault.writer.closeEntered);
    final pending =
        (await f.repository.watchPendingMedia(await f.conversation()).first)
            .single;
    try {
      var skipped = false;
      final skipping = f.session
          .declineMediaReceipt(
            gatewayId: gateway,
            receiptId: pending.receiptId,
            transferFence: pending.transferFence,
          )
          .then((result) => skipped = result);
      await until(() => skipped);
      await skipping;
      await until(
        () async =>
            (await f.repository.loadGatewayRecovery(
              gateway,
            ))!.acknowledgedCursor ==
            1,
      );
      await pulling;
      await f.session.synchronizeNow();
      expect(
        await f.repository.watchPendingMedia(await f.conversation()).first,
        isEmpty,
      );
      expect(f.vault.writer.release.isCompleted, isFalse);
      expect(
        (await f.repository.loadGatewayRecovery(gateway))!.acknowledgedCursor,
        1,
      );
      await f.repository.queueText(
        conversationId: await f.conversation(),
        text: 'Synthetic next',
      );
      await until(() => f.topology.textSent.length == 1);
    } finally {
      f.vault.writer.release.complete();
      await pulling;
      await f.session.waitForIdle();
    }
  });

  test('startup keeps a saved decline through interrupted replay', () async {
    f.raw.release();
    f.topology.events.add(inboundEvent());
    await f.session.synchronizeNow();
    final row = await f.db.select(f.db.hermesMessageMedia).getSingle();
    expect(
      await f.repository.requestMediaDecline(
        gatewayId: gateway,
        receiptId: row.id,
        transferFence: row.transferFence,
      ),
      isTrue,
    );
    await f.restartInterrupted();
    expect(
      (await f.db.select(f.db.hermesMessageMedia).getSingle())
          .transferReasonCode,
      HermesMediaReasonCode.userDeclined,
    );
    expect(
      await f.repository.watchPendingMedia(await f.conversation()).first,
      isEmpty,
    );
  });

  test('startup recovery cannot reset a live same-process receive', () async {
    f.topology.events.add(inboundEvent());
    final pulling = f.session.synchronizeNow();
    await until(() => f.raw.gets == 1);
    try {
      final before = await f.db.select(f.db.hermesMessageMedia).getSingle();
      await f.repository.recoverInterruptedOutbox();
      final after = await f.db.select(f.db.hermesMessageMedia).getSingle();
      expect(after.transferState, HermesMediaTransferState.attempting);
      expect(after.transferFence, before.transferFence);
    } finally {
      f.raw.release();
      await pulling;
    }
  });

  test('text is sent while the inbound media GET never answers', () async {
    f.topology.events.add(inboundEvent());
    final pulling = f.session.synchronizeNow();
    await until(() => f.raw.gets == 1);
    try {
      final queued = await f.repository.queueText(
        conversationId: await f.conversation(),
        text: 'Synthetic next text',
      );
      await until(() => f.topology.textSent.length == 1);
      await until(
        () async =>
            (await f.repository
                    .watchConversationMessages(await f.conversation())
                    .first)
                .any(
                  (m) =>
                      m.id == queued.localMessageId &&
                      m.status == MessageStatus.sent,
                ),
      );
      expect(f.raw.cancelled, isFalse);
      expect(
        (await f.repository.loadGatewayRecovery(gateway))!.receiveCursor,
        0,
      );
      expect(f.raw.acks, 0);
    } finally {
      f.raw.release();
      await pulling;
    }
    await f.session.waitForIdle();
    expect(f.topology.textSent, hasLength(1));
  });

  test(
    'Skip cancels a GET before headers and clears the pending item',
    () async {
      f.topology.events.add(inboundEvent());
      final pulling = f.session.synchronizeNow();
      await until(() => f.raw.gets == 1);
      final pending =
          (await f.repository.watchPendingMedia(await f.conversation()).first)
              .single;
      try {
        final skipping = f.session.declineMediaReceipt(
          gatewayId: gateway,
          receiptId: pending.receiptId,
          transferFence: pending.transferFence,
        );
        await until(() => f.raw.cancelled);
        expect(await skipping, isTrue);
        await pulling;
        await f.session.synchronizeNow();
        expect(
          await f.repository.watchPendingMedia(await f.conversation()).first,
          isEmpty,
        );
        expect(
          (await f.repository.loadGatewayRecovery(gateway))!.receiveCursor,
          1,
        );
        expect(f.raw.acks, 1);
      } finally {
        f.raw.release();
        await pulling;
      }
    },
  );

  test('Queued text can be cancelled locally while the GET is held', () async {
    // Hold the first send so the next text stays Queued by channel ordering.
    final send = Completer<void>();
    f.topology.beforeTextDispatch = () => send.future;
    await f.repository.queueText(
      conversationId: await f.conversation(),
      text: 'Synthetic head',
    );
    await until(
      () async => (await f.db.select(f.db.hermesOutboxItems).get()).any(
        (r) => r.state == HermesOutboxState.attempting,
      ),
    );
    f.topology.events.add(inboundEvent());
    final pulling = f.session.synchronizeNow();
    await until(() => f.raw.gets == 1);
    try {
      final queued = await f.repository.queueText(
        conversationId: await f.conversation(),
        text: 'Synthetic cancelled',
      );
      await f.repository.cancelMessage(queued.localMessageId);
      expect(
        (await f.db.select(f.db.hermesOutboxItems).get()).last.state,
        HermesOutboxState.cancelled,
      );
      expect(f.raw.cancelled, isFalse);
    } finally {
      send.complete();
      f.raw.release();
      await pulling;
    }
  });

  test(
    'startup fences interrupted inbound work and leaves Retry available',
    () async {
      f.raw.release();
      f.topology.events.add(inboundEvent());
      await f.session.synchronizeNow();
      await f.session.dispose(cause: HermesSocketRetireCause.lifecycle);
      final before = await f.db.select(f.db.hermesMessageMedia).getSingle();
      await (f.db.update(f.db.hermesMessageMedia)).write(
        const HermesMessageMediaCompanion(
          transferState: Value(HermesMediaTransferState.attempting),
          inboundNextAttemptAt: Value(null),
        ),
      );
      f.topology.events.clear();
      f.repository = DriftHermesMessengerRepository(f.db);
      await f.start();
      final row = await f.db.select(f.db.hermesMessageMedia).getSingle();
      expect(row.transferState, HermesMediaTransferState.backoff);
      expect(row.transferFence, greaterThan(before.transferFence));
      final pending =
          (await f.repository.watchPendingMedia(await f.conversation()).first)
              .single;
      expect(pending.transferring, isFalse);
      expect(
        await f.session.declineMediaReceipt(
          gatewayId: gateway,
          receiptId: row.id,
          transferFence: row.transferFence,
        ),
        isTrue,
      );
    },
  );
}

class HeldInboundVault implements HermesMediaVaultPort {
  final writer = HeldInboundWriter();
  @override
  Future<HermesMediaWriteOperation> beginStore(
    HermesMediaStoreIntent intent,
  ) async => writer;
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected vault call');
}

class HeldInboundWriter implements HermesMediaWriteOperation {
  final release = Completer<void>();
  bool holdClose = false;
  bool holdWrite = false;
  bool writeEntered = false;
  bool closeEntered = false;
  bool cancelled = false;
  @override
  void requestCancel() {
    cancelled = true;
  }

  @override
  Future<void> close() async {
    closeEntered = true;
    if (holdClose) await release.future;
  }

  @override
  Future<HermesStoredMedia> write(Stream<List<int>> bytes) async {
    await bytes.drain<void>();
    writeEntered = true;
    if (holdWrite) await release.future;
    throw const FormatException('Synthetic file failure');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected writer call');
}

class HeldInboundAdapter implements HttpClientAdapter {
  final _held = Completer<ResponseBody>();
  bool respondBytes = false;
  int gets = 0;
  int acks = 0;
  bool cancelled = false;
  void release() {
    if (!_held.isCompleted) _held.complete(ResponseBody.fromString('', 503));
  }

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (options.uri.path.endsWith('/media-context')) {
      return ResponseBody.fromString(
        jsonEncode({
          'protocolVersion': 2,
          'type': 'media_context',
          'gatewayId': gateway,
          'accountGeneration': gateway,
          'gatewayGeneration': gateway,
          'deviceId': gateway,
          'deviceGeneration': gateway,
          'capabilityRevision': 1,
        }),
        200,
      );
    }
    if (options.uri.path.endsWith('/ack')) {
      acks++;
      final body = options.data! as Map;
      return ResponseBody.fromString(
        jsonEncode({
          'protocolVersion': 2,
          'deviceGeneration': gateway,
          'throughCursor': body['throughCursor'],
          'mediaDispositions': [
            for (final d in body['mediaDispositions'] as List)
              {
                'eventId': d['eventId'],
                'mediaId': d['mediaId'],
                'disposition': d['disposition'],
              },
          ],
        }),
        200,
      );
    }
    gets++;
    if (respondBytes) {
      return ResponseBody(Stream.value(Uint8List.fromList([1, 2, 3])), 200);
    }
    unawaited(
      cancelFuture?.then((_) {
        cancelled = true;
        release();
      }),
    );
    return _held.future;
  }

  @override
  void close({bool force = false}) {
    release();
  }
}

class _Auth implements HermesRelayAuthSession {
  @override
  String? currentAccessToken() => 'synthetic-token';
  @override
  Future<bool> ensureValidToken() async => true;
  @override
  void verifyIdentity() {}
}

class _Relay
    implements
        HermesRelayTransport,
        HermesRelayVersionedTransport,
        HermesRelayRichTransport,
        HermesRelayMediaTransportOwner {
  _Relay(this.topology, this.media);
  final MediaRelayFixture topology;
  @override
  final HermesRelayMediaTransport media;
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected relay call');
  @override
  Future<HermesRelayProtocolDescriptor> discoverProtocol({
    int maximumVersion = 2,
    Set<HermesRelayProtocolCapability> acceptedCapabilities =
        hermesRelaySupportedCapabilities,
  }) => topology.discoverProtocol(
    maximumVersion: maximumVersion,
    acceptedCapabilities: acceptedCapabilities,
  );
  @override
  Future<List<HermesRelayGateway>> listActiveGateways() =>
      topology.listActiveGateways();
  @override
  Future<List<HermesRelayChannel>> listChannels(String gatewayId) =>
      topology.listChannels(gatewayId);
  @override
  Future<HermesRelayVersionedDevice> registerDeviceV2(
    String gatewayId,
    String deviceId, {
    required HermesRelayProtocolDescriptor protocol,
  }) => topology.registerDeviceV2(gatewayId, deviceId, protocol: protocol);
  @override
  Future<HermesRelayCapabilityProfile> getCapabilityProfile({
    required String gatewayId,
    required String deviceId,
    required String deviceGeneration,
    required HermesRelayProtocolDescriptor protocol,
  }) => topology.getCapabilityProfile(
    gatewayId: gatewayId,
    deviceId: deviceId,
    deviceGeneration: deviceGeneration,
    protocol: protocol,
  );
  @override
  Future<HermesRelayCapabilityProfileUpdate> putCapabilityProfile({
    required String gatewayId,
    required HermesRelayCapabilityProfileMutation mutation,
    required HermesRelayProtocolDescriptor protocol,
  }) => topology.putCapabilityProfile(
    gatewayId: gatewayId,
    mutation: mutation,
    protocol: protocol,
  );
  @override
  Future<HermesRelayEventPageV2> pageRichEventsV2({
    required String gatewayId,
    required String deviceId,
    required String deviceGeneration,
    required int capabilityRevision,
    required Set<HermesRelayProtocolCapability> effectiveCapabilities,
    required int afterCursor,
    int limit = 50,
    required HermesRelayProtocolDescriptor protocol,
  }) => topology.pageRichEventsV2(
    gatewayId: gatewayId,
    deviceId: deviceId,
    deviceGeneration: deviceGeneration,
    capabilityRevision: capabilityRevision,
    effectiveCapabilities: effectiveCapabilities,
    afterCursor: afterCursor,
    limit: limit,
    protocol: protocol,
  );
  @override
  Future<HermesRelayLiveSocket> openRichLive({
    required String gatewayId,
    required String deviceId,
    required String deviceGeneration,
    required int capabilityRevision,
    required HermesRelayProtocolDescriptor protocol,
  }) => topology.openRichLive(
    gatewayId: gatewayId,
    deviceId: deviceId,
    deviceGeneration: deviceGeneration,
    capabilityRevision: capabilityRevision,
    protocol: protocol,
  );
  @override
  Future<HermesRelayMessageAccepted> submitAction({
    required String gatewayId,
    String? deviceId,
    String? deviceGeneration,
    int? capabilityRevision,
    required HermesRelayProtocolDescriptor protocol,
    required HermesRelaySendTextAction action,
  }) async {
    final accepted = await topology.submitAction(
      gatewayId: gatewayId,
      deviceId: deviceId,
      deviceGeneration: deviceGeneration,
      capabilityRevision: capabilityRevision,
      protocol: protocol,
      action: action,
    );
    final last = topology.events.fold<int>(
      0,
      (n, e) => (e['sequence']! as int) > n ? e['sequence']! as int : n,
    );
    return HermesRelayMessageAccepted.fromJson({
      'protocolVersion': 2,
      'type': 'message_accepted',
      'gatewayId': accepted.gatewayId,
      'channelId': accepted.channelId,
      'messageId': accepted.messageId,
      'bufferId': accepted.bufferId,
      'eventId': accepted.eventId,
      'sequence': last + accepted.sequence,
    });
  }
}

/// Advances only the existing two-minute budget; all database I/O stays real.
class ManualDeadline implements Timer {
  ManualDeadline(this.callback);
  void Function()? callback;
  @override
  bool get isActive => callback != null;
  @override
  int get tick => 0;
  @override
  void cancel() => callback = null;
  void fire() {
    final run = callback;
    callback = null;
    run?.call();
  }
}
