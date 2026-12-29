// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:drift/native.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/services/hermes/hermes_relay_client.dart';
import 'package:unboundchat/services/hermes/hermes_relay_protocol.dart';
import 'package:unboundchat/services/hermes/hermes_relay_session.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';

const _device = '11111111-1111-4111-8111-111111111111';
const _generation = '22222222-2222-4222-8222-222222222222';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppDatabase db;
  late DriftHermesMessengerRepository repository;
  late SyncIdentityGuard guard;
  late Directory scratch;
  late File databaseFile;

  setUp(() async {
    final parent = Directory('build/hermes-faults');
    await parent.create(recursive: true);
    scratch = await parent.createTemp('recovery-');
    databaseFile = File('${scratch.path}/app.sqlite');
    db = AppDatabase.forTesting(NativeDatabase(databaseFile));
    repository = DriftHermesMessengerRepository(db);
    guard = SyncIdentityGuard(
      identity: LocalDataIdentity.authenticated('account-one'),
      currentSupabaseUserId: () => 'account-one',
    );
  });

  tearDown(() async {
    await db.close();
    await scratch.delete(recursive: true);
  });

  test('restart ACKs a crash-saved real page before reading again', () async {
    await repository.bindChannel(
      gatewayId: 'gateway-1',
      localDeviceId: _device,
      channelId: 'channel-1',
      displayName: 'Helper',
    );
    final firstRelay = _CrashRelay()
      ..pages.add(
        _eventPage(after: 0, sequence: 1, text: 'saved before the crash'),
      )
      ..ackErrors.add(
        const HermesRelayTransportException(
          HermesRelayTransportFailure.timedOut,
        ),
      );
    final firstSession = HermesRelaySession(
      repository: repository,
      relay: firstRelay,
      identityGuard: guard,
    );

    await expectLater(
      firstSession.start(localDeviceId: _device),
      throwsA(isA<HermesRelayTransportException>()),
    );
    await firstSession.dispose(cause: HermesSocketRetireCause.lifecycle);

    var snapshot = await repository.loadGatewayRecovery('gateway-1');
    expect(
      (
        snapshot!.receiveCursor,
        snapshot.acknowledgedCursor,
        snapshot.pendingAckCursor,
      ),
      (1, 0, 1),
    );
    final localId = (await db.select(db.messages).getSingle()).id;
    expect(firstRelay.sockets, isEmpty);

    await db.close();
    db = AppDatabase.forTesting(NativeDatabase(databaseFile));
    repository = DriftHermesMessengerRepository(db);
    final secondRelay = _CrashRelay()
      ..beforeAck = (through) async {
        final saved = await repository.loadGatewayRecovery('gateway-1');
        expect(saved!.receiveCursor, through);
        expect((await db.select(db.messages).getSingle()).id, localId);
      };
    final secondSession = HermesRelaySession(
      repository: repository,
      relay: secondRelay,
      identityGuard: guard,
    );
    addTearDown(
      () => secondSession.dispose(cause: HermesSocketRetireCause.lifecycle),
    );
    await secondSession.start(localDeviceId: _device);

    snapshot = await repository.loadGatewayRecovery('gateway-1');
    expect(
      (
        snapshot!.receiveCursor,
        snapshot.acknowledgedCursor,
        snapshot.pendingAckCursor,
      ),
      (1, 1, null),
    );
    expect((await db.select(db.messages).getSingle()).id, localId);
    expect(
      secondRelay.operations.indexOf('ack-1'),
      lessThan(secondRelay.operations.indexOf('page-1')),
    );
    expect(
      secondRelay.operations.indexOf('page-1'),
      lessThan(secondRelay.operations.indexOf('open-gateway-1')),
    );
  });

  test(
    'failed SQLite receive rolls back message, cursor and ACK together',
    () async {
      await repository.bindChannel(
        gatewayId: 'gateway-1',
        localDeviceId: _device,
        channelId: 'channel-1',
        displayName: 'Helper',
      );
      await db.customStatement(
        "CREATE TRIGGER fault_receive BEFORE INSERT ON messages "
        "BEGIN SELECT RAISE(ABORT, 'injected_sqlite_ioerr'); END",
      );
      final relay = _CrashRelay()
        ..pages.add(_eventPage(after: 0, sequence: 1, text: 'accepted-event'));
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );
      await expectLater(
        session.start(localDeviceId: _device),
        throwsA(isA<Exception>()),
      );
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
      expect(await db.select(db.messages).get(), isEmpty);
      expect(relay.operations.where((op) => op.startsWith('ack-')), isEmpty);
      final failed = await repository.loadGatewayRecovery('gateway-1');
      expect(failed!.receiveCursor, 0);
      await db.customStatement('DROP TRIGGER fault_receive');
      await db.close();
      db = AppDatabase.forTesting(NativeDatabase(databaseFile));
      repository = DriftHermesMessengerRepository(db);
      final recovered = _CrashRelay()
        ..pages.add(_eventPage(after: 0, sequence: 1, text: 'accepted-event'))
        ..beforeAck = (through) async {
          expect((await db.select(db.messages).get()).length, 1);
          expect(
            (await repository.loadGatewayRecovery('gateway-1'))!.receiveCursor,
            through,
          );
        };
      final retry = HermesRelaySession(
        repository: repository,
        relay: recovered,
        identityGuard: guard,
      );
      addTearDown(
        () => retry.dispose(cause: HermesSocketRetireCause.lifecycle),
      );
      await retry.start(localDeviceId: _device);
      expect(await db.select(db.messages).get(), hasLength(1));
      expect(recovered.operations.where((op) => op == 'ack-1'), hasLength(1));
    },
  );

  test(
    'an earlier adoption survives a later gateway registration failure',
    () async {
      final firstRelay = _CrashRelay.twoGateways()
        ..registerErrors['gateway-2'] = const HermesRelayTransportException(
          HermesRelayTransportFailure.timedOut,
        );
      final firstSession = HermesRelaySession(
        repository: repository,
        relay: firstRelay,
        identityGuard: guard,
      );

      await expectLater(
        firstSession.start(localDeviceId: _device),
        throwsA(isA<HermesRelayTransportException>()),
      );
      await firstSession.dispose(cause: HermesSocketRetireCause.lifecycle);

      final first = await repository.loadGatewayRecovery('gateway-1');
      final second = await repository.loadGatewayRecovery('gateway-2');
      expect(first!.deviceGeneration, _generation);
      expect(second, equals(null));
      expect(firstRelay.sockets, isEmpty);
      expect(await db.select(db.hermesChannelBindings).get(), isEmpty);

      final secondRelay = _CrashRelay.twoGateways();
      final secondSession = HermesRelaySession(
        repository: repository,
        relay: secondRelay,
        identityGuard: guard,
      );
      addTearDown(
        () => secondSession.dispose(cause: HermesSocketRetireCause.lifecycle),
      );
      await secondSession.start(localDeviceId: _device);

      expect(
        (await repository.loadGatewayRecovery('gateway-2'))!.deviceGeneration,
        _generation,
      );
      expect(await db.select(db.hermesChannelBindings).get(), hasLength(2));
      expect(secondRelay.openedGatewayIds, ['gateway-1', 'gateway-2']);
    },
  );
}

