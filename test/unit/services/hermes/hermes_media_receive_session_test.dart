// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:dio/dio.dart';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart'
    show ApplyInterceptor, QueryExecutor, QueryInterceptor, TransactionExecutor;
import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/core/utils/log_ref.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_transient_status.dart';
import 'package:unboundchat/services/hermes/hermes_media_vault.dart';
import 'package:unboundchat/services/hermes/hermes_relay_client.dart';
import 'package:unboundchat/services/hermes/hermes_relay_media.dart';
import 'package:unboundchat/services/hermes/hermes_relay_capabilities.dart';
import 'package:unboundchat/services/hermes/hermes_relay_protocol.dart';
import 'package:unboundchat/services/hermes/hermes_relay_session.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';

import '../../../helpers/controlled_hermes_media_repository.dart';
import '../../../helpers/hermes_media_relay_fixture.dart'
    show MediaRelayFixture, mediaRelayFixtureChannel, mediaVaultFixtureVersion;
import '../../../helpers/service_failure_logs.dart';

const _id = '11111111-1111-4111-8111-111111111111';
const _channel = '33333333-3333-4333-8333-333333333333';
Map<String, Object?> _event(int n) => {
  'eventId': 'event-$n',
  'sequence': n,
  'createdAt': n,
  'type': 'message_created',
  'gatewayId': _id,
  'channelId': _channel,
  'messageId': 'message-$n',
  'direction': 'app_to_hermes',
  'content': '',
  'metadata': {
    'version': 3,
    'contentKind': 'media',
    'textFormat': 'plain',
    'media': {
      'mediaId': '${n + 2}2222222-2222-4222-8222-222222222222',
      'kind': 'document',
      'mime': 'text/plain',
      'filename': 'Synthetic.txt',
      'size': 3,
      'sha256': sha256.convert([1, 2, 3]).toString(),
    },
    'recipient': {
      'deviceId': _id,
      'deviceGeneration': _id,
      'capabilityRevisionAtEvent': 1,
      'responsibility': 'media_required',
    },
  },
};

Map<String, Object?> _textEvent(int n, String channel) => {
  ..._event(n),
  'channelId': channel,
  'content': 'Synthetic independent text',
  'metadata': {'version': 1, 'contentKind': 'text', 'textFormat': 'plain'},
};

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}

