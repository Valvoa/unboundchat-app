// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show User;
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/background/hermes_background_send_provider.dart';
import 'package:unboundchat/services/hermes/hermes_relay_client.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/services/hermes/hermes_relay_session.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';

import '../../../helpers/hermes_conversation_transport_fixture.dart'
    show ConversationAdapter, ConversationAuth, ConversationSockets, device;
import '../../../helpers/hermes_media_relay_fixture.dart'
    show MediaVaultFixture, mediaVaultFixtureSha256, mediaVaultFixtureVersion;
import '../../../helpers/test_database.dart';

const _codec = StandardMethodCodec();

Future<Object?> _wake() {
  final result = Completer<Object?>();
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .handlePlatformMessage(
        hermesBackgroundSendChannel.name,
        _codec.encodeMethodCall(const MethodCall('drain')),
        (reply) {
          try {
            result.complete(
              reply == null ? null : _codec.decodeEnvelope(reply),
            );
          } catch (error, stack) {
            result.completeError(error, stack);
          }
        },
      );
  return result.future;
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  late AppDatabase db;
  late ProviderContainer container;
  late List<String> logs;
  late int schedules;
  late AppLogger logger;
  setUp(() async {
    db = createTestDatabase();
    logs = [];
    schedules = 0;
    final logFile = File('build/bgsend-provider-test.log');
    await logFile.writeAsString('');
    logger = AppLogger.forTesting(logFile: logFile);
    logger.installSessionSink(logs.add);
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      hermesBackgroundSendChannel,
      (call) async {
        schedules++;
        return null;
      },
    );
    container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        hermesBackgroundSendLoggerProvider.overrideWithValue(logger),
        hermesBackgroundSendPlatformProvider.overrideWithValue(
          TargetPlatform.android,
        ),
      ],
    );
  });
  tearDown(() async {
    container.dispose();
    await db.close();
    logger.clearSessionSink();
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      hermesBackgroundSendChannel,
      null,
    );
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  });

  test(
    'Android channel joins a wake without starting transports for an empty outbox',
    () async {
      container.read(hermesBackgroundSendProvider);
      expect(await _wake(), isTrue);
      expect(schedules, 0);
      expect(logs.join(), contains('sync.hermes_background_send.started'));
      expect(logs.join(), contains('sync.hermes_background_send.ok'));
    },
  );

  test('background transition reports pending count without content', () async {
    container.read(hermesBackgroundSendProvider);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await _until(
      () => logs.any((line) => line.contains('hermes_outbox_background')),
    );
    expect(
      logs.join(),
      contains('sync.hermes_outbox_background.observed count=0'),
    );
    expect(schedules, 0);
  });

  test(
    'Android background hand-off logs its pending count and reserves a wake',
    () async {
      await _queue(db);
      container.read(hermesBackgroundSendProvider);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await _until(() => schedules > 0);
      expect(
        logs.join(),
        contains('sync.hermes_outbox_background.observed count=1'),
      );
      expect(logs.join(), isNot(contains('PRIVATE_SENTINEL')));
    },
  );

  test('iOS pending sends explain the force-quit execution limit', () async {
    await _queue(db);
    container.dispose();
    container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        hermesBackgroundSendLoggerProvider.overrideWithValue(logger),
        hermesBackgroundSendPlatformProvider.overrideWithValue(
          TargetPlatform.iOS,
        ),
      ],
    );
    container.read(hermesBackgroundSendProvider);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await _until(
      () => logs.any(
        (line) => line.contains('ios_force_quit_execution_unavailable'),
      ),
    );
    expect(schedules, 0);
    expect(logs.join(), contains('sync.hermes_outbox_foreground.blocked'));
  });

  test(
    'an unavailable diagnostic file logs and leaves native work retryable',
    () async {
      container.dispose();
      final unavailable = AppLogger.forTesting(
        logFile: File('build/bgsend-provider-test.log'),
        initialized: false,
      );
      unavailable.installSessionSink(logs.add);
      container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          hermesBackgroundSendLoggerProvider.overrideWithValue(unavailable),
          hermesBackgroundSendPlatformProvider.overrideWithValue(
            TargetPlatform.android,
          ),
        ],
      );
      container.read(hermesBackgroundSendProvider);
      expect(await _wake(), isFalse);
      expect(logs.join(), contains('phase=diagnostics_flush'));
      expect(logs.join(), contains('sync.hermes_background_send.failed'));
      unavailable.clearSessionSink();
    },
  );

  test('unavailable partition explains why a wake cannot send', () async {
    container.dispose();
    container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        hermesBackgroundSendLoggerProvider.overrideWithValue(logger),
        hermesBackgroundSendPlatformProvider.overrideWithValue(
          TargetPlatform.android,
        ),
      ],
    );
    container
        .read(localDataPartitionAccessProvider.notifier)
        .setAccess(LocalDataPartitionAccess.switching);
    container.read(hermesBackgroundSendProvider);
    expect(await _wake(), isFalse);
    expect(logs.join(), contains('sync.hermes_outbox_foreground.blocked'));
    expect(logs.join(), contains('reason=partition_not_ready'));
    expect(logs.join(), contains('sync.hermes_background_send.failed'));
  });

  for (final cold in [true, false]) {
    test('a ${cold ? "cold" : "warm"} Android wake leaves the healthy voice '
        'send it joins on its first attempt', () async {
      final wake = await _WakeFixture.create();
      await wake.establishRoute();
      late final HermesQueuedText queued;
      late final HermesRelaySession session;
      if (cold) {
        // Saved before the restart; the replacement session claims it.
        queued = await wake.queueVoice();
        wake.open();
        wake.startWake();
        await wake.contextEntered.future.timeout(_wakeDeadline);
        session = await wake.session();
      } else {
        wake.open();
        session = await wake.session();
        await session.waitForIdle().timeout(_wakeDeadline);
        queued = await wake.queueVoice();
        await wake.contextEntered.future.timeout(_wakeDeadline);
        wake.startWake();
      }
      await wake.expectSendKept();
      await wake.expectAcceptedOnce(queued);
      expect(await wake.wakeResult!.timeout(_wakeDeadline), isTrue);
      expect(wake.logs.join(), isNot(contains('media_context_owner_changed')));
      expect(wake.logs.join(), contains('sync.hermes_background_send.ok'));

      // Control: an explicit synchronization still registers the gateway anew.
      wake.releaseAll();
      final registrations = wake.registrations('gw-contract');
      await session.synchronizeNow().timeout(_wakeDeadline);
      expect(wake.registrations('gw-contract'), registrations + 1);

      // Replay against the same database: no second logical acceptance.
      await wake.close();
      wake.open();
      wake.startWake();
      expect(await wake.wakeResult!.timeout(_wakeDeadline), isTrue);
      await wake.expectAcceptedOnce(queued);
    });
  }

  test('a wake for a target without usable topology reconciles and sends the '
      'parked voice once it becomes ready', () async {
    final wake = await _WakeFixture.create();
    await wake.establishRoute();
    final queued = await wake.queueVoice();
    // The replacement session starts without a readable route.
    wake.relay.channelReadFailures = 1;
    wake.open();
    final session = await wake.session();
    await session.waitForIdle().timeout(_wakeDeadline);
    final reconciling = Completer<void>();
    final ready = Completer<void>();
    wake.relay.beforeGatewayList = () {
      reconciling.complete();
      return ready.future;
    };
    wake.startWake();
    await reconciling.future.timeout(_wakeDeadline);
    // Visibly parked: still queued, nothing sent under its IDs.
    final parked = await wake.db.select(wake.db.hermesOutboxItems).getSingle();
    expect(parked.state, isNot(HermesOutboxState.attempting));
    expect(wake.requests('/media-context'), isEmpty);
    expect(wake.requests('/actions'), isEmpty);
    ready.complete();
    wake.releaseAll();
    await wake.expectAcceptedOnce(queued);
    expect(await wake.wakeResult!.timeout(_wakeDeadline), isTrue);
  });

  test('one wake keeps the healthy voice send and reconciles a second gateway '
      'without usable topology', () async {
    const second = 'gw-second';
    final wake = await _WakeFixture.create();
    await wake.establishRoute();
    // The second gateway is listed but unreadable until the wake.
    wake.relay.extraGateways.add(second);
    wake.relay.unreadableGateways.add(second);
    wake.open();
    final session = await wake.session();
    await session.waitForIdle().timeout(_wakeDeadline);
    expect(wake.registrations(second), 0);
    final queued = await wake.queueVoice();
    await wake.contextEntered.future.timeout(_wakeDeadline);
    wake.relay.unreadableGateways.clear();
    wake.startWake();
    await wake.expectSendKept();
    await wake.expectAcceptedOnce(queued);
    expect(await wake.wakeResult!.timeout(_wakeDeadline), isTrue);
    expect(wake.logs.join(), isNot(contains('media_context_owner_changed')));
    // The same wake registered the second gateway and applied its topology.
    expect(wake.registrations(second), 1);
    expect(
      await wake.repository.findConversationId(
        gatewayId: second,
        channelId: device,
      ),
      isNotNull,
    );
  });

  test('a wake that retires a removed gateway keeps the healthy voice send '
      'through the pass that follows', () async {
    const second = 'gw-second';
    final wake = await _WakeFixture.create();
    await wake.establishRoute();
    wake.relay.extraGateways.add(second);
    wake.open();
    final session = await wake.session();
    await session.waitForIdle().timeout(_wakeDeadline);
    expect(wake.registrations(second), 1);
    final queued = await wake.queueVoice();
    await wake.contextEntered.future.timeout(_wakeDeadline);
    final registrations = wake.registrations('gw-contract');
    final listings = wake.requests('/gateways').length;
    wake.relay.extraGateways.clear();
    wake.startWake();
    // The wake's own pass, then the one that follows the retirement.
    await _until(() => wake.requests('/gateways').length >= listings + 2);
    await wake.expectSendKept();
    await wake.expectAcceptedOnce(queued);
    expect(await wake.wakeResult!.timeout(_wakeDeadline), isTrue);
    await session.waitForIdle().timeout(_wakeDeadline);
    expect(wake.registrations('gw-contract'), registrations);
    expect(wake.logs.join(), isNot(contains('media_context_owner_changed')));
  });

  test('one wake sends a text again when its healthy send loses the network '
      'after the synchronization', () async {
    final wake = await _WakeFixture.create();
    await wake.establishRoute();
    wake.open();
    final session = await wake.session();
    await session.waitForIdle().timeout(_wakeDeadline);
    final entered = Completer<void>();
    final lost = Completer<void>();
    wake.relay.beforeSend = (
      type: 'send_text',
      pause: () {
        entered.complete();
        return lost.future;
      },
    );
    final queued = await wake.repository.queueText(
      conversationId: wake.localId,
      text: 'Synthetic text in flight',
    );
    await entered.future.timeout(_wakeDeadline);
    session.setLiveSuspended(true);
    wake.startWake();
    // The first poll starts only after the wake has synchronized.
    await wake._firstPoll.future.timeout(_wakeDeadline);
    lost.completeError(
      DioException(
        requestOptions: wake.requests('/actions').single,
        type: DioExceptionType.connectionError,
      ),
    );

    expect(await wake.wakeResult!.timeout(_wakeDeadline), isTrue);
    expect(
      wake.requests('/actions').map((r) => (r.data as Map)['clientMessageId']),
      [queued.clientMessageId, queued.clientMessageId],
    );
    final binding =
        await (wake.db.select(
              wake.db.hermesMessageBindings,
            )..where((row) => row.localMessageId.equals(queued.localMessageId)))
            .getSingle();
    // The relay numbers its acceptances; this is the first and only one.
    expect(binding.eventId, '44444444-4444-4444-8444-444444444444');
    expect(await wake.db.select(wake.db.hermesOutboxItems).get(), isEmpty);
  });

  for (final (refused, other, status) in [
    ('gw-contract', 'gw-second', 429),
    ('gw-second', 'gw-contract', 503),
    // Lost without an answer, so the relay asked for no wait.
    ('gw-contract', 'gw-second', null),
  ]) {
    test(
      'one wake sends the text of $other while $refused '
      '${status == null ? 'stays unreachable' : 'waits out its $status'}',
      () async {
        final wake = await _WakeFixture.create();
        wake.relay.extraGateways.add('gw-second');
        await wake.establishRoute();
        _pause(binding);
        wake.open();
        final session = await wake.session();
        await session.waitForIdle().timeout(_wakeDeadline);
        expect(wake.sockets.connections, isEmpty);
        final held = await wake.holdText(refused);
        final ready = await wake.holdText(other);
        wake.startWake();
        // The first poll starts only after the wake has synchronized.
        await wake._firstPoll.future.timeout(_wakeDeadline);

        if (status == null) {
          wake.relay.beforeRegistration = (gatewayId) async {
            if (gatewayId == refused) throw _connectionLost();
          };
        } else {
          wake.relay.registrationRefusals[refused] = (
            status: status,
            body: status == 429
                ? '{"error":"rate_limited"}'
                : '{"error":"temporarily_unavailable"}',
            retryAfter: '15',
          );
        }
        final before = wake.registrations(refused);
        held.lose();
        // Reported once the pass that met the refusal is over.
        await _until(
          () => wake.logs.any(
            (line) =>
                line.contains('sync.hermes_session.degraded') &&
                (line.contains('name=gateway_registration') ||
                    line.contains('name=drain_follow_up')),
          ),
        );
        expect(wake.registrations(refused), before + 1);

        final registrations = wake.registrations(other);
        ready.lose();
        await _until(
          () =>
              wake.sentIds(other).length > 1 ||
              status != null && wake.registrations(refused) > before + 1,
        );
        if (status != null) {
          expect(
            wake.registrations(refused),
            before + 1,
            reason: 'the relay asked this gateway to wait',
          );
        }
        await wake.expectTextSentOnce(ready.queued, ready.conversationId);
        expect(wake.registrations(other), registrations + 1);
        final id = ready.queued.clientMessageId;
        expect(wake.sentIds(other), [id, id]);
        expect(wake.sentIds(refused), [held.queued.clientMessageId]);
        final waiting = await wake.db
            .select(wake.db.hermesOutboxItems)
            .getSingle();
        expect(waiting.state, HermesOutboxState.backoff);

        // Every observation is made; the foreground now delivers the other text.
        wake.relay.registrationRefusals.clear();
        wake.relay.beforeRegistration = null;
        _resume(binding);
        expect(await wake.wakeResult!.timeout(_wakeDeadline), isTrue);
        await wake.expectTextSentOnce(held.queued, held.conversationId);
        expect(wake.sentIds(refused), hasLength(2));
        expect(wake.sentIds(other), hasLength(2));
      },
    );
  }

  test('one wake registers two gateways once each when both lose their sends '
      'together', () async {
    const gateways = ['gw-contract', 'gw-second'];
    final wake = await _WakeFixture.create();
    wake.relay.extraGateways.add('gw-second');
    await wake.establishRoute();
    _pause(binding);
    wake.open();
    final session = await wake.session();
    await session.waitForIdle().timeout(_wakeDeadline);
    // A rename whose answer was lost stays pending with an unknown result.
    Iterable<RequestOptions> renames() =>
        wake.relay.requests.where((request) => request.method == 'PATCH');
    wake.relay.patchReply = (_) async => throw _connectionLost();
    await wake.repository.renameConversation(wake.localId, title: 'Renamed');
    await session.flushConversationMutations('gw-contract');
    final mutations = wake.db.select(wake.db.hermesConversationMutations);
    expect((await mutations.getSingle()).lastOutcome, 'unknown');
    final held = [for (final id in gateways) await wake.holdText(id)];
    wake.startWake();
    // The first poll starts only after the wake has synchronized.
    await wake._firstPoll.future.timeout(_wakeDeadline);
    final before = gateways.map(wake.registrations).toList();

    for (final text in held) {
      text.lose();
    }
    expect(await wake.wakeResult!.timeout(_wakeDeadline), isTrue);
    await session.waitForIdle().timeout(_wakeDeadline);

    expect(gateways.map(wake.registrations), [for (final n in before) n + 1]);
    for (final (index, text) in held.indexed) {
      await wake.expectTextSentOnce(text.queued, text.conversationId);
      final id = text.queued.clientMessageId;
      expect(wake.sentIds(gateways[index]), [id, id]);
    }
    expect(renames(), hasLength(1), reason: 'sending a text sent the rename');
  });

  for (final live in [true, false]) {
    test('a drain after a refused explicit synchronization waits only for the '
        'gateway that was refused, ${live ? 'with' : 'without'} live '
        'sockets', () async {
      const refused = 'gw-second';
      final wake = await _WakeFixture.create();
      wake.relay.extraGateways.add(refused);
      await wake.establishRoute();
      if (!live) _pause(binding);
      wake.open();
      final session = await wake.session();
      await session.waitForIdle().timeout(_wakeDeadline);
      expect(wake.sockets.connections, live ? isNotEmpty : isEmpty);
      wake.relay.registrationRefusals[refused] = (
        status: 429,
        body: '{"error":"rate_limited"}',
        retryAfter: '90',
      );
      await expectLater(
        session.synchronizeNow(),
        throwsA(isA<HermesRelayTransportException>()),
      );
      session.setLiveSuspended(true);
      final waiting = wake.registrations(refused);
      final other = wake.registrations('gw-contract');

      await session
          .synchronizeNow(backgroundDrain: true)
          .timeout(_wakeDeadline);
      expect(wake.registrations(refused), waiting);
      expect(wake.registrations('gw-contract'), other + 1);
    });
  }

  test('an explicit synchronization that joins a background pass still '
      'registers every gateway anew', () async {
    final wake = await _WakeFixture.create();
    await wake.establishRoute();
    wake.open();
    final session = await wake.session();
    await session.waitForIdle().timeout(_wakeDeadline);
    final listing = Completer<void>();
    final release = Completer<void>();
    wake.relay.beforeGatewayList = () {
      listing.complete();
      return release.future;
    };
    final registrations = wake.registrations('gw-contract');
    final background = session.synchronizeNow(backgroundDrain: true);
    await listing.future.timeout(_wakeDeadline);
    final explicit = session.synchronizeNow();
    release.complete();
    await Future.wait([background, explicit]).timeout(_wakeDeadline);
    // The background pass registers nothing; only the joined full pass does.
    expect(wake.registrations('gw-contract'), registrations + 1);
  });
}

