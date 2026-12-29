// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/material.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_delivery_status.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/services/hermes/hermes_relay_media.dart';
import 'package:unboundchat/services/hermes/hermes_relay_protocol.dart';
import 'package:unboundchat/services/hermes/hermes_relay_session.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

import '../../../helpers/hermes_media_relay_fixture.dart'
    show MediaRelayFixture;
import '../../../helpers/test_database.dart';

const _id = '11111111-1111-4111-8111-111111111111';
const _version = HermesMediaAssetVersion(
  '22222222-2222-4222-8222-222222222222',
  1,
);
final _hash = sha256.convert([1, 2, 3]).toString();
void main() {
  late AppDatabase db;
  late DriftHermesMessengerRepository repository;
  late MediaRelayFixture relay;
  late HermesRelaySession session;
  setUp(() async {
    db = createTestDatabase();
    repository = DriftHermesMessengerRepository(db);
    relay = MediaRelayFixture();
    session = HermesRelaySession(
      repository: repository,
      relay: relay,
      mediaVault: _Vault(),
      acceptedCapabilities: {
        ...hermesRelaySupportedCapabilities,
        HermesRelayProtocolCapability.privateMedia,
      },
      identityGuard: SyncIdentityGuard(
        identity: LocalDataIdentity.authenticated('synthetic'),
        currentSupabaseUserId: () => 'synthetic',
      ),
    );
    await session.start(localDeviceId: _id);
  });
  tearDown(() async {
    final heldSend = relay.media.sendRelease;
    if (heldSend != null && !heldSend.isCompleted) heldSend.complete();
    await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    await db.close();
  });

  Future<HermesQueuedText> queue(HermesMediaKind kind) async {
    await db
        .into(db.hermesMediaAssets)
        .insert(
          HermesMediaAssetsCompanion.insert(
            assetId: _version.assetId,
            generation: 1,
            direction: HermesMessageDirection.outbound,
            kind: kind,
            mimeType: kind == HermesMediaKind.voice
                ? 'audio/mp4'
                : 'image/jpeg',
            displayName: kind == HermesMediaKind.voice
                ? 'voice.m4a'
                : 'photo.jpg',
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
    final conversation = (await repository.findConversationId(
      gatewayId: _id,
      channelId: '33333333-3333-4333-8333-333333333333',
    ))!;
    return repository.queueMedia(
      conversationId: conversation,
      asset: _version,
      caption: 'Synthetic',
    );
  }

  for (final gone in [404, 410]) {
    test('a $gone DELETE settles cancel debt as already gone', () async {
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
      relay.media.cancelFailure = HermesRelayMediaHttpFailure(gone);
      final queued = await queue(HermesMediaKind.image);
      await _until(() => relay.media.uploads.length == 1);
      await repository.cancelMessage(queued.localMessageId);
      relay.media.release(0);
      await _until(() => relay.media.cancellations == 1);
      await session.waitForIdle();
      expect(
        (await repository.loadOutboundMedia(
          queued.localMessageId,
        ))!.cancelState,
        HermesMediaCancelState.cancelled,
      );
      expect(relay.media.sent, isEmpty);
      expect(relay.media.statusCalls, 0);
      expect(warnings, isEmpty);
      expect(observed, hasLength(1));
      expect(observed.single?['statusCode'], '$gone');
      expect(relay.media.cancellations, 1);
    });
  }

  for (final phase in ['delete', 'status']) {
    test(
      'a 422 during $phase keeps unknown cancellation and backs off',
      () async {
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
        final timers = _ManualTimers();
        session = HermesRelaySession(
          repository: repository,
          relay: relay,
          mediaVault: _Vault(),
          acceptedCapabilities: {
            ...hermesRelaySupportedCapabilities,
            HermesRelayProtocolCapability.privateMedia,
          },
          identityGuard: SyncIdentityGuard(
            identity: LocalDataIdentity.authenticated('synthetic'),
            currentSupabaseUserId: () => 'synthetic',
          ),
          timerFactory: timers.call,
        );
        await session.start(localDeviceId: _id);
        relay.media.cancelFailure = HermesRelayMediaHttpFailure(
          phase == 'delete' ? 422 : 409,
        );
        if (phase == 'status') {
          relay.media.statusFailure = const HermesRelayMediaHttpFailure(422);
        }
        final queued = await queue(HermesMediaKind.image);
        await _until(() => relay.media.uploads.length == 1);
        await repository.cancelMessage(queued.localMessageId);
        relay.media.release(0);
        await session.waitForIdle();
        timers.active.single.fire();
        await session.waitForIdle();
        expect(relay.media.cancellations, 1);
        expect(relay.media.statusCalls, 1);
        expect(
          (await repository.loadOutboundMedia(
            queued.localMessageId,
          ))!.cancelState,
          HermesMediaCancelState.outcomeUnknown,
        );
        expect(timers.active, hasLength(1));
        expect(timers.active.single.delay, const Duration(seconds: 1));
      },
    );
  }

  for (final kind in [HermesMediaKind.image, HermesMediaKind.voice]) {
    for (final code in [204, 404, 410, 422]) {
      test(
        '$kind cancel $code retries the same message once with a fresh action',
        () async {
          if (code != 204) {
            relay.media.cancelFailure = HermesRelayMediaHttpFailure(code);
          }
          final queued = await queue(kind);
          await _until(() => relay.media.uploads.length == 1);
          final first = (await repository.loadOutboundMedia(
            queued.localMessageId,
          ))!;
          await repository.cancelMessage(queued.localMessageId);
          relay.media.release(0);
          await _until(() => relay.media.cancellations == 1);
          await session.waitForIdle();
          // The 422 case recreates rows already settled by 161/162. A refusal
          // never proves absence, so Retry must fence the old action again.
          if (code == 422) {
            await (db.update(
              db.hermesMessageMedia,
            )..where((r) => r.id.equals(first.id))).write(
              const HermesMessageMediaCompanion(
                cancelState: Value(HermesMediaCancelState.cancelled),
              ),
            );
          }
          relay.media.cancelFailure = null;
          await repository.retryMessage(queued.localMessageId);
          await _until(() => relay.media.uploads.length == 2);
          final fresh = (await repository.loadOutboundMedia(
            queued.localMessageId,
          ))!;
          expect(fresh.mediaActionId, isNot(first.mediaActionId));
          expect(fresh.asset.version, first.asset.version);
          expect(fresh.fence, greaterThan(first.fence));
          expect(
            relay.media.uploads.last.intent.clientMessageId,
            queued.clientMessageId,
          );
          relay.media.release(1);
          await session.waitForIdle();
          expect(relay.media.sent, hasLength(1));
          expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
          expect(
            (await db.select(db.messages).getSingle()).status,
            MessageStatus.sent,
          );
        },
      );
    }
  }

  test(
    'a committed action wins cancellation without a second upload',
    () async {
      relay.media.sendRelease = Completer<void>();
      final queued = await queue(HermesMediaKind.voice);
      await _until(() => relay.media.uploads.length == 1);
      relay.media.release(0);
      await _until(() => relay.media.sent.length == 1);
      await repository.cancelMessage(queued.localMessageId);
      await _until(() => relay.media.statusCalls == 1);
      relay.media.sendRelease!.complete();
      await session.waitForIdle();
      expect(relay.media.uploads, hasLength(1));
      expect(relay.media.sent, hasLength(1));
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
      expect(
        (await db.select(db.messages).getSingle()).status,
        MessageStatus.sent,
      );
    },
  );

  test('a 422 cancel checks exact committed status', () async {
    relay.media.cancelFailure = const HermesRelayMediaHttpFailure(422);
    relay.media.sendRelease = Completer<void>();
    final queued = await queue(HermesMediaKind.image);
    await _until(() => relay.media.uploads.length == 1);
    relay.media.release(0);
    await _until(() => relay.media.sent.length == 1);
    await repository.cancelMessage(queued.localMessageId);
    await _until(() => relay.media.statusCalls == 1);
    relay.media.sendRelease!.complete();
    await session.waitForIdle();
    expect(relay.media.uploads, hasLength(1));
    expect(relay.media.sent, hasLength(1));
    expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
  });

  testWidgets('unknown media cancel shows Send again instead of a dead Retry', (
    tester,
  ) async {
    late HermesMessageDelivery delivery;
    await tester.runAsync(() async {
      relay.media.cancelFailure = const HermesRelayMediaHttpFailure(503);
      final queued = await queue(HermesMediaKind.image);
      await _until(() => relay.media.uploads.length == 1);
      await repository.cancelMessage(queued.localMessageId);
      relay.media.release(0);
      await _until(() => relay.media.cancellations == 1);
      await session.waitForIdle();
      final conversation =
          (await db.select(db.messages).getSingle()).conversationId;
      delivery =
          (await repository.watchConversationDelivery(conversation).first)
              .messages[queued.localMessageId]!;
    });
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: HermesDeliveryStatus(
            delivery: delivery,
            onRetry: (_) {},
            onSendAgain: (_) {},
          ),
        ),
      ),
    );
    expect(
      find.byKey(ValueKey('hermes-retry-${delivery.localMessageId}')),
      findsNothing,
    );
    expect(
      find.byKey(ValueKey('hermes-send-again-${delivery.localMessageId}')),
      findsOneWidget,
    );
  });

  test('legacy cancelled row recovers an old commit on Retry', () async {
    relay.media.cancelFailure = const HermesRelayMediaHttpFailure(422);
    final queued = await queue(HermesMediaKind.voice);
    await _until(() => relay.media.uploads.length == 1);
    await repository.cancelMessage(queued.localMessageId);
    relay.media.release(0);
    await _until(() => relay.media.cancellations == 1);
    await session.waitForIdle();
    final old = (await repository.loadOutboundMedia(queued.localMessageId))!;
    await (db.update(
      db.hermesMessageMedia,
    )..where((r) => r.id.equals(old.id))).write(
      const HermesMessageMediaCompanion(
        cancelState: Value(HermesMediaCancelState.cancelled),
      ),
    );
    relay.media.sent.add(
      HermesRelayMediaSendIntent.fromJson({
        'type': 'send_media',
        'channelId': '33333333-3333-4333-8333-333333333333',
        'clientMessageId': queued.clientMessageId,
        'mediaActionId': old.mediaActionId,
        'mediaId': old.mediaActionId,
        'mediaKind': 'voice',
        'caption': 'Synthetic',
      }),
    );
    relay.media.cancelFailure = null;
    await repository.retryMessage(queued.localMessageId);
    await _until(
      () async => (await db.select(db.hermesOutboxItems).get()).isEmpty,
    );
    await session.waitForIdle();
    expect(relay.media.uploads, hasLength(1));
    expect(relay.media.sent, hasLength(1));
    expect(
      (await db.select(db.messages).getSingle()).status,
      MessageStatus.sent,
    );
  });

  test('an unknown old cancellation stays needsReview after Retry', () async {
    final queued = await queue(HermesMediaKind.image);
    await _until(() => relay.media.uploads.length == 1);
    await repository.cancelMessage(queued.localMessageId);
    relay.media.release(0);
    await _until(() => relay.media.cancellations == 1);
    await session.waitForIdle();
    final first = (await repository.loadOutboundMedia(queued.localMessageId))!;
    relay.media.cancelFailure = const HermesRelayMediaHttpFailure(422);
    relay.media.statusFailure = const HermesRelayMediaHttpFailure(503);
    await repository.retryMessage(queued.localMessageId);
    await _until(() => relay.media.cancellations == 2);
    await session.waitForIdle();
    final item = await db.select(db.hermesOutboxItems).getSingle();
    expect(item.state, HermesOutboxState.needsReview);
    final transfer = (await repository.loadOutboundMedia(
      queued.localMessageId,
    ))!;
    expect(transfer.mediaActionId, first.mediaActionId);
    expect(transfer.cancelState, HermesMediaCancelState.outcomeUnknown);
    expect(relay.media.uploads, hasLength(1));
    expect(relay.media.sent, isEmpty);
    final conversation =
        (await db.select(db.messages).getSingle()).conversationId;
    final delivery =
        (await repository.watchConversationDelivery(conversation).first)
            .messages[queued.localMessageId]!;
    expect(delivery.canRetry, isFalse);
    expect(delivery.status, HermesMessageDeliveryStatus.needsReview);
  });
}

Future<void> _until(FutureOr<bool> Function() condition) async {
  for (var n = 0; n < 500; n++) {
    if (await condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  fail('Media cancel/retry did not reach expected state');
}

final class _Vault implements HermesMediaVaultPort {
  int open = 0;
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected vault call: ${invocation.memberName}');
  @override
  Future<HermesMediaReadLease> openVerifiedRead(
    HermesMediaAssetVersion version,
  ) async {
    open++;
    return _Lease(this);
  }
}

final class _Lease implements HermesMediaReadLease {
  _Lease(this.vault);
  final _Vault vault;
  bool closed = false;
  @override
  HermesMediaAssetVersion get version => _version;
  @override
  int get size => 3;
  @override
  String get sha256 => _hash;
  @override
  Stream<List<int>> get plaintext => Stream.fromIterable([
    [1],
    [2, 3],
  ]);
  @override
  void requestCancel() {}
  @override
  Future<void> get settled async {}
  @override
  Future<void> close() async {
    if (!closed) {
      closed = true;
      vault.open--;
    }
  }
}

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