Future<void> _until(FutureOr<bool> Function() condition) async {
  for (var n = 0; n < 500; n++) {
    if (await condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  fail('Synthetic receive work did not reach expected state');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late AppDatabase db;
  late _ReceiptCommitObserver receiptCommit;
  late DriftHermesMessengerRepository repository;
  late HermesMediaVaultPort vault;
  late HermesRelaySession session;
  late MediaRelayFixture relay;
  late DateTime now;
  String? currentAccount = 'synthetic-receive';
  Object? expectedNativeCloseFailure;
  final identity = LocalDataIdentity.authenticated('synthetic-receive');
  const secure = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  setUp(() async {
    root = await Directory.systemTemp.createTemp('hermes-receive-');
    AppDirectories.clearCache();
    PathProviderPlatform.instance = _Paths(root.path);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          secure,
          (call) async => call.method == 'read' ? '12' * 32 : null,
        );
    now = DateTime.utc(2026, 9, 11);
    currentAccount = 'synthetic-receive';
    expectedNativeCloseFailure = null;
    receiptCommit = _ReceiptCommitObserver();
    db = AppDatabase.forTesting(
      NativeDatabase(
        File('${root.path}/database.sqlite'),
      ).interceptWith(receiptCommit),
      localDataIdentity: identity,
    );
    repository = DriftHermesMessengerRepository(db, now: () => now);
    vault = repository.createMediaVault(
      identity: identity,
      admission: LocalDataWorkAdmissionBarrier(identity),
      exports: LocalDataExportOperationBarrier(),
      isCurrent: () => true,
    );
    relay = MediaRelayFixture();
    session = HermesRelaySession(
      repository: repository,
      identityGuard: SyncIdentityGuard(
        identity: identity,
        currentSupabaseUserId: () => currentAccount,
      ),
      relay: relay,
      mediaVault: vault,
      acceptedCapabilities: {
        ...hermesRelaySupportedCapabilities,
        HermesRelayProtocolCapability.privateMedia,
      },
    );
    await session.start(localDeviceId: _id);
  });
  tearDown(() async {
    if (expectedNativeCloseFailure == null) {
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    } else {
      await expectLater(
        session.dispose(cause: HermesSocketRetireCause.lifecycle),
        throwsA(same(expectedNativeCloseFailure)),
      );
    }
    await vault.quiesce();
    await db.close();
    await HermesMediaVault.releaseClosedPartition(identity);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secure, null);
    AppDirectories.clearCache();
    await root.delete(recursive: true);
  });

  Future<MediaRelayFixture> restartReceiptSession({
    HermesMessengerRepository? sessionRepository,
  }) async {
    await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    final next = MediaRelayFixture();
    relay = next;
    session = HermesRelaySession(
      repository: sessionRepository ?? repository,
      relay: relay,
      mediaVault: vault,
      identityGuard: SyncIdentityGuard(
        identity: identity,
        currentSupabaseUserId: () => currentAccount,
      ),
      acceptedCapabilities: {
        ...hermesRelaySupportedCapabilities,
        HermesRelayProtocolCapability.privateMedia,
      },
    );
    await session.start(localDeviceId: _id);
    return next;
  }

  test(
    'persistent media debt backs off and bounds retained text rescans',
    () async {
      final logs = captureServiceFailureLogs();
      final timers = <_DebtTimer>[];
      await _withDebtTimers(timers, () async {
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
        session = HermesRelaySession(
          repository: repository,
          relay: relay,
          mediaVault: vault,
          identityGuard: SyncIdentityGuard(
            identity: identity,
            currentSupabaseUserId: () => currentAccount,
          ),
          acceptedCapabilities: {
            ...hermesRelaySupportedCapabilities,
            HermesRelayProtocolCapability.privateMedia,
          },
          reconnectDelays: const [Duration(milliseconds: 11)],
          timerFactory: (delay, callback) {
            final timer = _DebtTimer(delay, callback);
            timers.add(timer);
            return timer;
          },
        );
        await session.start(localDeviceId: _id);
        const otherChannel = '43333333-3333-4333-8333-333333333333';
        relay.events.addAll([
          _event(1),
          for (var n = 2; n <= 151; n++) _textEvent(n, otherChannel),
        ]);
        relay.media.downloadSource = (_) async => Stream.value([9]);
        await session.synchronizeNow();
        await session.waitForIdle();
        for (var attempt = 0; attempt < 4; attempt++) {
          final active = timers.where((timer) => timer.isActive).single;
          expect(active.delay, Duration(milliseconds: 11 << attempt));
          final before = relay.pageCursors.length;
          active.fire();
          await session.waitForIdle();
          expect(relay.pageCursors.length - before, lessThanOrEqualTo(2));
          expect(relay.pageCursors.last, 151);
          final snapshot = (await repository.loadGatewayRecovery(_id))!;
          expect(snapshot.receiveCursor, 0);
          expect(snapshot.acknowledgedCursor, 0);
        }
        // Reconnection must re-arm debt observed during its paused catch-up,
        // retaining the debt's growing backoff across socket replacement.
        relay.failLive(
          const HermesRelayTransportException(
            HermesRelayTransportFailure.networkUnavailable,
          ),
        );
        await session.waitForIdle();
        timers.last.fire();
        await session.waitForIdle();
        expect(
          timers.where((timer) => timer.isActive).single.delay,
          const Duration(milliseconds: 352),
        );
        // A durable hint bypasses the parked timer and projects the new tail.
        relay.events.add(_textEvent(152, otherChannel));
        relay.wake();
        await session.waitForIdle();
        expect(await db.select(db.hermesMessageBindings).get(), hasLength(151));
        // A later unresolved media page must remain replayable past the
        // cached text frontier, even when the first debt is still blocked.
        relay.events.add({
          ..._event(3),
          'eventId': 'event-153',
          'sequence': 153,
          'messageId': 'message-153',
          'channelId': otherChannel,
        });
        relay.wake();
        await session.waitForIdle();
        now = now.add(const Duration(seconds: 10));
        relay.media.downloadSource = (event) async =>
            Stream.value(event == 'event-1' ? [9] : [1, 2, 3]);
        timers.where((timer) => timer.isActive).single.fire();
        await session.waitForIdle();
        final later = (await db.select(db.hermesMessageMedia).get())
            .singleWhere((row) => row.eventId == 'event-153');
        expect(later.localDisposition, HermesMediaLocalDisposition.saved);
        expect((await repository.loadGatewayRecovery(_id))!.receiveCursor, 0);
        now = now.add(const Duration(seconds: 10));
        relay.media.downloadSource = (_) async => Stream.value([1, 2, 3]);
        relay.wake();
        await session.waitForIdle();
        expect(
          (await repository.loadGatewayRecovery(_id))!.acknowledgedCursor,
          153,
        );
        expect(logs.join('\n'), contains('operation=media_debt_retry'));
        expect(logs.join('\n'), contains('delayMs=88'));
        expect(timers.where((timer) => timer.isActive), isEmpty);
      });
    },
  );

  test(
    'first recipient receipt retains its ID across transient retry',
    () async {
      final policy = await restartReceiptSession();
      policy.events.add(_event(1));
      var calls = 0;
      policy.media.downloadSource = (_) async {
        if (++calls == 1) {
          throw const FormatException('Synthetic transient receive failure');
        }
        return Stream.value([1, 2, 3]);
      };
      await session.synchronizeNow();
      final first = await db.select(db.hermesMessageMedia).getSingle();
      expect(first.transferState, HermesMediaTransferState.backoff);
      now = now.add(const Duration(seconds: 6));
      await session.synchronizeNow();
      final second = await db.select(db.hermesMessageMedia).getSingle();
      expect(second.id, first.id);
      expect(second.transferFence, greaterThan(first.transferFence));
      expect(policy.media.downloads, hasLength(2));
      expect(second.relayDisposition, HermesMediaRelayDisposition.saved);
    },
  );

  test(
    'saved receipt downloads for its exact recipient after restart',
    () async {
      relay.events.add(_event(1));
      relay.media.downloadSource = (_) async =>
          throw const FormatException('Synthetic legacy failure');
      await session.synchronizeNow();
      final old = await db.select(db.hermesMessageMedia).getSingle();
      final policy = await restartReceiptSession();
      policy.events.add(_event(1));
      now = now.add(const Duration(seconds: 6));
      await session.synchronizeNow();
      expect(policy.media.downloads, ['event-1']);
      final settled = await db.select(db.hermesMessageMedia).getSingle();
      expect(settled.id, old.id);
      expect(settled.eventId, old.eventId);
      expect(settled.relayDisposition, HermesMediaRelayDisposition.saved);
      expect(settled.transferFence, greaterThan(old.transferFence));
      final lease = await vault.openVerifiedRead(
        HermesMediaAssetVersion(settled.assetId, settled.assetGeneration),
      );
      try {
        expect(await lease.plaintext.expand((chunk) => chunk).toList(), [
          1,
          2,
          3,
        ]);
      } finally {
        await lease.close();
      }

      await session.synchronizeNow();
      expect(policy.media.downloads, ['event-1']);
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
    },
  );

  test(
    'recipient renewal joins retained actual HTTP close before advancing SQL debt',
    () async {
      relay.events.add(_event(1));
      relay.media.downloadSource = (_) async =>
          throw const FormatException('Synthetic first recipient read failed');
      await session.synchronizeNow();
      final before = await db.select(db.hermesMessageMedia).getSingle();
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
      final failure = StateError('Synthetic native response close unknown');
      var nativeCloses = 0;
      var physicalRequests = 0;
      final response = StreamController<Uint8List>(
        onCancel: () async {
          nativeCloses++;
          throw failure;
        },
      );
      final dio = Dio()
        ..httpClientAdapter = _RecipientRawAdapter((request) {
          if (request.uri.path.endsWith('/media-context')) {
            return ResponseBody.fromString(
              jsonEncode({
                'protocolVersion': 2,
                'type': 'media_context',
                'gatewayId': _id,
                'accountGeneration': _id,
                'gatewayGeneration': _id,
                'deviceId': _id,
                'deviceGeneration': _id,
                'capabilityRevision': 1,
              }),
              200,
            );
          }
          physicalRequests++;
          return ResponseBody(response.stream, 200);
        });
      final client = HermesRelayClient(
        baseUri: Uri.parse('https://relay.example.test'),
        dio: dio,
        auth: _RecipientRawAuth(() {
          if (currentAccount != identity.userId) {
            throw StateError('original recipient retired');
          }
        }),
      );
      // Fail one actual raw subscription close before constructing the replacement
      // session. Its original transport owner must keep that debt, not a fake port.
      final protocol = await relay.discoverProtocol();
      await expectLater(
        client.media.download(
          HermesRelayMediaRequest(
            gatewayId: _id,
            deviceId: _id,
            deviceGeneration: _id,
            capabilityRevision: 1,
            protocol: protocol,
          ),
          mediaId: _id,
          eventId: _id,
          consume: (_) async =>
              throw const FormatException('Synthetic consumer failed'),
        ),
        throwsA(same(failure)),
      );
      session = HermesRelaySession(
        repository: repository,
        relay: _RecipientHttpRelay(relay, client.media),
        mediaVault: vault,
        identityGuard: SyncIdentityGuard(
          identity: identity,
          currentSupabaseUserId: () => currentAccount,
        ),
        acceptedCapabilities: {
          ...hermesRelaySupportedCapabilities,
          HermesRelayProtocolCapability.privateMedia,
        },
      );
      expectedNativeCloseFailure = failure;
      await session.start(localDeviceId: _id);
      final admitted = await db.select(db.hermesMessageMedia).getSingle();
      expect(admitted, before);
      await expectLater(
        session.requestRecipientHistory(
          gatewayId: _id,
          receiptId: before.id,
          transferFence: before.transferFence,
          assetVersion: HermesMediaAssetVersion(
            before.assetId,
            before.assetGeneration,
          ),
        ),
        throwsA(same(failure)),
      );
      expect(await db.select(db.hermesMessageMedia).getSingle(), before);
      expect(nativeCloses, 1);
      expect(physicalRequests, 1);
      expect(relay.media.acknowledgements, isEmpty);
      await expectLater(
        session.dispose(cause: HermesSocketRetireCause.lifecycle),
        throwsA(same(failure)),
      );
      expect(nativeCloses, 1);
      await response.close();
      dio.close();
    },
  );

  test(
    'direct recipient retry conserves NULL without any transfer-policy port',
    () async {
      relay.events.add(_event(1));
      relay.media.downloadSource = (_) async =>
          throw const FormatException('Synthetic interrupted recipient read');
      await session.synchronizeNow();
      final before = await db.select(db.hermesMessageMedia).getSingle();
      relay.media.downloadSource = (_) async => Stream.value([1, 2, 3]);
      expect(
        await session.requestRecipientHistory(
          gatewayId: _id,
          receiptId: before.id,
          transferFence: before.transferFence,
          assetVersion: HermesMediaAssetVersion(
            before.assetId,
            before.assetGeneration,
          ),
          callerIsCurrent: () => true,
        ),
        isTrue,
      );
      final after = await db.select(db.hermesMessageMedia).getSingle();
      expect(after.id, before.id);
      expect(after.eventId, before.eventId);
      expect(after.receiptMessageId, before.receiptMessageId);
      expect(after.assetId, before.assetId);
      expect(after.transferFence, greaterThan(before.transferFence));
      expect(after.relayDisposition, HermesMediaRelayDisposition.saved);
      expect(relay.media.downloads, hasLength(2));
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
      expect(relay.textSent, isEmpty);
      final lease = await vault.openVerifiedRead(
        HermesMediaAssetVersion(after.assetId, after.assetGeneration),
      );
      try {
        expect(await lease.plaintext.expand((chunk) => chunk).toList(), [
          1,
          2,
          3,
        ]);
      } finally {
        await lease.close();
      }
    },
  );

  test('a committed recipient Retry outlives its retired UI caller', () async {
    relay.events.add(_event(1));
    relay.media.downloadSource = (_) async =>
        throw const FormatException('Synthetic interrupted recipient read');
    await session.synchronizeNow();
    final before = await db.select(db.hermesMessageMedia).getSingle();
    relay.media.downloadSource = (_) async => Stream.value([1, 2, 3]);
    var current = true;
    receiptCommit.onCommit = () => current = false;

    final renewed = await session.requestRecipientHistory(
      gatewayId: _id,
      receiptId: before.id,
      transferFence: before.transferFence,
      assetVersion: HermesMediaAssetVersion(
        before.assetId,
        before.assetGeneration,
      ),
      callerIsCurrent: () => current,
    );
    expect(current, isFalse);
    expect(renewed, isTrue);
    final after = await db.select(db.hermesMessageMedia).getSingle();
    expect(after.relayDisposition, HermesMediaRelayDisposition.saved);
    expect(relay.media.downloads, hasLength(2));
  });

  test(
    'direct recipient retry refuses stale asset and caller without replacing debt',
    () async {
      relay.events.add(_event(1));
      relay.media.downloadSource = (_) async =>
          throw const FormatException('Synthetic interrupted recipient read');
      await session.synchronizeNow();
      final before = await db.select(db.hermesMessageMedia).getSingle();
      expect(
        await session.requestRecipientHistory(
          gatewayId: _id,
          receiptId: before.id,
          transferFence: before.transferFence,
          assetVersion: HermesMediaAssetVersion(
            before.assetId,
            before.assetGeneration + 1,
          ),
        ),
        isFalse,
      );
      await expectLater(
        session.requestRecipientHistory(
          gatewayId: _id,
          receiptId: before.id,
          transferFence: before.transferFence,
          assetVersion: HermesMediaAssetVersion(
            before.assetId,
            before.assetGeneration,
          ),
          callerIsCurrent: () => false,
        ),
        throwsStateError,
      );
      expect(await db.select(db.hermesMessageMedia).getSingle(), before);
      expect(relay.media.downloads, hasLength(1));
      expect(relay.media.acknowledgements, isEmpty);
    },
  );

  test(
    'explicit recipient read waits for held old transport and writer retirement',
    () async {
      final policy = await restartReceiptSession();
      final held = Completer<void>();
      addTearDown(() {
        if (!held.isCompleted) held.complete();
      });
      policy.events.add(_event(1));
      var responses = 0;
      policy.media.downloadSource = (_) async {
        if (++responses == 1) await held.future;
        // The one current download must be the only physical consumer.
        expect(policy.media.activeDownloads, 1);
        return Stream.value([1, 2, 3]);
      };
      final oldRead = session.synchronizeNow();
      await _until(() => policy.media.activeDownloads == 1);
      final old = await db.select(db.hermesMessageMedia).getSingle();
      var renewed = false;
      final newRead = session
          .requestRecipientHistory(
            gatewayId: _id,
            receiptId: old.id,
            transferFence: old.transferFence,
            assetVersion: HermesMediaAssetVersion(
              old.assetId,
              old.assetGeneration,
            ),
          )
          .then((result) {
            renewed = true;
            return result;
          });
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(renewed, isFalse);
      expect(policy.media.downloads, hasLength(1));
      held.complete();
      await oldRead;
      expect(await newRead, isTrue);
      expect(policy.media.maximumDownloads, 1);
      expect(policy.media.downloads, hasLength(2));
      final current = await db.select(db.hermesMessageMedia).getSingle();
      expect(current.id, old.id);
      expect(current.transferFence, greaterThan(old.transferFence));
    },
  );

  test(
    'recipient caller invalidated while joining a held old read cannot borrow a later recipient request',
    () async {
      final policy = await restartReceiptSession();
      final held = Completer<void>();
      addTearDown(() {
        if (!held.isCompleted) held.complete();
      });
      policy.events.add(_event(1));
      policy.media.downloadSource = (_) async {
        await held.future;
        return Stream.value([1, 2, 3]);
      };
      final oldRead = session.synchronizeNow();
      await _until(() => policy.media.activeDownloads == 1);
      final old = await db.select(db.hermesMessageMedia).getSingle();
      var callerCurrent = true;
      final newRead = session.requestRecipientHistory(
        gatewayId: _id,
        receiptId: old.id,
        transferFence: old.transferFence,
        assetVersion: HermesMediaAssetVersion(old.assetId, old.assetGeneration),
        callerIsCurrent: () => callerCurrent,
      );
      final refused = expectLater(newRead, throwsStateError);
      var settled = false;
      final settlement = newRead.then<void>(
        (_) {
          settled = true;
        },
        onError: (Object error, StackTrace stack) {
          settled = true;
        },
      );
      callerCurrent = false;

      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(settled, isFalse);
      expect(policy.media.downloads, hasLength(1));
      held.complete();
      await oldRead;
      await refused;
      await settlement;
      final current = await db.select(db.hermesMessageMedia).getSingle();
      expect(current.id, old.id);
      expect(current.transferFence, old.transferFence);
      expect(policy.media.activeDownloads, 0);
      expect(policy.media.maximumDownloads, 1);
      expect(policy.media.downloads, hasLength(1));
    },
  );

  test('recipient recovery cannot renew a foreign receipt fence', () async {
    final policy = await restartReceiptSession();
    policy.events.add(_event(1));
    policy.media.downloadSource = (_) async =>
        throw const FormatException('Synthetic old read failed');
    await session.synchronizeNow();
    final old = await db.select(db.hermesMessageMedia).getSingle();
    final renewed = await session.requestRecipientHistory(
      gatewayId: _id,
      receiptId: old.id,
      transferFence: old.transferFence + 1,
      assetVersion: HermesMediaAssetVersion(old.assetId, old.assetGeneration),
    );
    expect(renewed, isFalse);
    final current = await db.select(db.hermesMessageMedia).getSingle();
    expect(current.id, old.id);
    expect(current.transferFence, old.transferFence);
    expect(policy.media.downloads, hasLength(1));
  });

  test(
    'later verified files cannot pass a held first event; downloads share two slots',
    () async {
      final first = Completer<void>();
      addTearDown(() {
        if (!first.isCompleted) first.complete();
      });
      relay.events.addAll([_event(1), _event(2), _event(3)]);
      relay.media.downloadSource = (event) async {
        if (event == 'event-1') await first.future;
        return Stream.value([1, 2, 3]);
      };
      final sync = session.synchronizeNow();
      await _until(
        () async =>
            (await db.select(db.hermesMediaAssets).get())
                .where((a) => a.state == HermesMediaAssetState.ready)
                .length ==
            2,
      );
      expect(relay.media.maximumDownloads, 2);
      expect((await repository.loadGatewayRecovery(_id))!.receiveCursor, 0);
      expect(await db.select(db.hermesMessageBindings).get(), isEmpty);
      expect(relay.media.acknowledgements, isEmpty);
      first.complete();
      await sync;
      await session.waitForIdle();
      final snapshot = (await repository.loadGatewayRecovery(_id))!;
      expect(snapshot.receiveCursor, 3);
      expect(snapshot.acknowledgedCursor, 3);
      expect(await db.select(db.hermesMessageBindings).get(), hasLength(3));
      final receipts = await db.select(db.hermesMessageMedia).get();
      expect(receipts, hasLength(3));
      expect(
        receipts.every(
          (r) =>
              r.role == HermesMediaLinkRole.receipt &&
              r.localDisposition == HermesMediaLocalDisposition.saved &&
              r.relayDisposition == HermesMediaRelayDisposition.saved,
        ),
        isTrue,
      );
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
    },
  );

  test(
    'held media projects independent text without crossing exact ACK',
    () async {
      const otherChannel = '43333333-3333-4333-8333-333333333333';
      final held = Completer<void>();
      addTearDown(() {
        if (!held.isCompleted) held.complete();
      });
      relay.events.addAll([
        _event(1),
        _textEvent(2, _channel),
        _textEvent(3, otherChannel),
      ]);
      relay.media.downloadSource = (_) async {
        await held.future;
        return Stream.value([1, 2, 3]);
      };
      final work = session.synchronizeNow();
      await _until(
        () async =>
            (await db.select(db.hermesMessageBindings).get()).isNotEmpty,
      );
      final projected = await db.select(db.hermesMessageBindings).get();
      expect(projected.map((row) => row.eventId), ['event-3']);
      final before = (await repository.loadGatewayRecovery(_id))!;
      expect(before.receiveCursor, 0);
      expect(before.pendingAckCursor, isNull);
      expect(relay.media.acknowledgements, isEmpty);
      held.complete();
      await work;
      await session.waitForIdle();
      expect(
        (await repository.loadGatewayRecovery(_id))!.acknowledgedCursor,
        3,
      );
      expect(await db.select(db.hermesMessageBindings).get(), hasLength(3));
    },
  );

  test(
    'a queued voice note is accepted while another channel downloads',
    () async {
      const hangGuard = Duration(seconds: 15);
      const otherChannel = '43333333-3333-4333-8333-333333333333';
      const version = HermesMediaAssetVersion(
        '22222222-2222-4222-8222-222222222222',
        1,
      );
      final writer = await vault.beginStore(
        const HermesMediaStoreIntent(
          version: version,
          direction: HermesMessageDirection.outbound,
          kind: HermesMediaKind.voice,
          mimeType: 'audio/mp4',
          displayName: 'Synthetic.m4a',
          size: 3,
        ),
      );
      await writer.write(Stream.value([1, 2, 3]));
      await writer.close();
      final conversation = (await repository.findConversationId(
        gatewayId: _id,
        channelId: otherChannel,
      ))!;
      final downloadStarted = Completer<void>();
      final held = Completer<void>();
      final contextRelease = Completer<void>();
      final uploadStarted = relay.media.uploadStarted = Completer<void>();
      final released = Completer<String>();
      AppLogger.instance.installSessionSink((line) {
        if (line.contains('event=sync.hermes_outbox.cancelled ') &&
            line.contains('kind=media outcome=released ') &&
            !released.isCompleted) {
          released.complete(line);
        }
      });
      addTearDown(AppLogger.instance.clearSessionSink);
      relay.events.add(_event(1));
      relay.media.downloadSource = (_) async {
        if (!downloadStarted.isCompleted) downloadStarted.complete();
        await held.future;
        return Stream.value([1, 2, 3]);
      };
      final work = session.synchronizeNow().then<Object?>(
        (_) => null,
        onError: (Object error, StackTrace _) => error,
      );
      var verified = false;
      try {
        await downloadStarted.future.timeout(hangGuard);
        expect(relay.media.activeDownloads, 1);
        relay.media.contextRelease = contextRelease;
        final before = (await repository.loadGatewayRecovery(_id))!;
        final queued = await repository.queueMedia(
          conversationId: conversation,
          asset: version,
        );
        final original = (await repository.loadOutboundMedia(
          queued.localMessageId,
        ))!;
        contextRelease.complete();
        final releaseLog = await Future.any<String?>([
          uploadStarted.future.then((_) => null),
          released.future,
        ]).timeout(hangGuard);
        expect(relay.media.sent, isEmpty);
        expect(
          releaseLog,
          isNull,
          reason: 'Uploads: ${relay.media.uploads.length}',
        );
        final upload = relay.media.uploads.single;
        expect(upload.action, original.mediaActionId);
        expect(upload.intent.clientMessageId, queued.clientMessageId);
        relay.media.release(0);

        await db
            .select(db.hermesOutboxItems)
            .watch()
            .firstWhere((rows) => rows.isEmpty)
            .timeout(hangGuard);
        expect(relay.media.uploads, hasLength(1));
        final send = relay.media.sent.single.json;
        expect(send['type'], 'send_media');
        expect(send['channelId'], otherChannel);
        expect(send['mediaActionId'], original.mediaActionId);
        expect(send['clientMessageId'], queued.clientMessageId);
        final binding = await db.select(db.hermesMessageBindings).getSingle();
        expect(binding.localMessageId, queued.localMessageId);
        expect(binding.relayMessageId, queued.clientMessageId);
        expect(binding.eventId, original.mediaActionId);
        final accepted = (await repository.loadOutboundMedia(
          queued.localMessageId,
        ))!;
        expect(accepted.id, original.id);
        expect(accepted.mediaActionId, original.mediaActionId);
        expect(accepted.relayMediaId, original.mediaActionId);

        final after = (await repository.loadGatewayRecovery(_id))!;
        expect(relay.media.activeDownloads, 1);
        expect(after.receiveCursor, before.receiveCursor);
        expect(after.acknowledgedCursor, before.acknowledgedCursor);
        expect(after.pendingAckCursor, before.pendingAckCursor);
        expect(relay.media.acknowledgements, isEmpty);
        verified = true;
      } finally {
        if (!contextRelease.isCompleted) contextRelease.complete();
        held.complete();
        if (!verified) {
          // Stop retries before joining synchronization on an assertion failure.
          await session
              .dispose(cause: HermesSocketRetireCause.lifecycle)
              .timeout(hangGuard);
        }
        final syncError = await work.timeout(hangGuard);
        if (verified) expect(syncError, isNull);
      }
    },
  );

  void checkHeldUpload(String description, {required bool cancel}) {
    test(description, () async {
      const hangGuard = Duration(seconds: 15);
      final writer = await vault.beginStore(
        const HermesMediaStoreIntent(
          version: mediaVaultFixtureVersion,
          direction: HermesMessageDirection.outbound,
          kind: HermesMediaKind.voice,
          mimeType: 'audio/mp4',
          displayName: 'Synthetic.m4a',
          size: 3,
        ),
      );
      await writer.write(Stream.value([1, 2, 3]));
      await writer.close();
      final conversation = (await repository.findConversationId(
        gatewayId: _id,
        channelId: mediaRelayFixtureChannel(1),
      ))!;
      final downloadEntered = Completer<void>();
      final releaseDownload = Completer<void>();
      final uploadEntered = Completer<void>();
      final releaseUpload = Completer<void>();
      final socketEntered = Completer<void>();
      final releaseSocket = Completer<bool>();
      final uploadStarted = relay.media.uploadStarted = Completer<void>();
      relay.events.add(_event(1));
      relay.revision = 2;
      relay.media.downloadSource = (_) async {
        downloadEntered.complete();
        await releaseDownload.future;
        return Stream.value([1, 2, 3]);
      };
      relay.media.beforeUploadDispatch = () {
        relay.media.beforeUploadDispatch = null;
        uploadEntered.complete();
        return releaseUpload.future;
      };
      relay.beforeOpenRichLive = () async {
        relay.beforeOpenRichLive = null;
        socketEntered.complete();
        if (!await releaseSocket.future) {
          throw StateError('Test stopped before socket opened');
        }
      };
      final work = session.synchronizeNow().then<Object?>(
        (_) => null,
        onError: (Object error, StackTrace _) => error,
      );
      try {
        await downloadEntered.future.timeout(hangGuard);
        final queued = await repository.queueMedia(
          conversationId: conversation,
          asset: mediaVaultFixtureVersion,
        );
        final original = (await repository.loadOutboundMedia(
          queued.localMessageId,
        ))!;
        await uploadEntered.future.timeout(hangGuard);
        final attempting = await db.select(db.hermesOutboxItems).getSingle();
        expect(attempting.state, HermesOutboxState.attempting);
        releaseDownload.complete();
        await socketEntered.future.timeout(hangGuard);
        final recovery = (await repository.loadGatewayRecovery(_id))!;
        expect(recovery.receiveCursor, 1);
        expect(recovery.acknowledgedCursor, 1);

        if (cancel) {
          await repository.cancelMessage(queued.localMessageId);
          final cancelled = await db.select(db.hermesOutboxItems).getSingle();
          expect(cancelled.state, HermesOutboxState.cancelled);
          expect(cancelled.attemptFence, greaterThan(attempting.attemptFence));
        }
        final clientRef = LogRef.uuid(queued.clientMessageId).token;
        final attemptCompleted = Completer<String>();
        AppLogger.instance.installSessionSink((line) {
          if (line.contains('event=sync.hermes_outbox.cancelled ') &&
              line.contains('clientMessageId=$clientRef ') &&
              line.contains('kind=media ') &&
              !attemptCompleted.isCompleted) {
            attemptCompleted.complete(line);
          }
        });
        addTearDown(AppLogger.instance.clearSessionSink);
        releaseUpload.complete();
        expect(
          await attemptCompleted.future.timeout(hangGuard),
          contains(
            cancel
                ? 'reason=stale_fence '
                : 'outcome=released reason=media_upload_readiness_lost ',
          ),
        );
        if (cancel) {
          releaseSocket.complete(true);
          expect(await work.timeout(hangGuard), isNull);
          final cancelled = await db.select(db.hermesOutboxItems).getSingle();
          expect(cancelled.state, HermesOutboxState.cancelled);
          expect(relay.media.uploads, isEmpty);
          expect(relay.media.sent, isEmpty);
          return;
        }
        final settled = await db
            .select(db.hermesOutboxItems)
            .watchSingle()
            .firstWhere((row) => row.state != HermesOutboxState.attempting)
            .timeout(hangGuard);
        expect(settled.id, attempting.id);
        expect(settled.state, HermesOutboxState.queued);
        expect(settled.retryCount, 0);
        expect(settled.reasonCode, isNull);
        expect(settled.firstAttemptAt, isNull);
        expect(settled.lastAttemptAt, isNull);
        expect(settled.nextAttemptAt, isNull);
        final unsent = (await repository.loadOutboundMedia(
          queued.localMessageId,
        ))!;
        expect(unsent.remoteStartedAt, isNull);
        expect(relay.media.uploads, isEmpty);
        expect(relay.media.sent, isEmpty);
        releaseSocket.complete(true);
        await uploadStarted.future.timeout(hangGuard);
        final upload = relay.media.uploads.single;
        expect(upload.action, original.mediaActionId);
        expect(upload.intent.clientMessageId, queued.clientMessageId);
        relay.media.release(0);
        await db
            .select(db.hermesOutboxItems)
            .watch()
            .firstWhere((rows) => rows.isEmpty)
            .timeout(hangGuard);
        expect(relay.media.uploads, hasLength(1));
        final send = relay.media.sent.single.json;
        expect(send['mediaActionId'], original.mediaActionId);
        expect(send['clientMessageId'], queued.clientMessageId);
        final bindings = await db.select(db.hermesMessageBindings).get();
        final accepted = bindings.singleWhere(
          (binding) => binding.localMessageId == queued.localMessageId,
        );
        expect(accepted.relayMessageId, queued.clientMessageId);
        expect(accepted.eventId, original.mediaActionId);
        expect(await work.timeout(hangGuard), isNull);
      } finally {
        if (!releaseDownload.isCompleted) releaseDownload.complete();
        if (!releaseUpload.isCompleted) releaseUpload.complete();
        if (!releaseSocket.isCompleted) releaseSocket.complete(false);
        await session
            .dispose(cause: HermesSocketRetireCause.lifecycle)
            .timeout(hangGuard);
        await work.timeout(hangGuard);
      }
    });
  }

  checkHeldUpload(
    'a first voice upload paused by recovery keeps its attempt budget',
    cancel: false,
  );
  checkHeldUpload(
    'a readiness refusal with a cancelled upload reports the stale fence',
    cancel: true,
  );

  test(
    'a first voice upload refused after remote start reconciles before retry',
    () async {
      const hangGuard = Duration(seconds: 15);
      final controlled = ControlledHermesMediaRepository(repository);
      await restartReceiptSession(sessionRepository: controlled);
      final releaseLogged = Completer<String>();
      AppLogger.instance.installSessionSink((line) {
        if (line.contains('event=sync.hermes_outbox.cancelled ') &&
            line.contains(
              'kind=media outcome=released reason=media_upload_readiness_lost ',
            ) &&
            !releaseLogged.isCompleted) {
          releaseLogged.complete(line);
        }
      });
      addTearDown(AppLogger.instance.clearSessionSink);
      final writer = await vault.beginStore(
        const HermesMediaStoreIntent(
          version: mediaVaultFixtureVersion,
          direction: HermesMessageDirection.outbound,
          kind: HermesMediaKind.voice,
          mimeType: 'audio/mp4',
          displayName: 'Synthetic.m4a',
          size: 3,
        ),
      );
      await writer.write(Stream.value([1, 2, 3]));
      await writer.close();
      final conversation = (await repository.findConversationId(
        gatewayId: _id,
        channelId: mediaRelayFixtureChannel(1),
      ))!;
      final registrationEntered = relay.registrationEntered = Completer<void>();
      final releaseRegistration = relay.registrationRelease = Completer<void>();
      final statusEntered = relay.media.statusEntered = Completer<String>();
      final releaseStatus = relay.media.statusRelease = Completer<void>();
      final uploadStarted = relay.media.uploadStarted = Completer<void>();
      final outbox = db.select(db.hermesOutboxItems);
      controlled.holdRemoteStart = true;
      Future<Object?>? sync;
      try {
        final queued = await repository.queueMedia(
          conversationId: conversation,
          asset: mediaVaultFixtureVersion,
        );
        await controlled.reached.future.timeout(hangGuard);
        final attempting = await outbox.getSingle();
        final started = (await repository.loadOutboundMedia(
          queued.localMessageId,
        ))!;
        expect(attempting.state, HermesOutboxState.attempting);
        expect(started.state, HermesMediaTransferState.attempting);
        expect(started.remoteStartedAt, isNotNull);
        expect(relay.media.statusCalls, 0);
        expect(relay.media.uploads, isEmpty);
        expect(relay.media.sent, isEmpty);

        sync = session.synchronizeNow().then<Object?>(
          (_) => null,
          onError: (Object error, StackTrace _) => error,
        );
        await registrationEntered.future.timeout(hangGuard);
        controlled.release.complete();
        await db
            .select(db.hermesMessageMedia)
            .watchSingle()
            .firstWhere((row) => row.transferFence != started.fence)
            .timeout(hangGuard);
        final refunded = await outbox.getSingle();
        final pending = (await repository.loadOutboundMedia(
          queued.localMessageId,
        ))!;
        expect(relay.media.statusCalls, 0);
        expect(relay.media.uploads, isEmpty);
        expect(relay.media.sent, isEmpty);
        expect(
          (refunded.state, pending.state),
          (HermesOutboxState.queued, HermesMediaTransferState.pending),
        );
        expect(refunded.id, attempting.id);
        expect(refunded.attemptFence, attempting.attemptFence + 1);
        expect(refunded.retryCount, 0);
        expect(refunded.reasonCode, isNull);
        expect(refunded.firstAttemptAt, isNull);
        expect(refunded.lastAttemptAt, isNull);
        expect(refunded.nextAttemptAt, isNull);
        expect(pending.fence, started.fence + 1);
        expect(pending.remoteStartedAt, started.remoteStartedAt);
        expect(pending.id, started.id);
        expect(pending.asset.version, started.asset.version);
        expect(pending.identity, started.identity);
        expect(pending.mediaActionId, started.mediaActionId);
        final clientRef = LogRef.uuid(queued.clientMessageId).token;
        expect(
          await releaseLogged.future.timeout(hangGuard),
          contains('clientMessageId=$clientRef '),
        );

        releaseRegistration.complete();
        expect(
          await statusEntered.future.timeout(hangGuard),
          started.mediaActionId,
        );
        expect(relay.media.statusCalls, 1);
        expect(relay.media.uploads, isEmpty);
        expect(relay.media.sent, isEmpty);
        releaseStatus.complete();
        await uploadStarted.future.timeout(hangGuard);
        final upload = relay.media.uploads.single;
        expect(upload.action, started.mediaActionId);
        expect(upload.intent.clientMessageId, queued.clientMessageId);
        relay.media.release(0);
        await outbox
            .watch()
            .firstWhere((rows) => rows.isEmpty)
            .timeout(hangGuard);
        expect(relay.media.uploads, hasLength(1));
        expect(relay.media.statusCalls, 1);
        final send = relay.media.sent.single.json;
        expect(send['mediaActionId'], started.mediaActionId);
        expect(send['clientMessageId'], queued.clientMessageId);
        final binding = await db.select(db.hermesMessageBindings).getSingle();
        expect(binding.localMessageId, queued.localMessageId);
        expect(binding.relayMessageId, queued.clientMessageId);
        expect(binding.eventId, started.mediaActionId);
        expect(await sync.timeout(hangGuard), isNull);
      } finally {
        if (!controlled.release.isCompleted) controlled.release.complete();
        if (!releaseRegistration.isCompleted) releaseRegistration.complete();
        if (!releaseStatus.isCompleted) releaseStatus.complete();
        await session
            .dispose(cause: HermesSocketRetireCause.lifecycle)
            .timeout(hangGuard);
        await sync?.timeout(hangGuard);
      }
    },
  );

  test(
    'a first voice upload keeps retry accounting after topology invalidation',
    () async {
      const hangGuard = Duration(seconds: 15);
      final controlled = ControlledHermesMediaRepository(repository);
      await restartReceiptSession(sessionRepository: controlled);
      final logs = captureServiceFailureLogs();
      final writer = await vault.beginStore(
        const HermesMediaStoreIntent(
          version: mediaVaultFixtureVersion,
          direction: HermesMessageDirection.outbound,
          kind: HermesMediaKind.voice,
          mimeType: 'audio/mp4',
          displayName: 'Synthetic.m4a',
          size: 3,
        ),
      );
      await writer.write(Stream.value([1, 2, 3]));
      await writer.close();
      final voiceChannel = mediaRelayFixtureChannel(1);
      final textChannel = mediaRelayFixtureChannel(2);
      final voiceConversation = (await repository.findConversationId(
        gatewayId: _id,
        channelId: voiceChannel,
      ))!;
      final textConversation = (await repository.findConversationId(
        gatewayId: _id,
        channelId: textChannel,
      ))!;
      final textEntered = Completer<void>();
      final releaseText = Completer<void>();
      relay.beforeTextDispatch = () {
        textEntered.complete();
        return releaseText.future;
      };
      relay.textErrors.add(
        const HermesRelayTransportException(
          HermesRelayTransportFailure.remoteRejected,
          statusCode: 404,
          requestStage: HermesRelayRequestStage.submit,
        ),
      );
      final registrationEntered = relay.registrationEntered = Completer<void>();
      final releaseRegistration = relay.registrationRelease = Completer<void>();
      controlled.holdRemoteStart = true;
      Future<Object?>? sync;
      try {
        final voice = await repository.queueMedia(
          conversationId: voiceConversation,
          asset: mediaVaultFixtureVersion,
        );
        await controlled.reached.future.timeout(hangGuard);
        final attempting = await db.select(db.hermesOutboxItems).getSingle();
        final started = (await repository.loadOutboundMedia(
          voice.localMessageId,
        ))!;
        expect(started.remoteStartedAt, isNotNull);

        await repository.queueText(
          conversationId: textConversation,
          text: 'Synthetic independent text',
        );
        await textEntered.future.timeout(hangGuard);
        sync = session.synchronizeNow().then<Object?>(
          (_) => null,
          onError: (Object error, StackTrace _) => error,
        );
        await registrationEntered.future.timeout(hangGuard);
        releaseText.complete();
        final channels = db.hermesChannelBindings;
        await (db.select(channels)
              ..where((row) => row.channelId.equals(textChannel)))
            .watchSingle()
            .firstWhere(
              (row) => row.availability == HermesChannelAvailability.missing,
            )
            .timeout(hangGuard);
        final voiceBinding = await (db.select(
          channels,
        )..where((row) => row.channelId.equals(voiceChannel))).getSingle();
        expect(voiceBinding.availability, HermesChannelAvailability.available);

        controlled.release.complete();
        await db
            .select(db.hermesMessageMedia)
            .watchSingle()
            .firstWhere((row) => row.transferFence != started.fence)
            .timeout(hangGuard);
        final settled = await (db.select(
          db.hermesOutboxItems,
        )..where((row) => row.id.equals(attempting.id))).getSingle();
        final media = (await repository.loadOutboundMedia(
          voice.localMessageId,
        ))!;
        expect(
          (settled.state, media.state),
          (HermesOutboxState.backoff, HermesMediaTransferState.outcomeUnknown),
        );
        expect(settled.retryCount, attempting.retryCount);
        expect(settled.firstAttemptAt, attempting.firstAttemptAt);
        expect(settled.lastAttemptAt, attempting.lastAttemptAt);
        expect(media.remoteStartedAt, started.remoteStartedAt);
        expect(media.mediaActionId, started.mediaActionId);
        expect(relay.media.statusCalls, 0);
        expect(relay.media.uploads, isEmpty);
        expect(relay.media.sent, isEmpty);
        final clientRef = LogRef.uuid(voice.clientMessageId).token;
        await _until(
          () => logs.any(
            (line) =>
                line.contains('event=sync.hermes_outbox.degraded ') &&
                line.contains('kind=media outcome=retryable ') &&
                line.contains('clientMessageId=$clientRef '),
          ),
        );
      } finally {
        if (!releaseText.isCompleted) releaseText.complete();
        if (!controlled.release.isCompleted) controlled.release.complete();
        if (!releaseRegistration.isCompleted) releaseRegistration.complete();
        await session
            .dispose(cause: HermesSocketRetireCause.lifecycle)
            .timeout(hangGuard);
        await sync?.timeout(hangGuard);
      }
    },
  );

  test(
    'failed first-page media does not hide an independent later page',
    () async {
      const otherChannel = '43333333-3333-4333-8333-333333333333';
      relay.events.addAll([
        _event(1),
        for (var sequence = 2; sequence <= 50; sequence++)
          _textEvent(sequence, _channel),
        _textEvent(51, otherChannel),
      ]);
      relay.media.downloadSource = (_) async => Stream.value([9]);
      await session.synchronizeNow();
      await session.waitForIdle();
      final bindings = await db.select(db.hermesMessageBindings).get();
      expect(bindings.map((row) => row.eventId), ['event-51']);
      final snapshot = (await repository.loadGatewayRecovery(_id))!;
      expect(snapshot.receiveCursor, 0);
      expect(snapshot.acknowledgedCursor, 0);
      expect(snapshot.pendingAckCursor, isNull);
      expect(relay.media.acknowledgements, isEmpty);
      await session.synchronizeNow();
      expect(
        (await db.select(db.hermesMessageBindings).get()).single.id,
        bindings.single.id,
      );
    },
  );

  test(
    "an answer shown while a file is held ends that chat's typing once",
    () async {
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
      final store = HermesTransientStatusStore(
        now: () => now,
        // The expiry never runs: a stalled host must not clear a hint mid-test.
        timerFactory: (delay, _) => Timer(delay, () {}),
      );
      addTearDown(store.dispose);
      session = HermesRelaySession(
        repository: repository,
        relay: relay,
        mediaVault: vault,
        identityGuard: SyncIdentityGuard(
          identity: identity,
          currentSupabaseUserId: () => currentAccount,
        ),
        acceptedCapabilities: {
          ...hermesRelaySupportedCapabilities,
          HermesRelayProtocolCapability.privateMedia,
        },
        now: () => now,
        transientStatusSink: store,
      );
      await session.start(localDeviceId: _id);
      const otherChannel = '43333333-3333-4333-8333-333333333333';
      final values = <HermesTransientStatus?>[];
      final subscription = store
          .watch(gatewayId: _id, channelId: otherChannel)
          .listen(values.add);
      addTearDown(subscription.cancel);
      Future<void> typing() async {
        relay.live({
          'type': 'live',
          'event': {
            'version': 1,
            'type': 'transient_status',
            'channelId': otherChannel,
            'status': 'typing',
            'expiresAt': now.millisecondsSinceEpoch + 6000,
          },
        });
        await _until(
          () => values.lastOrNull?.kind == HermesTransientStatusKind.typing,
        );
      }

      await typing();
      var corrupt = true;
      relay.events.addAll([
        _event(1),
        {..._textEvent(2, otherChannel), 'direction': 'hermes_to_app'},
      ]);
      relay.media.downloadSource = (_) async =>
          Stream.value(corrupt ? [9] : [1, 2, 3]);
      await session.synchronizeNow();
      await session.waitForIdle();
      final shown = await db.select(db.hermesMessageBindings).get();
      expect(shown.map((row) => row.eventId), ['event-2']);
      expect((await repository.loadGatewayRecovery(_id))!.receiveCursor, 0);
      expect(values.last, equals(null));

      // A retry re-reads the same answer; a newer keep-alive stays on.
      now = now.add(const Duration(seconds: 2));
      await typing();
      final pages = relay.pageCursors.length;
      await session.synchronizeNow();
      await session.waitForIdle();
      expect(relay.pageCursors.length, greaterThan(pages));
      expect(values.last?.kind, HermesTransientStatusKind.typing);

      // Saving the file saves the shown answer again; the row stays on.
      corrupt = false;
      now = now.add(const Duration(seconds: 10));
      await typing();
      await session.synchronizeNow();
      await session.waitForIdle();
      expect(
        (await repository.loadGatewayRecovery(_id))!.acknowledgedCursor,
        2,
      );
      expect(values.last?.kind, HermesTransientStatusKind.typing);
    },
  );

  test(
    'failed media leaves other channel replay and sends available',
    () async {
      const otherChannel = '43333333-3333-4333-8333-333333333333';
      var corrupt = true;
      relay.events.addAll([
        _event(1),
        _textEvent(2, _channel),
        _textEvent(3, otherChannel),
        {..._event(4), 'channelId': otherChannel},
      ]);
      relay.media.downloadSource = (event) async =>
          Stream.value(event == 'event-1' && corrupt ? [9] : [1, 2, 3]);
      await session.synchronizeNow();
      await session.waitForIdle();
      final independent = await db.select(db.hermesMessageBindings).get();
      expect(independent.map((row) => row.eventId).toSet(), {
        'event-3',
        'event-4',
      });
      expect((await repository.loadGatewayRecovery(_id))!.receiveCursor, 0);
      expect(relay.media.acknowledgements, isEmpty);
      final conversation = (await repository.findConversationId(
        gatewayId: _id,
        channelId: otherChannel,
      ))!;
      final queued = await repository.queueText(
        conversationId: conversation,
        text: 'Synthetic outgoing',
      );
      await _until(
        () => relay.textSent.any(
          (action) => action.clientMessageId == queued.clientMessageId,
        ),
      );
      // Replay while the first receipt remains in backoff is idempotent.
      await session.synchronizeNow();
      expect(await db.select(db.hermesMessageBindings).get(), hasLength(3));
      expect(relay.media.acknowledgements, isEmpty);
      corrupt = false;
      now = now.add(const Duration(seconds: 10));
      await session.synchronizeNow();
      await session.waitForIdle();
      expect(
        (await repository.loadGatewayRecovery(_id))!.acknowledgedCursor,
        4,
      );
      final finalBindings = await db.select(db.hermesMessageBindings).get();
      expect(finalBindings, hasLength(5));
      expect(
        finalBindings.where((row) => row.eventId == 'event-3').single.id,
        independent.singleWhere((row) => row.eventId == 'event-3').id,
      );
      expect(
        relay.media.downloads.where((event) => event == 'event-4'),
        hasLength(1),
      );
    },
  );

  test(
    'lost ACK reply replays durable proof without another download or row',
    () async {
      relay.events.add(_event(1));
      relay.media.loseAckReplies = true;
      await session.synchronizeNow();
      final snapshot = (await repository.loadGatewayRecovery(_id))!;
      expect(snapshot.receiveCursor, 1);
      expect(snapshot.acknowledgedCursor, 0);
      expect(snapshot.pendingAckCursor, 1);
      final receipt = (await db.select(db.hermesMessageMedia).get()).single;
      expect(receipt.localDisposition, HermesMediaLocalDisposition.saved);
      expect(receipt.relayDisposition, isNull);
      expect(relay.media.acknowledgements, isNotEmpty);
      relay.media.loseAckReplies = false;
      await session.synchronizeNow();
      expect(
        (await repository.loadGatewayRecovery(_id))!.acknowledgedCursor,
        1,
      );
      expect(relay.media.downloads, hasLength(1));
      expect(relay.media.acknowledgements.length, greaterThanOrEqualTo(2));
      expect(relay.media.acknowledgements[0], relay.media.acknowledgements[1]);
      expect(
        (await db.select(db.hermesMessageMedia).get()).single.id,
        receipt.id,
      );
    },
  );
  test(
    'corrupt first download blocks ACK and retries the same durable receipt',
    () async {
      var bad = true;
      relay.events.addAll([_event(1), _event(2)]);
      relay.media.downloadSource = (event) async =>
          Stream.value(event == 'event-1' && bad ? [9] : [1, 2, 3]);
      await session.synchronizeNow();
      final rows = await db.select(db.hermesMessageMedia).get();
      expect(rows, hasLength(2));
      expect(rows.every((r) => r.localDisposition == null), isTrue);
      expect((await repository.loadGatewayRecovery(_id))!.receiveCursor, 0);
      expect(relay.media.acknowledgements, isEmpty);
      bad = false;
      now = now.add(const Duration(seconds: 10));
      await session.synchronizeNow();
      expect(
        (await repository.loadGatewayRecovery(_id))!.acknowledgedCursor,
        2,
      );
      final retried = await db.select(db.hermesMessageMedia).get();
      expect(retried.map((r) => r.id), rows.map((r) => r.id));
      expect(
        relay.media.downloads.where((event) => event == 'event-1'),
        hasLength(2),
      );
      expect(
        relay.media.downloads.where((event) => event == 'event-2'),
        hasLength(1),
      );
    },
  );

  test('fallback-only fact makes no file receipt or saved claim', () async {
    final event = _event(1);
    final metadata = event['metadata']! as Map<String, Object?>;
    (metadata['recipient']! as Map<String, Object?>)['responsibility'] =
        'fallback_only';
    relay.events.add(event);
    await session.synchronizeNow();
    expect((await repository.loadGatewayRecovery(_id))!.acknowledgedCursor, 1);
    expect(relay.media.downloads, isEmpty);
    expect(relay.media.acknowledgements, isEmpty);
    final link = (await db.select(db.hermesMessageMedia).get()).single;
    expect(link.localDisposition, isNull);
    expect(link.relayDisposition, isNull);
    expect(link.responsibility, HermesMediaResponsibility.fallbackOnly);
    expect(relay.ordinaryAcknowledgements, 1);
  });

  test(
    'account loss keeps the receive lifetime until held transport settles',
    () async {
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      relay.events.add(_event(1));
      relay.media.downloadSource = (event) async {
        await release.future;
        return Stream.value([1, 2, 3]);
      };
      final syncing = session.synchronizeNow().then<void>(
        (_) {},
        onError: (Object error) {
          expect(
            error,
            isA<StateError>().having(
              (error) => error.message,
              'closed session',
              'relay session is not active',
            ),
          );
        },
      );
      await _until(() => relay.media.activeDownloads == 1);
      currentAccount = null;
      var stopped = false;
      final stopping = session
          .dispose(cause: HermesSocketRetireCause.lifecycle)
          .then((_) {
            stopped = true;
          });
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(stopped, isFalse);
      release.complete();
      await syncing;
      await stopping;
      expect((await repository.loadGatewayRecovery(_id))!.receiveCursor, 0);
      expect(relay.media.acknowledgements, isEmpty);
      expect(
        (await db.select(db.hermesMessageMedia).get()).single.localDisposition,
        isNull,
      );
    },
  );

  test(
    'identity loss joins a held native key read before receipt publication or ACK',
    () async {
      final keyEntered = Completer<void>();
      final keyRelease = Completer<void>();
      addTearDown(() {
        if (!keyRelease.isCompleted) keyRelease.complete();
      });
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(secure, (call) async {
            if (call.method != 'read') return null;
            if (!keyEntered.isCompleted) keyEntered.complete();
            await keyRelease.future;
            return '12' * 32;
          });
      relay.events.add(_event(1));
      var subscribed = 0;
      relay.media.downloadSource = (_) async => (() async* {
        subscribed++;
        yield [1, 2, 3];
      })();
      final receiving = session.synchronizeNow();
      final refused = expectLater(
        receiving,
        throwsA(
          anyOf(
            isA<SyncOwnershipException>(),
            isA<StateError>().having(
              (error) => error.message,
              'closed session',
              'relay session is not active',
            ),
          ),
        ),
      );
      await keyEntered.future.timeout(const Duration(seconds: 2));
      expect(relay.media.activeDownloads, 1);
      expect(subscribed, 0);
      currentAccount = null;
      var retired = false;
      final closing = session
          .dispose(cause: HermesSocketRetireCause.lifecycle)
          .then((_) {
            retired = true;
          });
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(retired, isFalse);
      expect(relay.media.activeDownloads, 1);
      expect(relay.media.acknowledgements, isEmpty);
      keyRelease.complete();
      await refused;
      await closing;
      expect(retired, isTrue);
      expect(relay.media.activeDownloads, 0);
      expect(subscribed, 0);
      expect((await repository.loadGatewayRecovery(_id))!.receiveCursor, 0);
      expect(relay.media.acknowledgements, isEmpty);
      expect(
        (await db.select(db.hermesMessageMedia).getSingle()).localDisposition,
        isNull,
      );
      expect(
        (await db.select(db.hermesMediaAssets).get()).where(
          (asset) => asset.state == HermesMediaAssetState.ready,
        ),
        isEmpty,
      );
      final directory = await AppDirectories.getHermesMediaDirectory(
        identity: identity,
      );
      expect(
        await directory
            .list()
            .where((entry) => entry.path.endsWith('.uhm'))
            .toList(),
        isEmpty,
      );
    },
  );

  test(
    'same-generation profile refresh adds no row; a new recipient gets its own verified proof',
    () async {
      relay.events.add(_event(1));
      await session.synchronizeNow();
      final old = (await db.select(db.hermesMessageMedia).get()).single;
      relay.revision = 2;
      await session.synchronizeNow();
      expect(await db.select(db.hermesMessageMedia).get(), hasLength(1));
      const generation = '22222222-2222-4222-8222-222222222222';
      relay.generation = generation;
      relay.revision = 1;
      final metadata = relay.events.single['metadata']! as Map<String, Object?>;
      (metadata['recipient']! as Map<String, Object?>)['deviceGeneration'] =
          generation;
      await session.synchronizeNow();
      final rows = await db.select(db.hermesMessageMedia).get();
      expect(rows, hasLength(2));
      expect(rows.firstWhere((r) => r.id == old.id), old);
      expect(rows.map((r) => r.assetId).toSet(), hasLength(1));
      expect(rows.map((r) => r.appDeviceGeneration).toSet(), {_id, generation});
      expect(
        rows.every(
          (r) => r.relayDisposition == HermesMediaRelayDisposition.saved,
        ),
        isTrue,
      );
      expect(await db.select(db.hermesMessageBindings).get(), hasLength(1));
      expect(relay.media.downloads, hasLength(1));
    },
  );
  test(
    'disk reopen repairs lost ACK from the same encrypted file and receipt',
    () async {
      relay.events.add(_event(1));
      relay.media.loseAckReplies = true;
      await session.synchronizeNow();
      final before = (await db.select(db.hermesMessageMedia).get()).single;
      expect(before.localDisposition, HermesMediaLocalDisposition.saved);
      expect(before.relayDisposition, isNull);
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
      await vault.quiesce();
      await db.close();
      await HermesMediaVault.releaseClosedPartition(identity);
      db = AppDatabase.forTesting(
        NativeDatabase(File('${root.path}/database.sqlite')),
        localDataIdentity: identity,
      );
      repository = DriftHermesMessengerRepository(db, now: () => now);
      vault = repository.createMediaVault(
        identity: identity,
        admission: LocalDataWorkAdmissionBarrier(identity),
        exports: LocalDataExportOperationBarrier(),
        isCurrent: () => true,
      );
      relay = MediaRelayFixture();
      session = HermesRelaySession(
        repository: repository,
        relay: relay,
        mediaVault: vault,
        identityGuard: SyncIdentityGuard(
          identity: identity,
          currentSupabaseUserId: () => currentAccount,
        ),
        acceptedCapabilities: {
          ...hermesRelaySupportedCapabilities,
          HermesRelayProtocolCapability.privateMedia,
        },
      );
      await session.start(localDeviceId: _id);
      await session.waitForIdle();
      final after = (await db.select(db.hermesMessageMedia).get()).single;
      expect(after.id, before.id);
      expect(after.assetId, before.assetId);
      expect(after.assetGeneration, before.assetGeneration);
      expect(after.transferFence, before.transferFence);
      expect(after.relayDisposition, HermesMediaRelayDisposition.saved);
      expect(
        (await repository.loadGatewayRecovery(_id))!.acknowledgedCursor,
        1,
      );
      expect(relay.media.downloads, isEmpty);
      expect(relay.media.acknowledgements, hasLength(1));
      final lease = await vault.openVerifiedRead(
        HermesMediaAssetVersion(after.assetId, after.assetGeneration),
      );
      expect(await lease.plaintext.expand((chunk) => chunk).toList(), [
        1,
        2,
        3,
      ]);
      await lease.close();
    },
  );
  for (final corrupt in [false, true]) {
    test(
      'new receipt replaces unusable shared bytes without changing old proof, corrupt=$corrupt',
      () async {
        relay.events.add(_event(1));
        await session.synchronizeNow();
        final old = (await db.select(db.hermesMessageMedia).get()).single;
        final directory = await AppDirectories.getHermesMediaDirectory(
          identity: identity,
        );
        final file = File('${directory.path}/${old.assetId}.uhm');
        if (corrupt) {
          await file.writeAsBytes([9], flush: true);
        } else {
          await file.delete();
        }
        const generation = '22222222-2222-4222-8222-222222222222';
        relay.generation = generation;
        final metadata =
            relay.events.single['metadata']! as Map<String, Object?>;
        (metadata['recipient']! as Map<String, Object?>)['deviceGeneration'] =
            generation;
        await session.synchronizeNow();
        final rows = await db.select(db.hermesMessageMedia).get();
        expect(rows, hasLength(2));
        expect(rows.firstWhere((r) => r.id == old.id), old);
        final current = rows.singleWhere((r) => r.id != old.id);
        expect(current.assetId, isNot(old.assetId));
        expect(current.transferFence, greaterThan(1));
        expect(current.relayDisposition, HermesMediaRelayDisposition.saved);
        expect(
          (await repository.readMediaAsset(
            HermesMediaAssetVersion(old.assetId, old.assetGeneration),
          ))!.state,
          HermesMediaAssetState.unavailable,
        );
        expect(await db.select(db.hermesMessageBindings).get(), hasLength(1));
        expect(relay.media.downloads, hasLength(2));
        final lease = await vault.openVerifiedRead(
          HermesMediaAssetVersion(current.assetId, current.assetGeneration),
        );
        expect(await lease.plaintext.expand((chunk) => chunk).toList(), [
          1,
          2,
          3,
        ]);
        await lease.close();
      },
    );
  }
  for (final mode in ['held', 'after', 'cancel', 'lost']) {
    test('sender echo owns a receipt while send response is $mode', () async {
      const version = HermesMediaAssetVersion(
        '22222222-2222-4222-8222-222222222222',
        1,
      );
      final writer = await vault.beginStore(
        const HermesMediaStoreIntent(
          version: version,
          direction: HermesMessageDirection.outbound,
          kind: HermesMediaKind.document,
          mimeType: 'text/plain',
          displayName: 'Synthetic.txt',
          size: 3,
        ),
      );
      await writer.write(Stream.value([1, 2, 3]));
      await writer.close();
      final sentRelease = Completer<void>();
      final cancelledRelease = Completer<void>();
      relay.media.sendRelease = sentRelease;
      relay.media.cancelRelease = cancelledRelease;
      relay.media.loseFirstSendReply = mode == 'lost';
      addTearDown(() {
        if (!sentRelease.isCompleted) sentRelease.complete();
        if (!cancelledRelease.isCompleted) cancelledRelease.complete();
      });
      final conversation = (await repository.findConversationId(
        gatewayId: _id,
        channelId: _channel,
      ))!;
      final queued = await repository.queueMedia(
        conversationId: conversation,
        asset: version,
      );
      await _until(() => relay.media.uploads.length == 1);
      relay.media.release(0);
      await _until(() => relay.media.sent.length == 1);
      final upload = (await db.select(db.hermesMessageMedia).get()).single;
      if (mode == 'cancel') {
        await repository.cancelMessage(queued.localMessageId);
        await _until(() => relay.media.cancellations == 1);
      }
      final event = _event(1)
        ..['messageId'] = queued.clientMessageId
        ..['eventId'] = upload.relayMediaId;
      final metadata = event['metadata']! as Map<String, Object?>;
      (metadata['media']! as Map<String, Object?>)['mediaId'] =
          upload.relayMediaId;
      relay.events.add(event);
      await session.synchronizeNow();
      final rows = await db.select(db.hermesMessageMedia).get();
      expect(rows, hasLength(2));
      final receipt = rows.singleWhere(
        (r) => r.role == HermesMediaLinkRole.receipt,
      );
      final retained = rows.singleWhere(
        (r) => r.role == HermesMediaLinkRole.upload,
      );
      expect(retained.id, upload.id);
      expect(retained.mediaActionId, upload.mediaActionId);
      expect(retained.appDeviceGeneration, upload.appDeviceGeneration);
      expect(retained.relayAccountGeneration, upload.relayAccountGeneration);
      expect(retained.relayGatewayGeneration, upload.relayGatewayGeneration);
      expect(retained.assetId, receipt.assetId);
      expect(retained.localDisposition, isNull);
      expect(receipt.relayDisposition, HermesMediaRelayDisposition.saved);
      if (mode == 'cancel') {
        expect(retained.cancelState, HermesMediaCancelState.rejectedCommitted);
      }
      expect(relay.media.downloads, isEmpty);
      expect(await db.select(db.hermesMessageBindings).get(), hasLength(1));
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
      cancelledRelease.complete();
      sentRelease.complete();
      await session.waitForIdle();
      expect(relay.media.uploads, hasLength(1));
      expect(relay.media.sent, hasLength(1));
      expect(await db.select(db.hermesMessageMedia).get(), hasLength(2));
    });
  }
  test(
    'caption and reaction events reuse one file while keeping separate receipts',
    () async {
      final original = _event(1);
      relay.events.add(original);
      await session.synchronizeNow();
      final first = (await db.select(db.hermesMessageMedia).get()).single;
      final originalMetadata = original['metadata']! as Map<String, Object?>;
      for (var n = 2; n <= 3; n++) {
        final edit = _event(n)
          ..['type'] = 'message_edited'
          ..['messageId'] = 'message-1'
          ..['content'] = 'Updated caption';
        final metadata = edit['metadata']! as Map<String, Object?>;
        metadata['media'] = originalMetadata['media'];
        metadata['reactions'] = n == 2
            ? [
                {'actor': 'hermes', 'emoji': '✅'},
              ]
            : <Object>[];
        relay.events.add(edit);
        await session.synchronizeNow();
      }
      final rows = await db.select(db.hermesMessageMedia).get();
      expect(rows, hasLength(3));
      expect(rows.firstWhere((r) => r.id == first.id), first);
      expect(rows.map((r) => r.assetId).toSet(), hasLength(1));
      expect(relay.media.downloads, hasLength(1));
      expect(await db.select(db.hermesMessageBindings).get(), hasLength(1));
      expect(
        (await db.select(db.messages).get()).single.content,
        'Updated caption',
      );
      expect(
        (await repository.loadGatewayRecovery(_id))!.acknowledgedCursor,
        3,
      );
    },
  );
  test(
    'only explicit decline records failure, after the held receive settles',
    () async {
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      relay.events.add(_event(1));
      relay.media.downloadSource = (event) async {
        await release.future;
        return Stream.value([1, 2, 3]);
      };
      final pulling = session.synchronizeNow();
      await _until(() => relay.media.activeDownloads == 1);
      final receipt = (await db.select(db.hermesMessageMedia).get()).single;
      final declining = session.declineMediaReceipt(
        gatewayId: _id,
        receiptId: receipt.id,
        transferFence: receipt.transferFence,
      );
      await _until(
        () async =>
            (await db.select(db.hermesMessageMedia).get())
                .single
                .transferReasonCode ==
            HermesMediaReasonCode.userDeclined,
      );
      expect((await repository.loadGatewayRecovery(_id))!.receiveCursor, 0);
      expect(
        (await db.select(db.hermesMessageMedia).get()).single.localDisposition,
        isNull,
      );
      expect(relay.media.acknowledgements, isEmpty);
      release.complete();
      await pulling;
      expect(await declining, isTrue);
      await session.synchronizeNow();
      final finished = (await db.select(db.hermesMessageMedia).get()).single;
      expect(finished.id, receipt.id);
      expect(finished.localDisposition, HermesMediaLocalDisposition.failed);
      expect(finished.localDispositionReason, 'user_declined');
      expect(finished.relayDisposition, HermesMediaRelayDisposition.failed);
      expect(
        (await repository.loadGatewayRecovery(_id))!.acknowledgedCursor,
        1,
      );
      expect(relay.media.downloads, hasLength(1));
      expect(relay.media.acknowledgements.last.single, {
        'eventId': 'event-1',
        'mediaId': '32222222-2222-4222-8222-222222222222',
        'disposition': 'failed',
        'reason': 'user_declined',
      });
    },
  );
  test('receipt rebind waits for the old file hold to be released', () async {
    relay.events.add(_event(1));
    await session.synchronizeNow();
    final old = (await db.select(db.hermesMessageMedia).get()).single;
    final lease = await vault.openVerifiedRead(
      HermesMediaAssetVersion(old.assetId, old.assetGeneration),
    );
    addTearDown(lease.close);
    expect(await lease.plaintext.expand((chunk) => chunk).toList(), [1, 2, 3]);
    final directory = await AppDirectories.getHermesMediaDirectory(
      identity: identity,
    );
    await File('${directory.path}/${old.assetId}.uhm').delete();
    const generation = '22222222-2222-4222-8222-222222222222';
    relay.generation = generation;
    final metadata = relay.events.single['metadata']! as Map<String, Object?>;
    (metadata['recipient']! as Map<String, Object?>)['deviceGeneration'] =
        generation;
    await session.synchronizeNow();
    final waiting = (await db.select(db.hermesMessageMedia).get()).singleWhere(
      (r) => r.id != old.id,
    );
    expect(waiting.assetId, old.assetId);
    expect(waiting.localDisposition, isNull);
    expect((await repository.loadGatewayRecovery(_id))!.receiveCursor, 0);
    expect(relay.media.downloads, hasLength(1));
    await lease.close();
    now = now.add(const Duration(seconds: 10));
    await session.synchronizeNow();
    final finished = (await db.select(db.hermesMessageMedia).get()).singleWhere(
      (r) => r.id == waiting.id,
    );
    expect(finished.assetId, isNot(old.assetId));
    expect(finished.relayDisposition, HermesMediaRelayDisposition.saved);
    expect(relay.media.downloads, hasLength(2));
  });

  test(
    'restore quarantines the old ACK; only a new actual recipient may reuse its bytes',
    () async {
      relay.events.add(_event(1));
      relay.media.loseAckReplies = true;
      await session.synchronizeNow();
      final old = (await db.select(db.hermesMessageMedia).get()).single;
      await repository.quarantineRestoredCandidate();
      relay.media.loseAckReplies = false;
      final requests = relay.media.acknowledgements.length;
      await session.synchronizeNow().then<void>(
        (_) {},
        onError: (Object error) {
          expect(
            error,
            isA<HermesMessengerException>().having(
              (error) => error.reason,
              'quarantine',
              HermesMessengerFailure.recoveryBlocked,
            ),
          );
        },
      );
      expect(relay.media.acknowledgements, hasLength(requests));
      expect(
        (await repository.loadGatewayRecovery(_id))!.acknowledgedCursor,
        0,
      );
      const generation = '22222222-2222-4222-8222-222222222222';
      relay.generation = generation;
      final metadata = relay.events.single['metadata']! as Map<String, Object?>;
      (metadata['recipient']! as Map<String, Object?>)['deviceGeneration'] =
          generation;
      await session.synchronizeNow();
      final rows = await db.select(db.hermesMessageMedia).get();
      expect(rows, hasLength(2));
      final historical = rows.singleWhere((r) => r.id == old.id);
      final current = rows.singleWhere((r) => r.id != old.id);
      expect(historical.restoreQuarantined, isTrue);
      expect(historical.relayDisposition, isNull);
      expect(current.restoreQuarantined, isFalse);
      expect(current.assetId, historical.assetId);
      expect(current.relayDisposition, HermesMediaRelayDisposition.saved);
      expect(relay.media.downloads, hasLength(1));
    },
  );
}