void _pause(TestWidgetsFlutterBinding binding) => [
  AppLifecycleState.inactive,
  AppLifecycleState.hidden,
  AppLifecycleState.paused,
].forEach(binding.handleAppLifecycleStateChanged);

void _resume(TestWidgetsFlutterBinding binding) => [
  AppLifecycleState.hidden,
  AppLifecycleState.inactive,
  AppLifecycleState.resumed,
].forEach(binding.handleAppLifecycleStateChanged);

DioException _connectionLost() => DioException(
  requestOptions: RequestOptions(),
  type: DioExceptionType.connectionError,
);

const _wakeDeadline = Duration(seconds: 10);
const _wakeUser = 'synthetic';

/// One Drift database and synthetic v3 relay shared by replacement sessions.
///
/// The relay holds the first media context reply and any registration of the
/// same gateway after it, so a wake that quiesces the send is observable.
final class _WakeFixture {
  _WakeFixture._(this.logger) {
    relay
      ..beforeMediaContextReply = () {
        contextEntered.complete();
        return _releaseContext.future;
      }
      ..beforeRegistration = (gatewayId) async {
        if (!contextEntered.isCompleted || gatewayId != 'gw-contract') return;
        if (!_lateRegistration.isCompleted) _lateRegistration.complete();
        await _releaseRegistration.future;
      };
  }