HermesRelayEventPageV2 _eventPage({
  required int after,
  required int sequence,
  required String text,
}) => HermesRelayEventPageV2.fromJson(
  {
    'protocolVersion': 2,
    'kind': 'events',
    'deviceGeneration': _generation,
    'events': [
      {
        'eventId': 'event-$sequence',
        'sequence': sequence,
        'createdAt': 1000 + sequence,
        'type': 'message_created',
        'gatewayId': 'gateway-1',
        'channelId': 'channel-1',
        'messageId': 'message-$sequence',
        'direction': 'hermes_to_app',
        'content': text,
        'metadata': const {
          'version': 1,
          'contentKind': 'text',
          'textFormat': 'plain',
        },
      },
    ],
    'nextCursor': sequence,
  },
  expectedGatewayId: 'gateway-1',
  expectedDeviceGeneration: _generation,
  afterCursor: after,
  limit: 50,
);

final class _CrashRelay
    implements HermesRelayTransport, HermesRelayVersionedTransport {
  _CrashRelay()
    : gateways = const [
        HermesRelayGateway(gatewayId: 'gateway-1', active: true),
      ],
      channelsByGateway = const {
        'gateway-1': [
          HermesRelayChannel(
            gatewayId: 'gateway-1',
            channelId: 'channel-1',
            displayName: 'Helper',
            archived: false,
          ),
        ],
      };

  _CrashRelay.twoGateways()
    : gateways = const [
        HermesRelayGateway(gatewayId: 'gateway-1', active: true),
        HermesRelayGateway(gatewayId: 'gateway-2', active: true),
      ],
      channelsByGateway = const {
        'gateway-1': [
          HermesRelayChannel(
            gatewayId: 'gateway-1',
            channelId: 'channel-1',
            displayName: 'First',
            archived: false,
          ),
        ],
        'gateway-2': [
          HermesRelayChannel(
            gatewayId: 'gateway-2',
            channelId: 'channel-2',
            displayName: 'Second',
            archived: false,
          ),
        ],
      };

  final descriptor = HermesRelayProtocolDescriptor.fromJson({
    'protocolVersion': 2,
    'capabilities': const [
      'typed_text_actions',
      'typed_text_events',
      'history_gaps',
    ],
    'actions': const ['send_text'],
    'eventTypes': const ['message_created', 'message_edited'],
  });
  final List<HermesRelayGateway> gateways;
  final Map<String, List<HermesRelayChannel>> channelsByGateway;
  final pages = <HermesRelayEventPageV2>[];
  final ackErrors = <Object>[];
  Future<void> Function(int)? beforeAck;
  final registerErrors = <String, Object>{};
  final operations = <String>[];
  final sockets = <_CrashSocket>[];
  final openedGatewayIds = <String>[];

  @override
  Future<HermesRelayProtocolDescriptor> discoverProtocol({
    int maximumVersion = 2,
    Set<HermesRelayProtocolCapability> acceptedCapabilities =
        hermesRelaySupportedCapabilities,
  }) async => descriptor;

  @override
  Future<List<HermesRelayGateway>> listActiveGateways() async => gateways;

  @override
  Future<List<HermesRelayChannel>> listChannels(String gatewayId) async =>
      channelsByGateway[gatewayId] ?? const [];

  @override
  Future<HermesRelayVersionedDevice> registerDeviceV2(
    String gatewayId,
    String deviceId, {
    required HermesRelayProtocolDescriptor protocol,
  }) async {
    operations.add('register-$gatewayId');
    final error = registerErrors[gatewayId];
    if (error != null) throw error;
    return HermesRelayVersionedDevice.fromJson({
      'protocolVersion': 2,
      'deviceId': deviceId,
      'createdAt': 1,
      'deviceGeneration': _generation,
    });
  }

  @override
  Future<HermesRelayEventPageV2> pageEventsV2({
    required String gatewayId,
    required String deviceId,
    required String deviceGeneration,
    required int afterCursor,
    int limit = 50,
    required HermesRelayProtocolDescriptor protocol,
  }) async {
    operations.add('page-$afterCursor');
    if (pages.isNotEmpty) return pages.removeAt(0);
    return HermesRelayEventPageV2.fromJson(
      {
        'protocolVersion': 2,
        'kind': 'empty',
        'deviceGeneration': deviceGeneration,
        'events': const <Object>[],
        'nextCursor': afterCursor,
      },
      expectedGatewayId: gatewayId,
      expectedDeviceGeneration: deviceGeneration,
      afterCursor: afterCursor,
      limit: limit,
    );
  }

  @override
  Future<HermesRelayAcknowledgementV2> acknowledgeV2({
    required String gatewayId,
    required String deviceId,
    required String deviceGeneration,
    required int throughCursor,
    required HermesRelayProtocolDescriptor protocol,
  }) async {
    await beforeAck?.call(throughCursor);
    operations.add('ack-$throughCursor');
    if (ackErrors.isNotEmpty) throw ackErrors.removeAt(0);
    return HermesRelayAcknowledgementV2.fromJson(
      {
        'protocolVersion': 2,
        'deviceGeneration': deviceGeneration,
        'throughCursor': throughCursor,
      },
      expectedDeviceGeneration: deviceGeneration,
      expectedThroughCursor: throughCursor,
    );
  }

  @override
  Future<HermesRelayLiveSocket> openLive({
    required String gatewayId,
    required String deviceId,
  }) async {
    operations.add('open-$gatewayId');
    openedGatewayIds.add(gatewayId);
    final socket = _CrashSocket();
    sockets.add(socket);
    return socket;
  }

  @override
  Future<HermesRelayDevice> registerDevice(String gatewayId, String deviceId) =>
      throw UnsupportedError('v1 is not expected');

  @override
  Future<HermesRelayEventPage> pageEvents({
    required String gatewayId,
    required String deviceId,
    required int afterCursor,
    int limit = 50,
  }) => throw UnsupportedError('v1 is not expected');

  @override
  Future<void> acknowledge({
    required String gatewayId,
    required String deviceId,
    required int throughCursor,
  }) => throw UnsupportedError('v1 is not expected');

  @override
  Future<HermesRelaySubmission> submitText({
    required String gatewayId,
    required String channelId,
    required String clientMessageId,
    required String text,
  }) => throw UnsupportedError('v1 is not expected');

  @override
  Future<HermesRelayMessageAccepted> submitAction({
    required String gatewayId,
    String? deviceId,
    String? deviceGeneration,
    int? capabilityRevision,
    required HermesRelayProtocolDescriptor protocol,
    required HermesRelaySendTextAction action,
  }) => throw UnsupportedError('no outbox in this test');

  @override
  Future<void> putPushToken({
    required String gatewayId,
    required String deviceId,
    required HermesPushToken token,
  }) async {}

  @override
  Future<void> deletePushToken({
    required String gatewayId,
    required String deviceId,
  }) async {}
}

final class _CrashSocket implements HermesRelayLiveSocket {
  final controller = StreamController<Object?>();
  bool _listened = false;

  @override
  Future<void> close() async {
    if (!_listened) unawaited(controller.stream.drain<void>());
    await controller.close();
  }

  @override
  Stream<Object?> get frames {
    _listened = true;
    return controller.stream;
  }

  @override
  Future<void> get ready async {}
}
