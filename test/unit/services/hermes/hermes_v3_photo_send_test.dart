// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/services/hermes/hermes_relay_client.dart';
import 'package:unboundchat/services/hermes/hermes_relay_protocol.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/services/hermes/hermes_relay_session.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';

import '../../../helpers/hermes_conversation_transport_fixture.dart'
    show
        ConversationAdapter,
        ConversationAuth,
        ConversationSockets,
        conversation,
        device;
import '../../../helpers/test_database.dart';

final photoHash = sha256.convert([1, 2, 3]).toString();
const photo = HermesMediaAssetVersion(
  'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
  1,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final (hold, scenario) in [
    ('/media-context', 'stable'),
    ('/media-context', 'advisory'),
    ('/media', 'advisory'),
    ('/media-context', 'offline'),
    ('/media', 'account loss'),
    ('/actions', 'account loss'),
  ]) {
    test('v3 voice send with $hold held during $scenario', () async {
      final fixture = await _VoiceSendFixture.start(hold);
      final owner = fixture.owner;
      final container = fixture.container;
      final socket = fixture.sockets.connections.single;
      final registrations = fixture.requests('/devices').length;
      final queued = await fixture.repository.queueMedia(
        conversationId: fixture.localId,
        asset: _voice,
      );
      await fixture.http.entered.future.timeout(_testDeadline);
      final outbox = await fixture.db
          .select(fixture.db.hermesOutboxItems)
          .getSingle();
      final transfer = await fixture.db
          .select(fixture.db.hermesMessageMedia)
          .getSingle();
      final actionId = transfer.mediaActionId!;
      if (hold == '/media') {
        expect(fixture.http.delegate.uploadedActionId, actionId);
      }

      switch (scenario) {
        case 'advisory':
          // The monitor's fake-time tests cover expiry. Inject its observations
          // here while the same provider-owned request is still in flight.
          for (final status in [NetworkStatus.unknown, NetworkStatus.online]) {
            await fixture.observe(status);
            expect(owner.isActive, isTrue, reason: '$status retired the owner');
            expect(
              container.read(hermesRelaySessionProvider).asData?.value,
              same(owner),
            );
            expect(fixture.sockets.connections, [same(socket)]);
            expect(fixture.retirements, isEmpty);
            expect(fixture.requests('/devices'), hasLength(registrations));
            expect(fixture.requests('/actions'), isEmpty);
            final current = await fixture.db
                .select(fixture.db.hermesOutboxItems)
                .getSingle();
            expect(
              (current.id, current.attemptFence),
              (outbox.id, outbox.attemptFence),
            );
            final currentTransfer = await fixture.db
                .select(fixture.db.hermesMessageMedia)
                .getSingle();
            expect(
              (
                currentTransfer.id,
                currentTransfer.mediaActionId,
                currentTransfer.transferFence,
              ),
              (transfer.id, actionId, transfer.transferFence),
            );
          }
        case 'offline':
          await fixture.observe(NetworkStatus.offline);
          expect(owner.isActive, isFalse);
          fixture.http.release.complete();
          expect(
            await container
                .read(hermesRelaySessionProvider.future)
                .timeout(_testDeadline),
            isNull,
          );
          expect(fixture.retirements, [contains('cause=network_change')]);
          expect(fixture.sockets.connections, [same(socket)]);
          expect(fixture.requests('/actions'), isEmpty);
          await fixture.observe(NetworkStatus.online);
          final replacement = await container
              .read(hermesRelaySessionProvider.future)
              .timeout(_testDeadline);
          expect(replacement, isNot(same(owner)));
          expect(replacement?.isActive, isTrue);
          expect(fixture.sockets.connections, hasLength(2));
        case 'account loss':
          final guestDb = fixture.signOut();
          await container.pump();
          expect(owner.isActive, isFalse);
          fixture.http.release.complete();
          expect(
            await container
                .read(hermesRelaySessionProvider.future)
                .timeout(_testDeadline),
            isNull,
          );
          await owner
              .dispose(cause: HermesSocketRetireCause.lifecycle)
              .timeout(_testDeadline);
          expect(fixture.retirements, [contains('cause=lifecycle')]);
          final submissions = fixture.requests('/actions');
          if (hold == '/actions') {
            expect(
              submissions.single.data,
              containsPair('clientMessageId', queued.clientMessageId),
            );
            expect(
              submissions.single.data,
              containsPair('mediaActionId', actionId),
            );
          } else {
            expect(submissions, isEmpty);
          }
          final binding = await fixture.binding(queued.localMessageId);
          expect(binding.eventId, isNull);
          expect(
            await guestDb.select(guestDb.hermesMessageBindings).get(),
            isEmpty,
          );
          expect(
            await guestDb.select(guestDb.hermesOutboxItems).get(),
            isEmpty,
          );
          return;
      }

      if (!fixture.http.release.isCompleted) fixture.http.release.complete();
      await fixture.expectAccepted(queued, actionId);
      expect(
        fixture.requests('/media-context'),
        hasLength(scenario == 'offline' ? 2 : 1),
      );
      expect(fixture.requests('/media-context').first.method, 'GET');
    });
  }

  for (final fresh in [false, true]) {
    test(
      'v3 hosted photo and caption ${fresh ? "starts a chat" : "retries in an existing chat"}',
      () async {
        FlutterSecureStorage.setMockInitialValues({});
        final db = createTestDatabase();
        final repository = DriftHermesMessengerRepository(db);
        final adapter = ConversationAdapter()
          ..sessionMode = true
          ..mediaMode = true;
        final dio = Dio()..httpClientAdapter = adapter;
        final client = HermesRelayClient(
          baseUri: Uri.parse('https://relay.example.test'),
          dio: dio,
          auth: ConversationAuth(),
          socketConnector: ConversationSockets(),
        );
        final session = HermesRelaySession(
          repository: repository,
          relay: client,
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
        addTearDown(() async {
          await session.dispose(cause: HermesSocketRetireCause.lifecycle);
          dio.close(force: true);
          await db.close();
        });
        final events = <(String, Map<String, Object?>?)>[];
        AppLogger.instance.installBreadcrumbSink((
          name, {
          category,
          type,
          data,
        }) {
          if (name.startsWith('sync.hermes_outbox.')) events.add((name, data));
        });
        addTearDown(AppLogger.instance.clearBreadcrumbSink);
        await session.start(localDeviceId: device);
        await db
            .into(db.hermesMediaAssets)
            .insert(
              HermesMediaAssetsCompanion.insert(
                assetId: photo.assetId,
                generation: 1,
                direction: HermesMessageDirection.outbound,
                kind: HermesMediaKind.image,
                mimeType: 'image/png',
                displayName: 'Synthetic.png',
                plaintextSize: const Value(3),
                plaintextSha256: Value(photoHash),
                localName: '${photo.assetId}.uhm',
                localCiphertextSize: const Value(163),
                localCiphertextSha256: Value('ab' * 32),
                envelopeVersion: const Value(1),
                keyVersion: const Value(1),
                state: HermesMediaAssetState.ready,
                createdAt: DateTime.now(),
                updatedAt: DateTime.now(),
              ),
            );
        var localId = (await repository.findConversationId(
          gatewayId: 'gw-contract',
          channelId: conversation,
        ))!;
        if (fresh) {
          final result = await repository.createConversationWithFirstMessage(
            'gw-contract',
            (id) async {
              localId = id;
              await repository.queueMedia(
                conversationId: id,
                asset: photo,
                caption: 'Private caption',
              );
            },
          );
          expect(result.value!.localConversationId, localId);
        } else {
          adapter.rejectMediaContext = true;
          final queued = await repository.queueMedia(
            conversationId: localId,
            asset: photo,
            caption: 'Private caption',
          );
          await repository
              .watchConversationDelivery(localId)
              .firstWhere(
                (d) => d.messages[queued.localMessageId]?.canRetry == true,
              );
          await session.waitForIdle();
          expect(adapter.uploadedIntent, isNull);
          expect(
            events.any(
              (e) =>
                  e.$2?['outcome'] == 'permanent' &&
                  e.$2?['statusCode'] == '422',
            ),
            isTrue,
          );
          adapter.rejectMediaContext = false;
          await repository.retryMessage(queued.localMessageId);
        }
        for (
          var i = 0;
          i < 300 && (await db.select(db.hermesOutboxItems).get()).isNotEmpty;
          i++
        ) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        await session.waitForIdle();
        expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
        final action =
            adapter.requests
                    .where((r) => r.uri.path.endsWith('/actions'))
                    .single
                    .data
                as Map;
        final binding = await repository.loadConversationAddress(localId);
        expect(action['type'], 'send_media');
        expect(action['conversationId'], binding.value!.remoteConversationId);
        expect(action['channelId'], device);
        expect(action['caption'], 'Private caption');
        expect(
          action['clientMessageId'],
          adapter.uploadedIntent!['clientMessageId'],
        );
        expect(
          events.any(
            (e) => e.$2?['outcome'] == 'ok' && e.$2?['kind'] == 'media',
          ),
          isTrue,
        );
        expect(events.toString(), isNot(contains('Private caption')));
        expect(events.toString(), isNot(contains('Synthetic.png')));
      },
    );
  }

  // Relay `mapError` and v3 `v3QuotaExceeded` replies for a ready photo.
  for (final (wireCode, retryAfter, relayCode) in [
    ('media_admission_busy', '1', 'media_admission_busy'),
    ('media_quota_exceeded', null, 'media_quota_exceeded'),
    ('synthetic_unknown_code', '1', 'none'),
  ]) {
    test(
      'v3 ready photo refused with $wireCode keeps relayCode $relayCode',
      () async {
        final hosted = await _startHostedPhotoSession();
        hosted.adapter.actionRefusal = (
          status: 429,
          body: jsonEncode({'error': wireCode, 'detail': 'Private relay text'}),
          retryAfter: retryAfter,
        );
        final localId = (await hosted.repository.findConversationId(
          gatewayId: 'gw-contract',
          channelId: conversation,
        ))!;
        await hosted.repository.queueMedia(
          conversationId: localId,
          asset: photo,
          caption: 'Private caption',
        );
        for (var i = 0; i < 300 && hosted.events.isEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }

        final item = await hosted.db.select(hosted.db.hermesOutboxItems).get();
        expect(item.single.state, HermesOutboxState.backoff);
        expect(item.single.reasonCode, HermesOutboxReasonCode.quota);
        final actions = hosted.adapter.requests.where(
          (r) => r.uri.path.endsWith('/actions'),
        );
        expect((actions.single.data as Map)['type'], 'send_media');
        final (name, fields) = hosted.events.single;
        expect(name, 'sync.hermes_outbox.degraded');
        expect(fields?['reason'], 'quota');
        expect(fields?['requestStage'], 'submit');
        expect(fields?['failureClass'], 'throttled');
        expect(fields?['statusCode'], '429');
        expect(fields?['relayCode'], relayCode);
        expect(hosted.events.toString(), isNot(contains('Private relay text')));
        expect(hosted.events.toString(), isNot(contains('Private caption')));
        expect(
          hosted.events.toString(),
          isNot(contains('synthetic_unknown_code')),
        );
      },
    );
  }

  /// The client message IDs of the hosted `POST /media` uploads or
  /// `/actions` requests, in transport entry order.
  List<Object?> entered(ConversationAdapter adapter, String path) => [
    for (final r in adapter.requests)
      if (r.method == 'POST' && r.uri.path.endsWith(path))
        path == '/media'
            ? r.headers.entries
                  .firstWhere(
                    (e) => e.key.toLowerCase() == 'x-client-message-id',
                  )
                  .value
            : (r.data as Map)['clientMessageId'],
  ];
  Future<void> until(String step, FutureOr<bool> Function() condition) async {
    for (var i = 0; i < 300 && !await condition(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(await condition(), isTrue, reason: step);
  }

  for (final point in ['upload', 'send_media', 'send_text']) {
    test('v3 text reaches /actions while the first $point is held', () async {
      final hosted = await _startHostedPhotoSession();
      final release = Completer<void>();
      hosted.adapter.beforeSend = (type: point, pause: () => release.future);
      final localId = (await hosted.repository.findConversationId(
        gatewayId: 'gw-contract',
        channelId: conversation,
      ))!;
      final a = point == 'send_text'
          ? await hosted.repository.queueText(
              conversationId: localId,
              text: 'Held text',
            )
          : await hosted.repository.queueMedia(
              conversationId: localId,
              asset: photo,
              caption: 'Held photo',
            );
      await until('held', () => hosted.adapter.beforeSend == null);
      final b = await hosted.repository.queueText(
        conversationId: localId,
        text: 'Later text',
      );
      await until(
        'later text entered',
        () => entered(hosted.adapter, '/actions').contains(b.clientMessageId),
      );
      expect(release.isCompleted, isFalse);
      release.complete();
      await until(
        'outbox empty',
        () async =>
            (await hosted.db.select(hosted.db.hermesOutboxItems).get()).isEmpty,
      );
      final actions = entered(hosted.adapter, '/actions');
      expect(actions, unorderedEquals([a.clientMessageId, b.clientMessageId]));
      expect(
        entered(hosted.adapter, '/media'),
        point == 'send_text' ? isEmpty : [a.clientMessageId],
      );
    });
  }

  test(
    'v3 five photos and a text share four call slots in claim order',
    () async {
      final hosted = await _startHostedPhotoSession();
      final release = Completer<void>();
      hosted.adapter.beforeSend = (type: 'upload', pause: () => release.future);
      final localId = (await hosted.repository.findConversationId(
        gatewayId: 'gw-contract',
        channelId: conversation,
      ))!;
      final photos = [
        for (var n = 0; n < 5; n++)
          await hosted.repository.queueMedia(
            conversationId: localId,
            asset: photo,
            caption: 'Photo $n',
          ),
      ];
      final text = await hosted.repository.queueText(
        conversationId: localId,
        text: 'Text after photos',
      );
      final later = [
        for (final message in [...photos.skip(1), text])
          message.clientMessageId,
      ];
      // The stuck first upload keeps one slot; the other three carry the rest.
      await until(
        'later accepted',
        () async =>
            later.every(entered(hosted.adapter, '/actions').contains) &&
            (await hosted.db.select(hosted.db.hermesOutboxItems).get())
                    .length ==
                1,
      );
      expect(release.isCompleted, isFalse);
      // Claim order is local order; acceptance order may differ.
      expect(entered(hosted.adapter, '/media'), [
        for (final p in photos) p.clientMessageId,
      ]);
      expect(entered(hosted.adapter, '/actions'), unorderedEquals(later));
      final rows = await hosted.db.select(hosted.db.hermesOutboxItems).get();
      expect(rows.single.state, HermesOutboxState.attempting);

      // The first photo is then refused for its own quota: only its row waits.
      hosted.adapter.actionRefusal = (
        status: 429,
        body: jsonEncode({'error': 'media_quota_exceeded'}),
        retryAfter: null,
      );
      release.complete();
      await until('quota refusal', () => hosted.events.isNotEmpty);
      final waiting = await hosted.db.select(hosted.db.hermesOutboxItems).get();
      expect(waiting.single.state, HermesOutboxState.backoff);
      expect(waiting.single.reasonCode, HermesOutboxReasonCode.quota);
      final actions = entered(hosted.adapter, '/actions');
      expect(actions, hasLength(6));
      expect(actions.toSet(), hasLength(6));
    },
  );

  test('only the exact media relay tokens are trusted', () {
    expect(
      parseHermesRelayTransportErrorCode({'error': 'media_admission_busy'}),
      HermesRelayErrorCode.mediaAdmissionBusy,
    );
    expect(
      parseHermesRelayTransportErrorCode({'error': 'media_quota_exceeded'}),
      HermesRelayErrorCode.mediaQuotaExceeded,
    );
    for (final untrusted in <Object?>[
      null,
      'media_admission_busy',
      <String, Object?>{},
      {'error': null},
      {'error': 429},
      {'error': 'synthetic_unknown_code'},
      {'error': 'MEDIA_ADMISSION_BUSY'},
      {'error': 'Media_Quota_Exceeded'},
      {'error': ' media_admission_busy'},
      {'error': 'media_quota_exceeded '},
      {'error': 'media_admission_busy_v2'},
      {'error': 'media-quota-exceeded'},
      {'error': 'media_quota_exceeded${'_' * 64}'},
    ]) {
      expect(
        parseHermesRelayTransportErrorCode(untrusted),
        isNull,
        reason: '$untrusted',
      );
    }
  });
}

const _testDeadline = Duration(seconds: 10);
const _voiceFilename = 'Synthetic.ogg';
const _voice = HermesMediaAssetVersion(
  'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb',
  1,
);

final _voiceNetworkProvider = NotifierProvider<_VoiceNetwork, NetworkStatus>(
  _VoiceNetwork.new,
);

final class _VoiceNetwork extends Notifier<NetworkStatus> {
  @override
  NetworkStatus build() => NetworkStatus.online;

  void observe(NetworkStatus status) => state = status;
}

final class _VoiceSendFixture {
  _VoiceSendFixture(this.http);

  static const _userId = 'synthetic';
  final _VoiceHttpAdapter http;
  final db = createTestDatabase();
  AppDatabase? _guestDb;
  DriftHermesMessengerRepository? _guestRepository;
  String? _currentUserId = _userId;
  final sockets = ConversationSockets();
  final retirements = <String>[];
  late final repository = DriftHermesMessengerRepository(db);
  late final ProviderContainer container;
  late final HermesRelaySession owner;
  late final int localId;

  static Future<_VoiceSendFixture> start(String hold) async {
    FlutterSecureStorage.setMockInitialValues({});
    final fixture = _VoiceSendFixture(_VoiceHttpAdapter(hold));
    final dio = Dio()..httpClientAdapter = fixture.http;
    final identity = LocalDataIdentity.authenticated(_userId);
    final container = fixture.container = ProviderContainer(
      overrides: [
        currentUserProvider.overrideWith((ref) {
          if (!ref.watch(localDataIdentityProvider).isAuthenticated) {
            return null;
          }
          return const User(
            id: _userId,
            appMetadata: {},
            userMetadata: {},
            aud: 'authenticated',
            createdAt: '2026-01-01',
          );
        }),
        hermesRelayClientProvider.overrideWithValue(
          HermesRelayClient(
            baseUri: Uri.parse('https://relay.example.test'),
            dio: dio,
            auth: ConversationAuth(),
            socketConnector: fixture.sockets,
          ),
        ),
        hermesRelayLocalDeviceIdProvider.overrideWith((_) async => device),
        hermesPreviewRegistrationProvider.overrideWithValue(null),
        hermesMediaEnabledProvider.overrideWithValue(true),
        hermesMediaVaultProvider.overrideWithValue(_Vault(_voice)),
        hermesMessengerRepositoryProvider.overrideWith(
          (ref) => ref.watch(localDataIdentityProvider).isAuthenticated
              ? fixture.repository
              : fixture._guestRepository!,
        ),
        syncIdentityGuardProvider.overrideWithValue(
          SyncIdentityGuard(
            identity: identity,
            currentSupabaseUserId: () => fixture._currentUserId,
          ),
        ),
        networkStatusProvider.overrideWith(
          (ref) => ref.watch(_voiceNetworkProvider),
        ),
      ],
    );
    container.read(localDataIdentityProvider.notifier).setForTesting(identity);
    container.listen(hermesRelaySessionProvider, (_, _) {});
    AppLogger.instance.installSessionSink((line) {
      if (line.contains('operation=socket_retire')) {
        fixture.retirements.add(line);
      }
    });
    addTearDown(() async {
      if (!fixture.http.release.isCompleted) fixture.http.release.complete();
      final session = container.read(hermesRelaySessionProvider).value;
      container.dispose();
      AppLogger.instance.clearSessionSink();
      try {
        await session
            ?.dispose(cause: HermesSocketRetireCause.lifecycle)
            .timeout(_testDeadline);
      } finally {
        dio.close(force: true);
        await fixture.db.close().timeout(_testDeadline);
        await fixture._guestDb?.close().timeout(_testDeadline);
      }
    });
    fixture.owner = (await container
        .read(hermesRelaySessionProvider.future)
        .timeout(_testDeadline))!;
    await fixture.owner.waitForIdle().timeout(_testDeadline);
    fixture.localId = (await fixture.repository.findConversationId(
      gatewayId: 'gw-contract',
      channelId: device,
    ))!;
    await fixture.db
        .into(fixture.db.hermesMediaAssets)
        .insert(
          HermesMediaAssetsCompanion.insert(
            assetId: _voice.assetId,
            generation: _voice.generation,
            direction: HermesMessageDirection.outbound,
            kind: HermesMediaKind.voice,
            mimeType: 'audio/ogg',
            displayName: _voiceFilename,
            plaintextSize: const Value(3),
            plaintextSha256: Value(photoHash),
            localName: '${_voice.assetId}.uhm',
            localCiphertextSize: const Value(163),
            localCiphertextSha256: Value('ab' * 32),
            envelopeVersion: const Value(1),
            keyVersion: const Value(1),
            state: HermesMediaAssetState.ready,
            createdAt: DateTime.now(),
            updatedAt: DateTime.now(),
          ),
        );
    return fixture;
  }

  AppDatabase signOut() {
    final guestDb = _guestDb = createTestDatabase();
    final guestRepository = _guestRepository = DriftHermesMessengerRepository(
      guestDb,
    );
    _currentUserId = null;
    container
        .read(localDataIdentityProvider.notifier)
        .setForTesting(const LocalDataIdentity.guest());
    expect(
      container.read(hermesMessengerRepositoryProvider),
      same(guestRepository),
    );
    return guestDb;
  }

  Future<void> observe(NetworkStatus status) async {
    container.read(_voiceNetworkProvider.notifier).observe(status);
    await container.pump();
    expect(container.read(networkStatusProvider), status);
  }

  Iterable<RequestOptions> requests(String suffix) =>
      http.delegate.requests.where((r) => r.uri.path.endsWith(suffix));

  Future<HermesMessageBinding> binding(int localMessageId) => (db.select(
    db.hermesMessageBindings,
  )..where((row) => row.localMessageId.equals(localMessageId))).getSingle();

  Future<void> expectAccepted(HermesQueuedText queued, String actionId) async {
    await repository
        .watchConversationDelivery(localId)
        .firstWhere(
          (d) =>
              d.messages[queued.localMessageId]?.status ==
              HermesMessageDeliveryStatus.sent,
        )
        .timeout(_testDeadline);
    final accepted = await binding(queued.localMessageId);
    expect(accepted.eventId, '44444444-4444-4444-8444-444444444444');
    expect(accepted.sequence, 2);
    expect(accepted.clientMessageId, queued.clientMessageId);
    expect(accepted.relayMessageId, queued.clientMessageId);
    expect(await db.select(db.hermesOutboxItems).get(), isEmpty);

    expect(requests('/media').single.method, 'POST');
    expect(
      http.delegate.uploadedIntent!['clientMessageId'],
      queued.clientMessageId,
    );
    expect(http.delegate.uploadedIntent!['mediaKind'], 'voice');
    expect(http.delegate.uploadedIntent!['mime'], 'audio/ogg');
    expect(http.delegate.uploadedActionId, actionId);
    final submit = requests('/actions').single;
    expect(submit.method, 'POST');
    expect(submit.data, containsPair('type', 'send_media'));
    expect(submit.data, containsPair('channelId', device));
    expect(submit.data, containsPair('conversationId', device));
    expect(
      submit.data,
      containsPair('clientMessageId', queued.clientMessageId),
    );
    expect(submit.data, containsPair('mediaActionId', actionId));
  }
}

final class _VoiceHttpAdapter implements HttpClientAdapter {
  _VoiceHttpAdapter(this.hold);

  final String hold;
  final delegate = ConversationAdapter()
    ..sessionMode = true
    ..mediaMode = true
    ..emptyRoot = true;
  final entered = Completer<void>();
  final release = Completer<void>();

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final path = options.uri.path;
    if (hold == '/media-context' && path.endsWith(hold)) await _holdOnce();
    final response = await delegate.fetch(options, requestStream, cancelFuture);
    // Let the relay construct its matching acceptance before the account changes.
    if (hold == '/actions' && path.endsWith(hold)) await _holdOnce();
    if (!path.endsWith('/media')) return response;
    if (hold == '/media') await _holdOnce();
    // The shared adapter supplies the photo fixture's filename.
    final body =
        jsonDecode(await utf8.decoder.bind(response.stream).join()) as Map;
    (body['uploadIntent'] as Map)['filename'] = _voiceFilename;
    return ResponseBody.fromString(
      jsonEncode(body),
      response.statusCode,
      headers: response.headers,
    );
  }

  Future<void> _holdOnce() async {
    if (entered.isCompleted) return;
    entered.complete();
    await release.future;
  }

  @override
  void close({bool force = false}) => delegate.close(force: force);
}

Future<
  ({
    AppDatabase db,
    DriftHermesMessengerRepository repository,
    ConversationAdapter adapter,
    List<(String, Map<String, Object?>?)> events,
  })
>
_startHostedPhotoSession() async {
  FlutterSecureStorage.setMockInitialValues({});
  final db = createTestDatabase();
  final repository = DriftHermesMessengerRepository(db);
  final adapter = ConversationAdapter()
    ..sessionMode = true
    ..mediaMode = true;
  final dio = Dio()..httpClientAdapter = adapter;
  final session = HermesRelaySession(
    repository: repository,
    relay: HermesRelayClient(
      baseUri: Uri.parse('https://relay.example.test'),
      dio: dio,
      auth: ConversationAuth(),
      socketConnector: ConversationSockets(),
    ),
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
  addTearDown(() async {
    await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    dio.close(force: true);
    await db.close();
  });
  final events = <(String, Map<String, Object?>?)>[];
  AppLogger.instance.installBreadcrumbSink((name, {category, type, data}) {
    if (name == 'sync.hermes_outbox.degraded') events.add((name, data));
  });
  addTearDown(AppLogger.instance.clearBreadcrumbSink);
  await session.start(localDeviceId: device);
  await db
      .into(db.hermesMediaAssets)
      .insert(
        HermesMediaAssetsCompanion.insert(
          assetId: photo.assetId,
          generation: 1,
          direction: HermesMessageDirection.outbound,
          kind: HermesMediaKind.image,
          mimeType: 'image/png',
          displayName: 'Synthetic.png',
          plaintextSize: const Value(3),
          plaintextSha256: Value(photoHash),
          localName: '${photo.assetId}.uhm',
          localCiphertextSize: const Value(163),
          localCiphertextSha256: Value('ab' * 32),
          envelopeVersion: const Value(1),
          keyVersion: const Value(1),
          state: HermesMediaAssetState.ready,
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ),
      );
  return (db: db, repository: repository, adapter: adapter, events: events);
}

final class _Vault implements HermesMediaVaultPort {
  _Vault([this.version = photo]);

  final HermesMediaAssetVersion version;

  @override
  Future<HermesMediaReadLease> openVerifiedRead(
    HermesMediaAssetVersion version,
  ) async {
    expect(version, this.version);
    return _Lease(version);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected vault call');
}

final class _Lease implements HermesMediaReadLease {
  _Lease(this.version);

  @override
  final HermesMediaAssetVersion version;
  @override
  int get size => 3;
  @override
  String get sha256 => photoHash;
  @override
  Stream<List<int>> get plaintext => Stream.value([1, 2, 3]);
  @override
  void requestCancel() {}
  @override
  Future<void> close() async {}
  @override
  Future<void> get settled async {}
}