  final AppLogger logger;
  final db = createTestDatabase();
  late final repository = DriftHermesMessengerRepository(db);
  final relay = ConversationAdapter()
    ..sessionMode = true
    ..mediaMode = true
    ..emptyRoot = true
    ..uploadFilename = 'Synthetic.ogg';
  final logs = <String>[];
  final contextEntered = Completer<void>();
  final _releaseContext = Completer<void>();
  final _lateRegistration = Completer<void>();
  final _releaseRegistration = Completer<void>();
  final _firstPoll = Completer<void>();
  final _heldTexts = <Completer<void>>[];
  final sockets = ConversationSockets();
  late ProviderContainer container;
  Dio? _dio;
  Future<Object?>? wakeResult;
  late int localId;

  static Future<_WakeFixture> create() async {
    FlutterSecureStorage.setMockInitialValues({});
    final logFile = File('build/bgsend-provider-wake-test.log');
    await logFile.writeAsString('');
    final fixture = _WakeFixture._(AppLogger.forTesting(logFile: logFile));
    fixture.logger.installSessionSink(fixture.logs.add);
    AppLogger.instance.installSessionSink(fixture.logs.add);
    addTearDown(() async {
      fixture.releaseAll();
      fixture.logger.clearSessionSink();
      AppLogger.instance.clearSessionSink();
      await fixture.close();
      await fixture.db.close().timeout(_wakeDeadline);
    });
    return fixture;
  }