final class _ReceiptCommitObserver extends QueryInterceptor {
  void Function()? onCommit;
  bool _updated = false;

  @override
  Future<int> runUpdate(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    if (onCommit != null && statement.contains('"hermes_message_media"')) {
      _updated = true;
    }
    return executor.runUpdate(statement, args);
  }

  @override
  Future<void> commitTransaction(TransactionExecutor inner) async {
    await inner.send();
    if (_updated) {
      _updated = false;
      final notify = onCommit;
      onCommit = null;
      notify?.call();
    }
  }
}

final class _RecipientHttpRelay
    implements
        HermesRelayTransport,
        HermesRelayVersionedTransport,
        HermesRelayRichTransport,
        HermesRelayMediaTransportOwner {
  _RecipientHttpRelay(this.topology, this.media);
  final MediaRelayFixture topology;
  @override
  final HermesRelayMediaTransport media;
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected recipient relay call');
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
}

final class _RecipientRawAdapter implements HttpClientAdapter {
  _RecipientRawAdapter(this.response);
  final ResponseBody Function(RequestOptions) response;
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => response(options);
  @override
  void close({bool force = false}) {}
}

final class _RecipientRawAuth implements HermesRelayAuthSession {
  _RecipientRawAuth(this.verify);
  final void Function() verify;
  @override
  String? currentAccessToken() => 'synthetic-recipient-token';
  @override
  Future<bool> ensureValidToken() async => true;
  @override
  void verifyIdentity() => verify();
}

final class _DebtTimer implements Timer {
  _DebtTimer(this.delay, this.callback);
  final Duration delay;
  void Function()? callback;
  @override
  bool get isActive => callback != null;
  @override
  int get tick => 0;
  @override
  void cancel() => callback = null;
  void fire() {
    final action = callback;
    callback = null;
    action?.call();
  }
}

Future<T> _withDebtTimers<T>(
  List<_DebtTimer> timers,
  Future<T> Function() action,
) => runZoned(
  action,
  zoneSpecification: ZoneSpecification(
    createTimer: (self, parent, zone, delay, callback) {
      if ({
            for (var shift = 0; shift < 10; shift++) 11 << shift,
          }.contains(delay.inMilliseconds) &&
          delay.inMicroseconds % 1000 == 0) {
        final timer = _DebtTimer(delay, () => zone.run(callback));
        timers.add(timer);
        return timer;
      }
      return parent.createTimer(zone, delay, callback);
    },
  ),
);