  void open() {
    sockets.connections.clear();
    final dio = _dio = Dio()..httpClientAdapter = relay;
    final identity = LocalDataIdentity.authenticated(_wakeUser);
    container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        hermesBackgroundSendLoggerProvider.overrideWithValue(logger),
        hermesBackgroundSendPlatformProvider.overrideWithValue(
          TargetPlatform.android,
        ),
        // Simple mode only: no P2P/encrypted route.
        hermesE2eGatewaysProvider.overrideWith((_) async => const {}),
        currentUserProvider.overrideWith(
          (_) => const User(
            id: _wakeUser,
            appMetadata: {},
            userMetadata: {},
            aud: 'authenticated',
            createdAt: '2026-01-01',
          ),
        ),
        hermesRelayClientProvider.overrideWithValue(
          HermesRelayClient(
            baseUri: Uri.parse('https://relay.example.test'),
            dio: dio,
            auth: ConversationAuth(),
            socketConnector: sockets,
          ),
        ),
        hermesRelayLocalDeviceIdProvider.overrideWith((_) async => device),
        hermesPreviewRegistrationProvider.overrideWithValue(null),
        hermesMediaEnabledProvider.overrideWithValue(true),
        hermesMediaVaultProvider.overrideWithValue(MediaVaultFixture()),
        hermesMessengerRepositoryProvider.overrideWithValue(repository),
        syncIdentityGuardProvider.overrideWithValue(
          SyncIdentityGuard(
            identity: identity,
            currentSupabaseUserId: () => _wakeUser,
          ),
        ),
        networkStatusProvider.overrideWithValue(NetworkStatus.online),
      ],
    );
    container.read(localDataIdentityProvider.notifier).setForTesting(identity);
    // The app holds its session; this starts the replacement one.
    container.listen(hermesRelaySessionProvider, (_, _) {});
    container.read(hermesBackgroundSendProvider);
  }

  Future<HermesRelaySession> session() async => (await container
      .read(hermesRelaySessionProvider.future)
      .timeout(_wakeDeadline))!;

  Future<void> close() async {
    final session = container.read(hermesRelaySessionProvider).value;
    container.dispose();
    await session
        ?.dispose(cause: HermesSocketRetireCause.lifecycle)
        .timeout(_wakeDeadline);
    _dio?.close(force: true);
    _dio = null;
  }

  /// Starts one session to establish the v3 route and the ready voice asset.
  Future<void> establishRoute() async {
    open();
    await (await session()).waitForIdle().timeout(_wakeDeadline);
    localId = (await repository.findConversationId(
      gatewayId: 'gw-contract',
      channelId: device,
    ))!;
    await db
        .into(db.hermesMediaAssets)
        .insert(
          HermesMediaAssetsCompanion.insert(
            assetId: mediaVaultFixtureVersion.assetId,
            generation: mediaVaultFixtureVersion.generation,
            direction: HermesMessageDirection.outbound,
            kind: HermesMediaKind.voice,
            mimeType: 'audio/ogg',
            displayName: relay.uploadFilename,
            plaintextSize: const Value(3),
            plaintextSha256: Value(mediaVaultFixtureSha256),
            localName: '${mediaVaultFixtureVersion.assetId}.uhm',
            localCiphertextSize: const Value(163),
            localCiphertextSha256: Value('ab' * 32),
            envelopeVersion: const Value(1),
            keyVersion: const Value(1),
            state: HermesMediaAssetState.ready,
            createdAt: DateTime.now(),
            updatedAt: DateTime.now(),
          ),
        );
    await close();
  }

  Future<HermesQueuedText> queueVoice() => repository.queueMedia(
    conversationId: localId,
    asset: mediaVaultFixtureVersion,
  );

  /// Queues a text and holds its request until `lose` drops the connection.
  Future<({HermesQueuedText queued, int conversationId, void Function() lose})>
  holdText(String gatewayId) async {
    final conversationId = (await repository.findConversationId(
      gatewayId: gatewayId,
      channelId: device,
    ))!;
    final entered = Completer<void>();
    final hold = Completer<void>();
    _heldTexts.add(hold);
    relay.beforeSend = (
      type: 'send_text',
      pause: () {
        entered.complete();
        return hold.future;
      },
    );
    final queued = await repository.queueText(
      conversationId: conversationId,
      text: 'Synthetic text in flight',
    );
    await entered.future.timeout(_wakeDeadline);
    return (
      queued: queued,
      conversationId: conversationId,
      lose: () => hold.completeError(_connectionLost()),
    );
  }

  Iterable<Object?> sentIds(String gatewayId) => requests(
    '/gateways/$gatewayId/actions',
  ).map((request) => (request.data as Map)['clientMessageId']);

  Future<void> expectTextSentOnce(HermesQueuedText queued, int id) async {
    await repository
        .watchConversationDelivery(id)
        .firstWhere(
          (d) =>
              d.messages[queued.localMessageId]?.status ==
              HermesMessageDeliveryStatus.sent,
        )
        .timeout(_wakeDeadline);
    final binding =
        await (db.select(
              db.hermesMessageBindings,
            )..where((row) => row.localMessageId.equals(queued.localMessageId)))
            .getSingle();
    expect(binding.clientMessageId, queued.clientMessageId);
  }

  /// The real Android entry; its one-second polls are observed, not faked.
  void startWake() {
    wakeResult = runZoned(
      _wake,
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) {
          if (duration == const Duration(seconds: 1) &&
              !_firstPoll.isCompleted) {
            _firstPoll.complete();
          }
          return parent.createTimer(zone, duration, callback);
        },
      ),
    );
  }

  void releaseAll() {
    if (!_releaseContext.isCompleted) _releaseContext.complete();
    if (!_releaseRegistration.isCompleted) _releaseRegistration.complete();
    for (final hold in _heldTexts) {
      if (!hold.isCompleted) hold.complete();
    }
  }

  Iterable<RequestOptions> requests(String suffix) =>
      relay.requests.where((r) => r.uri.path.endsWith(suffix));

  int registrations(String gatewayId) =>
      requests('/gateways/$gatewayId/devices').length;

  /// The wake either registers the sending gateway again (quiescing the send)
  /// or finishes its drive and waits for its first one-second poll.
  Future<void> expectSendKept() async {
    await Future.any([
      _lateRegistration.future,
      _firstPoll.future,
    ]).timeout(_wakeDeadline);
    _releaseContext.complete();
    // A new registration stays held, so this is the first attempt's receipt.
    await _until(() => outboxReceipts.length > 1);
    expect(outboxReceipts.take(2), ['started claimed', 'ok accepted']);
    expect(_lateRegistration.isCompleted, isFalse, reason: 're-registered');
  }

  /// Outcome and reason of each outbox receipt, in order.
  List<String> get outboxReceipts => [
    for (final match in RegExp(
      r'sync\.hermes_outbox\.\w+ .*?\boutcome=(\w+) .*?\breason=(\w+)',
    ).allMatches(logs.join('\n')))
      '${match[1]} ${match[2]}',
  ];

  Future<void> expectAcceptedOnce(HermesQueuedText queued) async {
    await repository
        .watchConversationDelivery(localId)
        .firstWhere(
          (d) =>
              d.messages[queued.localMessageId]?.status ==
              HermesMessageDeliveryStatus.sent,
        )
        .timeout(_wakeDeadline);
    final binding =
        await (db.select(
              db.hermesMessageBindings,
            )..where((row) => row.localMessageId.equals(queued.localMessageId)))
            .getSingle();
    expect(binding.eventId, '44444444-4444-4444-8444-444444444444');
    expect(binding.clientMessageId, queued.clientMessageId);
    expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
    final transfer = await db.select(db.hermesMessageMedia).getSingle();
    expect(transfer.assetId, mediaVaultFixtureVersion.assetId);
    expect(transfer.assetGeneration, mediaVaultFixtureVersion.generation);
    expect(requests('/media-context'), hasLength(1));
    expect(requests('/media').single.method, 'POST');
    expect(relay.uploadedActionId, transfer.mediaActionId);
    expect(relay.uploadedIntent!['mediaKind'], 'voice');
    final submit = requests('/actions').single.data;
    expect(submit, containsPair('type', 'send_media'));
    expect(submit, containsPair('channelId', device));
    expect(submit, containsPair('conversationId', device));
    expect(submit, containsPair('clientMessageId', queued.clientMessageId));
    expect(submit, containsPair('mediaActionId', transfer.mediaActionId));
  }
}

Future<void> _until(bool Function() complete) => (() async {
  while (!complete()) {
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
})().timeout(const Duration(seconds: 5));

Future<void> _queue(AppDatabase db) async {
  final repository = DriftHermesMessengerRepository(db);
  await repository.applyTopologySnapshot(
    const HermesTopologySnapshot(
      localDeviceId: 'device-1',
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
  final id = (await repository.findConversationId(
    gatewayId: 'gateway-1',
    channelId: 'channel-1',
  ))!;
  await repository.queueText(conversationId: id, text: 'PRIVATE_SENTINEL');
}
