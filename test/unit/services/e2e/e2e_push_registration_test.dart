// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:drift/native.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/services/e2e/e2e_push_registration.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_mailbox.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_runtime.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_payload.dart';
import 'package:unboundchat/services/hermes/hermes_relay_client.dart';
import 'package:unboundchat/services/hermes/hermes_relay_session.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/mailbox_delivery_fixture.dart';

const _fid = 'cPRIVATE_FID_CANARY_12';
const _secondFid = 'dPRIVATE_FID_CANARY_56';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late List<String> logs;
  setUp(() {
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(() => AppLogger.instance.clearSessionSink());

  test(
    'token retries coalesce, back off and diagnose only state changes',
    () async {
      var now = 0;
      final source = _Source(
        currentError: PlatformException(code: 'fcm_sdk_state_invalid'),
      );
      final push = E2ePushRegistration(source: source, now: () => now);
      addTearDown(() async {
        await push.close();
        await source.changes.close();
      });
      Future<void> acquire() =>
          push.authenticated('gw-push', () async => _PushSession());
      await acquire();
      now = 1999;
      await acquire();
      expect(source.reads, 1);
      now = 0;
      for (var attempt = 0; attempt < 5; attempt++) {
        now += 300000;
        await Future.wait([acquire(), acquire(), acquire()]);
      }
      expect(source.reads, 6);
      expect(
        logs.where((s) => s.contains('event=api.e2e_push.failed')),
        hasLength(1),
      );
      source.currentError = PlatformException(code: 'fcm_bad_config');
      now += 300000;
      await acquire();
      expect(
        logs.where((s) => s.contains('event=api.e2e_push.failed')),
        hasLength(2),
      );
      source.currentError = null;
      now += 300000;
      await acquire();
      expect(logs.join(), contains('state=token_available'));
    },
  );

  test('fresh install defers token acquisition until mailbox auth', () async {
    final source = _Source(
      currentError: PlatformException(code: 'fcm_registration_rejected'),
    );
    final push = E2ePushRegistration(source: source);
    addTearDown(() async {
      await push.close();
      await source.changes.close();
    });
    await push.settled;
    expect(source.reads, 0);
    expect(logs.join(), isNot(contains('api.e2e_push.failed')));
    expect(logs.join(), contains('state=awaiting_authenticated_binding'));

    source.currentError = null;
    final session = _PushSession();
    await push.authenticated('gw-push', () async => session);
    expect(source.reads, 1);
    expect(session.frames.single['body']['target']['fid'], _fid);
    expect(logs.join(), contains('event=api.e2e_push.ok'));
    expect(logs.join(), isNot(contains(_fid)));
  });

  test(
    'native registration before pairing supplies the first target',
    () async {
      final source = _Source();
      final push = E2ePushRegistration(source: source);
      addTearDown(() async {
        await push.close();
        await source.changes.close();
      });
      source.changes.add(
        const HermesPushToken(HermesPushProvider.fcm, _secondFid),
      );
      await push.settled;
      final session = _PushSession();
      await push.authenticated('gw-push', () async => session);
      expect(source.reads, 0);
      expect(session.frames.single['body']['target']['fid'], _secondFid);
      expect(logs.join(), contains('api.e2e_push_rotated.observed'));
      expect(logs.join(), contains('event=api.e2e_push.ok'));
      expect(logs.join(), isNot(contains(_secondFid)));
    },
  );

  test('first authenticated bindings share the pending token read', () async {
    final initial = Completer<HermesPushToken?>();
    final source = _Source(initial: initial.future);
    final push = E2ePushRegistration(source: source);
    addTearDown(() async {
      await push.close();
      await source.changes.close();
    });
    final first = _PushSession(), second = _PushSession();
    final registrations = [
      push.authenticated('gw-first', () async => first),
      push.authenticated('gw-second', () async => second),
    ];
    expect(source.reads, 1);
    initial.complete(const HermesPushToken(HermesPushProvider.fcm, _fid));
    await Future.wait(registrations);
    expect(source.reads, 1);
    expect(first.frames.single['body']['target']['fid'], _fid);
    expect(second.frames.single['body']['target']['fid'], _fid);
  });

  test(
    'a genuine native rejection fails and a later refresh recovers',
    () async {
      final source = _Source(
        currentError: PlatformException(code: 'fcm_registration_rejected'),
      );
      final push = E2ePushRegistration(source: source);
      addTearDown(() async {
        await push.close();
        await source.changes.close();
      });
      final session = _PushSession();
      await push.authenticated('gw-push', () async => session);
      expect(session.frames, isEmpty);
      final failures = logs.where(
        (line) => line.contains('event=api.e2e_push.failed'),
      );
      expect(failures, hasLength(1));
      expect(failures.single, contains('operation=current_token'));
      expect(failures.single, contains('reason=push_registration_rejected'));
      expect(failures.single, contains('errorCode=e2e_push_token_failed'));

      source.changes.add(const HermesPushToken(HermesPushProvider.fcm, _fid));
      await push.settled;
      expect(source.reads, 1);
      expect(session.frames.single['body']['target']['fid'], _fid);
      expect(logs.join(), contains('event=api.e2e_push.ok'));
      expect(logs.join(), isNot(contains(_fid)));
    },
  );

  for (final entry in [
    (
      const SocketException('Network is unreachable'),
      'network_unavailable',
      'network_unavailable',
      'degraded',
    ),
    (
      TimeoutException('PRIVATE_NATIVE_CANARY'),
      'deadline_exceeded',
      'operation_timed_out',
      'timed_out',
    ),
    (
      PlatformException(code: 'fcm_timeout', message: 'PRIVATE_NATIVE_CANARY'),
      'push_timeout',
      'operation_timed_out',
      'timed_out',
    ),
    (
      PlatformException(code: 'fcm_registration_unavailable'),
      'push_registration_unavailable',
      'e2e_push_token_failed',
      'failed',
    ),
    (
      MissingPluginException('PRIVATE_NATIVE_CANARY'),
      'platform_plugin_missing',
      'platform_plugin_missing',
      'failed',
    ),
    (
      PlatformException(
        code: 'PRIVATE_NATIVE_CANARY',
        message: 'PRIVATE_NATIVE_CANARY',
      ),
      'platform_error',
      'e2e_push_token_failed',
      'failed',
    ),
  ]) {
    test('token acquisition diagnoses ${entry.$2} once', () async {
      final source = _Source(initial: Future.error(entry.$1));
      final push = E2ePushRegistration(source: source);
      await push.authenticated('gw-push', () async => _PushSession());
      final failures = logs
          .where(
            (line) =>
                line.contains('event=api.e2e_push.') &&
                !line.contains('event=api.e2e_push.observed'),
          )
          .toList();
      expect(failures, hasLength(1));
      expect(failures.single, contains('event=api.e2e_push.${entry.$4}'));
      expect(failures.single, contains('reason=${entry.$2}'));
      expect(failures.single, contains('errorCode=${entry.$3}'));
      expect(failures.single, contains('operation=current_token'));
      expect(logs.join(), isNot(contains('PRIVATE_NATIVE_CANARY')));
      expect(
        logs.join(),
        isNot(contains('event=performance.bounded_operation.failed')),
      );
      await push.close();
      await source.changes.close();
    });
  }

  for (final entry in {
    'fcm_sdk_state_invalid': 'push_sdk_state_invalid',
    'fcm_registration_rejected': 'push_registration_rejected',
    'fcm_installation_id_failed': 'push_installation_id_failed',
    'fcm_installation_id_empty': 'push_installation_id_empty',
    'fcm_bad_config': 'push_bad_config',
    'fcm_service_unavailable': 'push_service_unavailable',
    'fcm_too_many_requests': 'push_rate_limited',
    'fcm_request_invalid': 'push_request_invalid',
    'fcm_instance_reset': 'push_instance_reset',
    'fcm_missing_installation_id': 'push_missing_installation_id',
    'fcm_authentication_failed': 'push_authentication_failed',
    'fcm_too_many_registrations': 'push_too_many_registrations',
    'fcm_play_services_missing': 'push_play_services_missing',
    'fcm_play_services_outdated': 'push_play_services_outdated',
    'fcm_play_services_disabled': 'push_play_services_disabled',
    'fcm_play_services_invalid': 'push_play_services_invalid',
    'fcm_play_services_unavailable': 'push_play_services_unavailable',
    'fcm_io_exception': 'push_io_exception',
    'fcm_security_exception': 'push_security_exception',
    'fcm_illegal_argument_exception': 'push_illegal_argument_exception',
    'fcm_illegal_state_exception': 'push_illegal_state_exception',
    'fcm_timeout': 'push_timeout',
  }.entries) {
    test('native token sub-code ${entry.key} survives both paths', () async {
      final failure = PlatformException(
        code: entry.key,
        message: 'PRIVATE_NATIVE_CANARY',
        details: {'credential': 'PRIVATE_NATIVE_CANARY'},
      );
      final source = _Source(initial: Future.error(failure));
      final push = E2ePushRegistration(source: source);
      await push.authenticated('gw-push', () async => _PushSession());
      source.changes.addError(failure);
      await pumpEventQueue();
      final timedOut = entry.key == 'fcm_timeout';
      final outcome = timedOut ? 'timed_out' : 'failed';
      final failures = logs
          .where((line) => line.contains('event=api.e2e_push.$outcome'))
          .toList();
      expect(failures, hasLength(2));
      for (final line in failures) {
        expect(line, contains('reason=${entry.value}'));
        expect(
          line,
          contains(
            timedOut
                ? 'errorCode=operation_timed_out'
                : 'errorCode=e2e_push_token_failed',
          ),
        );
        expect(line, contains('errorRuntimeType=ApplicationError'));
      }
      expect(failures.first, contains('operation=current_token'));
      expect(failures.last, contains('operation=token_stream'));
      expect(logs.join(), isNot(contains('PRIVATE_NATIVE_CANARY')));
      await push.close();
      await source.changes.close();
    });
  }

  test('clear without a token owner sends target null and closes', () async {
    final session = _PushSession();
    await E2ePushRegistration.clearDeviceTarget('gw-push', () async => session);
    expect(session.frames.single, {
      'type': 'push_target',
      'body': {'target': null},
    });
    expect(session.closed, isTrue);
    expect(logs.join(), contains('api.e2e_push_cleared.ok'));
  });

  test('clear deadline expires late authentication without sending', () async {
    final connection = Completer<HermesMailboxSession>();
    final session = _PushSession();
    await E2ePushRegistration.clearDeviceTarget(
      'gw-push',
      () => connection.future,
      within: const Duration(milliseconds: 10),
    );
    connection.complete(session);
    await pumpEventQueue();
    expect(session.frames, isEmpty);
    expect(session.closed, isTrue);
    expect(logs.join(), contains('api.e2e_push.timed_out'));
    expect(logs.join(), contains('errorCode=e2e_clear_failed'));
  });

  test('clear connect failure is logged and remains best effort', () async {
    await E2ePushRegistration.clearDeviceTarget(
      'gw-push',
      () async => throw StateError('PRIVATE_ENDPOINT_URL'),
    );
    expect(logs.join(), contains('api.e2e_push.failed'));
    expect(logs.join(), contains('reason=invalid_state'));
    expect(logs.join(), contains('errorCode=e2e_push_failed'));
    expect(logs.join(), isNot(contains('PRIVATE_ENDPOINT_URL')));
  });

  for (final absent in [false, true]) {
    test(
      'clear for a gone protocol record is a no-op; absent=$absent',
      () async {
        FlutterSecureStorage.setMockInitialValues({});
        final store = SecureProtocolStore(
          identity: const LocalDataIdentity.guest(),
          binding: 'gw-push',
          requireCurrent: () {},
        );
        if (!absent) await store.retire();
        var connections = 0;
        await E2ePushRegistration.clearDeviceTarget('gw-push', () async {
          connections++;
          await store.readSnapshot();
          return _PushSession();
        }, protocolStore: store);
        expect(logs.join(), isNot(contains('api.e2e_push.failed')));
        expect(connections, 0);
        expect(
          logs.where((line) => line.contains('api.e2e_push.observed')),
          hasLength(1),
        );
      },
    );
  }

  test(
    'clear for a deleted mailbox is observed without errors or retry',
    () async {
      final source = _Source();
      final push = E2ePushRegistration(source: source);
      addTearDown(() async {
        await push.close();
        await source.changes.close();
      });
      final session = _PushSession();
      var connections = 0;
      await push.authenticated('gw-push', () async {
        connections++;
        return session;
      });
      session.heldReply = Future.value({
        'type': 'error',
        'code': 'mailbox_deleted',
      });
      await push.retainBindings({});
      expect(logs.join(), isNot(contains('api.e2e_push.failed')));
      expect(connections, 1);
      expect(session.closed, isTrue);
      expect(
        logs.where(
          (line) =>
              line.contains('api.e2e_push.observed') &&
              line.contains('operation=clear'),
        ),
        hasLength(1),
      );
    },
  );

  test('clear failure for an active protocol record still logs', () async {
    FlutterSecureStorage.setMockInitialValues({});
    final store = SecureProtocolStore(
      identity: const LocalDataIdentity.guest(),
      binding: 'gw-push',
      requireCurrent: () {},
    );
    await store.transaction((_) async {});
    await E2ePushRegistration.clearDeviceTarget(
      'gw-push',
      () async => throw StateError('PRIVATE_ENDPOINT_URL'),
      protocolStore: store,
    );
    expect(logs.join(), contains('api.e2e_push.failed'));
    expect(logs.join(), contains('operation=clear'));
    expect(logs.join(), contains('errorCode=e2e_push_failed'));
    expect(logs.join(), isNot(contains('PRIVATE_ENDPOINT_URL')));
  });

  for (final acknowledged in [false, true]) {
    test(
      'clear skips only acknowledged mailbox deletion; ack=$acknowledged',
      () async {
        FlutterSecureStorage.setMockInitialValues({});
        final store = SecureProtocolStore(
          identity: const LocalDataIdentity.guest(),
          binding: 'gw-push',
          requireCurrent: () {},
        );
        await store.transaction((state) async {
          state['agentRemovalPending'] = true;
          state['pendingMailboxDelete'] = {'acknowledged': acknowledged};
        });
        final session = _PushSession();
        var connections = 0;
        await E2ePushRegistration.clearDeviceTarget('gw-push', () async {
          connections++;
          return session;
        }, protocolStore: store);
        expect(connections, acknowledged ? 0 : 1);
        expect(logs.join(), isNot(contains('api.e2e_push.failed')));
        expect(
          logs.join(),
          contains(
            acknowledged ? 'state=mailbox_deleted' : 'api.e2e_push_cleared.ok',
          ),
        );
      },
    );
  }

  test('retirement racing clear authentication is observed', () async {
    FlutterSecureStorage.setMockInitialValues({});
    final store = SecureProtocolStore(
      identity: const LocalDataIdentity.guest(),
      binding: 'gw-push',
      requireCurrent: () {},
    );
    await store.transaction((_) async {});
    await E2ePushRegistration.clearDeviceTarget('gw-push', () async {
      await store.retire();
      await store.readSnapshot();
      return _PushSession();
    }, protocolStore: store);
    expect(logs.join(), isNot(contains('api.e2e_push.failed')));
    expect(
      logs.where((line) => line.contains('api.e2e_push.observed')),
      hasLength(1),
    );
  });

  test('shutdown still skips clear for a retired record', () async {
    FlutterSecureStorage.setMockInitialValues({});
    final store = SecureProtocolStore(
      identity: const LocalDataIdentity.guest(),
      binding: 'gw-push',
      requireCurrent: () {},
    );
    await store.transaction((_) async {});
    final source = _Source(), session = _PushSession();
    final push = E2ePushRegistration(
      source: source,
      protocolStoreFor: (_) => store,
    );
    await push.authenticated('gw-push', () async => session);
    await store.retire();
    await push.close();
    await source.changes.close();
    expect(session.frames, hasLength(1));
    expect(session.closed, isTrue);
    expect(logs.join(), contains('state=retired'));
    expect(logs.join(), isNot(contains('api.e2e_push.failed')));
  });

  for (final error in [
    const HermesMailboxDeletedException(),
    const WebSocketException('PRIVATE_ENDPOINT_URL', 410),
  ]) {
    test(
      'clear observes terminal mailbox connection ${error.runtimeType}',
      () async {
        await E2ePushRegistration.clearDeviceTarget(
          'gw-push',
          () async => throw error,
        );
        expect(logs.join(), contains('state=mailbox_deleted'));
        expect(logs.join(), isNot(contains('api.e2e_push.failed')));
        expect(logs.join(), contains('errorCode=mailbox_deleted'));
        expect(logs.join(), isNot(contains('PRIVATE_ENDPOINT_URL')));
      },
    );
  }

  test('format error text cannot confirm a deleted mailbox', () async {
    await E2ePushRegistration.clearDeviceTarget(
      'gw-push',
      () async => throw const FormatException('mailbox_deleted'),
    );
    expect(logs.join(), contains('api.e2e_push.failed'));
    expect(logs.join(), isNot(contains('state=mailbox_deleted')));
  });

  test('corrupt clear record still logs and never connects', () async {
    FlutterSecureStorage.setMockInitialValues({
      'unboundchat.guest.e2e_v1.gw-push.state': '{',
    });
    await E2ePushRegistration.clearDeviceTarget(
      'gw-push',
      () async => fail('corrupt records must never connect'),
      protocolStore: SecureProtocolStore(
        identity: const LocalDataIdentity.guest(),
        binding: 'gw-push',
        requireCurrent: () {},
      ),
    );
    expect(logs.join(), contains('api.e2e_push.failed'));
    expect(logs.join(), contains('operation=clear'));
    expect(logs.join(), contains('errorRuntimeType=FormatException'));
    expect(logs.join(), contains('errorCode=e2e_push_failed'));
  });

  test('once after auth, rotation, duplicate token and unpair clear', () async {
    final source = _Source(), sessions = <_PushSession>[];
    final push = E2ePushRegistration(source: source);
    Future<HermesMailboxSession> connect() async {
      final session = _PushSession();
      sessions.add(session);
      return session;
    }

    await push.authenticated('gw-push', connect);
    await push.authenticated('gw-push', connect);
    expect(sessions, hasLength(1));
    expect(sessions.single.frames.single, {
      'type': 'push_target',
      'body': {
        'target': {'provider': 'fcm', 'fid': _fid},
      },
    });
    source.changes.add(
      const HermesPushToken(HermesPushProvider.fcm, _secondFid),
    );
    await push.settled;
    expect(sessions, hasLength(2));
    expect(sessions.last.frames.single['body']['target']['fid'], _secondFid);
    source.changes.add(
      const HermesPushToken(HermesPushProvider.fcm, _secondFid),
    );
    await push.settled;
    expect(sessions, hasLength(2));
    await push.retainBindings({});
    expect(sessions.last.frames.last, {
      'type': 'push_target',
      'body': {'target': null},
    });
    expect(sessions.last.closed, isTrue);
    expect(logs.join(), contains('api.e2e_push_rotated.observed'));
    expect(logs.join(), contains('binding='));
    expect(logs.join(), isNot(contains('gw-push')));
    expect(logs.join(), contains('api.e2e_push_cleared.ok'));
    expect(logs.join(), isNot(contains(_fid)));
    expect(logs.join(), isNot(contains(_secondFid)));
    await push.close();
    await source.changes.close();
  });

  test(
    'runtime reopens share registration until rotation or 24 hours',
    () async {
      var now = 0;
      final source = _Source(), sessions = <_PushSession>[];
      final push = E2ePushRegistration(source: source, now: () => now);
      Future<HermesMailboxSession> connect() async {
        final session = _PushSession();
        sessions.add(session);
        return session;
      }

      for (var i = 0; i < 30; i++) {
        await push.authenticated('gw-push', connect, session: Object());
      }
      expect(sessions, hasLength(1));
      await Future.wait(
        List.generate(
          12,
          (_) => push.authenticated('gw-push', connect, session: Object()),
        ),
      );
      expect(sessions, hasLength(1));
      expect(logs.join(), contains('api.e2e_push_cached.observed'));
      now = const Duration(hours: 24).inMilliseconds - 1;
      await push.authenticated('gw-push', connect, session: Object());
      expect(sessions, hasLength(1));
      now++;
      await push.authenticated('gw-push', connect, session: Object());
      expect(sessions, hasLength(2));
      source.changes.add(
        const HermesPushToken(HermesPushProvider.fcm, _secondFid),
      );
      await push.settled;
      expect(sessions, hasLength(3));
      await push.authenticated('gw-push', connect, session: Object());
      expect(sessions, hasLength(3));
      await push.removeBinding('gw-push');
      await push.authenticated('gw-push', connect, session: Object());
      expect(sessions, hasLength(4), reason: 're-pair must register again');
      expect(
        logs.where((l) => l.contains('event=api.e2e_push.ok')),
        hasLength(4),
      );
      await push.close();
      await source.changes.close();
    },
  );

  test(
    'unknown_operation is unsupported; next-session retries obey bounded backoff',
    () async {
      var now = 0, attempts = 0;
      final source = _Source();
      final push = E2ePushRegistration(source: source, now: () => now);
      Future<HermesMailboxSession> connect() async {
        attempts++;
        return _PushSession(
          reply: {'type': 'error', 'code': 'unknown_operation'},
        );
      }

      await push.authenticated('gw-push', connect);
      expect(attempts, 1);
      expect(logs.join(), contains('api.e2e_push_unsupported.degraded'));
      expect(logs.join(), contains('errorCode=e2e_push_unsupported'));
      await push.authenticated('gw-push', connect);
      expect(attempts, 1);
      now = 2000;
      await push.authenticated('gw-push', connect);
      expect(attempts, 2);
      await push.close();
      await source.changes.close();
    },
  );

  for (final outcome in [
    'failure',
    'timeout',
    'close',
    'current',
    'stream',
    'clear',
  ]) {
    test(
      '$outcome logs a stable code without private exception text',
      () async {
        final source = _Source(failCurrent: outcome == 'current');
        final push = E2ePushRegistration(source: source);
        final session = _PushSession(
          failNext: outcome == 'failure' || outcome == 'timeout'
              ? outcome
              : null,
          failClose: outcome == 'close',
        );
        await push.authenticated('gw-push', () async => session);
        if (outcome == 'stream') {
          source.changes.addError(StateError('PRIVATE_ENDPOINT_URL'));
        }
        if (outcome == 'clear') session.failNext = 'failure';
        await push.close();
        expect(
          logs.join(),
          contains(
            outcome == 'timeout'
                ? 'api.e2e_push.timed_out'
                : 'api.e2e_push.failed',
          ),
        );
        expect(
          logs.join(),
          contains(
            outcome == 'current' || outcome == 'stream'
                ? 'errorCode=operation_invalid_state'
                : 'errorCode=e2e_push_failed',
          ),
        );
        expect(logs.join(), contains('reason='));
        expect(logs.join(), isNot(contains('PRIVATE_ENDPOINT_URL')));
        expect(logs.join(), isNot(contains(_fid)));
        await source.changes.close();
      },
    );
  }

  test('rotation wins over a late initial token read', () async {
    final initial = Completer<HermesPushToken?>();
    final source = _Source(initial: initial.future), session = _PushSession();
    final push = E2ePushRegistration(source: source);
    final auth = push.authenticated('gw-push', () async => session);
    source.changes.add(
      const HermesPushToken(HermesPushProvider.fcm, _secondFid),
    );
    initial.complete(const HermesPushToken(HermesPushProvider.fcm, _fid));
    await auth;
    await push.settled;
    expect(session.frames.single['body']['target']['fid'], _secondFid);
    await push.close();
    await source.changes.close();
  });

  test(
    'new mailbox session retains target and expired clear reconnects',
    () async {
      final source = _Source(), sessions = <_PushSession>[];
      final push = E2ePushRegistration(source: source);
      Future<HermesMailboxSession> connect() async {
        final session = _PushSession();
        sessions.add(session);
        return session;
      }

      final first = Object();
      await push.authenticated('gw-push', connect, session: first);
      await push.authenticated('gw-push', connect, session: first);
      expect(sessions, hasLength(1));
      await push.authenticated('gw-push', connect, session: Object());
      expect(sessions, hasLength(1));
      sessions.last.failNext = 'failure';
      await push.removeBinding('gw-push');
      expect(sessions, hasLength(2));
      expect(sessions.last.frames.single['body']['target'], isNull);
      expect(logs.join(), contains('api.e2e_push.failed'));
      expect(logs.join(), contains('api.e2e_push_cleared.ok'));
      await push.close();
      await source.changes.close();
    },
  );

  test(
    'a failed current token read retries at the next session after backoff',
    () async {
      var now = 0;
      final source = _Source(failCurrent: true), session = _PushSession();
      final push = E2ePushRegistration(source: source, now: () => now);
      await push.authenticated('gw-push', () async => session);
      expect(session.frames, isEmpty);
      source.failCurrent = false;
      await push.authenticated('gw-push', () async => session);
      expect(session.frames, isEmpty);
      now = 2000;
      await push.authenticated('gw-push', () async => session);
      expect(session.frames, hasLength(1));
      expect(logs.join(), contains('api.e2e_push.failed'));
      await push.close();
      await source.changes.close();
    },
  );

  test(
    'APNs and UnifiedPush serialize platform context and keep credentials out of logs',
    () async {
      final credential = jsonEncode({
        'endpoint': 'https://ntfy.sh/PRIVATE_ENDPOINT_CANARY',
        'p256dh': base64Url
            .encode([4, ...List.filled(64, 7)])
            .replaceAll('=', ''),
        'auth': base64Url.encode(List.filled(16, 7)).replaceAll('=', ''),
      });
      final tokens = [
        HermesPushToken(
          HermesPushProvider.apns,
          'AB' * 32,
          environment: 'production',
          topic: BackendBuildProfile.selected.appleBundleId,
        ),
        HermesPushToken(HermesPushProvider.unifiedPush, credential),
      ];
      for (final token in tokens) {
        final source = _Source(initial: Future.value(token)),
            session = _PushSession();
        final push = E2ePushRegistration(source: source);
        await push.authenticated('gw-push', () async => session);
        final target = session.frames.single['body']['target'];
        expect(target['provider'], token.provider.wireName);
        expect(
          target['token'],
          token.provider == HermesPushProvider.apns
              ? token.value.toLowerCase()
              : credential,
        );
        if (token.provider == HermesPushProvider.apns) {
          expect(target['environment'], 'production');
          expect(target['topic'], BackendBuildProfile.selected.appleBundleId);
        }
        expect(logs.join(), isNot(contains(token.value)));
        expect(logs.join(), isNot(contains(token.value.toLowerCase())));
        expect(logs.join(), isNot(contains('PRIVATE_ENDPOINT_CANARY')));
        await push.close();
        await source.changes.close();
      }
    },
  );

  test(
    'invalid token and refused remote codes stay diagnosable without untrusted text',
    () async {
      for (final code in [
        'rate_limited',
        'invalid_shape',
        'PRIVATE_REMOTE_CANARY',
      ]) {
        final source = _Source(),
            session = _PushSession(reply: {'type': 'error', 'code': code});
        final push = E2ePushRegistration(source: source);
        await push.authenticated('gw-push', () async => session);
        expect(logs.join(), contains('api.e2e_push.failed'));
        expect(logs.join(), contains('errorCode=e2e_push_failed'));
        expect(logs.join(), isNot(contains('PRIVATE_REMOTE_CANARY')));
        await push.close();
        await source.changes.close();
      }
      expect(logs.join(), contains('reason=rate_limited'));
      final source = _Source(
        initial: Future.value(
          const HermesPushToken(
            HermesPushProvider.fcm,
            'PRIVATE_INVALID_TOKEN',
          ),
        ),
      );
      final push = E2ePushRegistration(source: source);
      var connections = 0;
      await push.authenticated('gw-push', () async {
        connections++;
        return _PushSession();
      });
      expect(connections, 0);
      expect(logs.join(), contains('errorCode=e2e_push_failed'));
      expect(logs.join(), isNot(contains('PRIVATE_INVALID_TOKEN')));
      await push.close();
      await source.changes.close();
    },
  );

  test(
    're-pair waits for an old pending clear before registering again',
    () async {
      final source = _Source(), old = _PushSession(), next = _PushSession();
      final push = E2ePushRegistration(source: source);
      await push.authenticated('gw-push', () async => old);
      final clear = Completer<Map<String, dynamic>>();
      old.heldReply = clear.future;
      final removal = push.removeBinding('gw-push');
      await Future<void>.delayed(Duration.zero);
      final rePair = push.authenticated('gw-push', () async => next);
      try {
        await Future<void>.delayed(Duration.zero);
        expect(next.frames, isEmpty);
      } finally {
        clear.complete({'type': 'push_target_ok'});
        await removal;
        await rePair;
        expect(next.frames.single['body']['target']['fid'], _fid);
        await push.close();
        await source.changes.close();
      }
    },
  );

  for (final identity in [
    const LocalDataIdentity.guest(),
    LocalDataIdentity.authenticated('synthetic-owner'),
  ]) {
    test(
      'runtime auth registers and unsupported relay keeps chat usable for ${identity.userId ?? 'Guest'}',
      () async {
        FlutterSecureStorage.setMockInitialValues({});
        final vector = protocolMap(
          jsonDecode(
            File('test/fixtures/protocol/e2e-v1.json').readAsStringSync(),
          ),
        );
        final list = protocolMap(vector['list']),
            device = list['body']['devices'][0];
        SecureProtocolStore store(ProtocolRecord record) => SecureProtocolStore(
          identity: identity,
          binding: 'gw-vector',
          record: record,
          requireCurrent: () {},
        );
        await store(ProtocolRecord.authority).transaction(
          (s) async => s.addAll({
            'signing': base64Encode(
              unhex(vector['keys']['devices'][0]['sign_seed']),
            ),
            'encryption': base64Encode(
              unhex(vector['keys']['devices'][0]['enc_seed']),
            ),
            'endpoint': device['id'],
            'keyId': device['key_id'],
            'admin': device['admin'],
          }),
        );
        await store(ProtocolRecord.state).transaction((s) async {
          await pinDeviceList(s, list, list['body']['owner_key'] as String);
          s['appScope'] = {
            'deviceId': '11111111-1111-4111-8111-111111111111',
            'deviceGeneration': '22222222-2222-4222-8222-222222222222',
            'capabilityRevision': 1,
          };
        });
        await HermesE2eGatewayStore(
          identity: identity,
          requireCurrent: () {},
        ).paired(
          store(ProtocolRecord.state),
          url: 'wss://relay.example.com/e2e/v1',
          routing: 'hosted',
        );
        final pair = await Ed25519().newKeyPairFromSeed(
          unhex(vector['keys']['connector_sign_seed']),
        );
        final connector = ProtocolClient(
          store: SecureProtocolStore(
            identity: LocalDataIdentity.authenticated('synthetic-connector'),
            binding: 'gw-vector',
            requireCurrent: () {},
          ),
          endpoint: list['body']['connector']['id'] as String,
          recipientKey: await HpkeRecipient.fromSeed(
            unhex(vector['keys']['connector_enc_seed']),
          ),
          sign: (bytes) => Ed25519().sign(bytes, keyPair: pair),
          validatePayload: (_, _) {},
        );
        await connector.installList(list, list['body']['owner_key'] as String);
        final source = _Source(), push = E2ePushRegistration(source: source);
        final chat = _ChatSession(connector),
            pushSession = _PushSession(
              reply: {'type': 'error', 'code': 'unknown_operation'},
            );
        var connections = 0;
        final db = AppDatabase.forTesting(
          NativeDatabase.memory(),
          localDataIdentity: identity,
        );
        final runtime = HermesE2eRuntime(
          identity: identity,
          repository: DriftHermesMessengerRepository(db),
          requireCurrent: () {},
          pushRegistration: push,
          connect:
              ({
                required url,
                required binding,
                required endpoint,
                required sign,
                required epoch,
                required routing,
                pairId,
                now,
              }) async {
                expect(binding, 'gw-vector');
                expect(endpoint, device['id']);
                expect(routing, 'hosted');
                return connections++ == 0 ? chat : pushSession;
              },
        );
        try {
          await runtime.start({
            'gw-vector': {
              'url': 'wss://relay.example.com/e2e/v1',
              'routing': 'hosted',
            },
          });

          await push.settled;
          expect(pushSession.frames, hasLength(1));
          expect(logs.join(), contains('api.e2e_push_unsupported.degraded'));
          final actor = await runtime.gateway('gw-vector');
          final reply = await actor.request('protocol', {
            'maxVersion': 3,
            'accept': <String>[],
          });
          expect(reply['protocolVersion'], 3);
          expect(chat.closed, isFalse);
          expect(connections, 2, reason: 'chat must not reopen onto push');
          expect(chat.delivery.erasedThrough, isNotEmpty);
          expect(
            logs,
            contains(
              allOf(contains('stage=mailbox_erase'), contains('state=ok')),
            ),
          );
        } finally {
          await push.close();
          await source.changes.close();
          await runtime.close();
          await db.close();
          pair.destroy();
        }
      },
    );
  }
}

final class _Source implements HermesPushTokenSource {
  _Source({this.failCurrent = false, this.initial, this.currentError});
  bool failCurrent;
  Object? currentError;
  int reads = 0;
  final Future<HermesPushToken?>? initial;
  final changes = StreamController<HermesPushToken?>.broadcast(sync: true);
  @override
  Future<HermesPushToken?> currentToken() async {
    reads++;
    if (currentError != null) throw currentError!;
    if (failCurrent) throw StateError('PRIVATE_ENDPOINT_URL');
    if (initial != null) return await initial;
    return const HermesPushToken(HermesPushProvider.fcm, _fid);
  }

  @override
  Stream<HermesPushToken?> get tokenChanges => changes.stream;
}

class _PushSession implements HermesMailboxSession {
  _PushSession({
    this.reply = const {'type': 'push_target_ok'},
    this.failNext,
    this.failClose = false,
  });
  final Map<String, dynamic> reply;
  String? failNext;
  Future<Map<String, dynamic>>? heldReply;
  final bool failClose;
  bool closed = false;
  final frames = <Map<String, dynamic>>[];
  @override
  void send(Map<String, dynamic> frame) => frames.add(frame);
  @override
  Future<Map<String, dynamic>> next() async {
    if (failNext == 'timeout') throw TimeoutException('PRIVATE_ENDPOINT_URL');
    if (failNext != null) throw StateError('PRIVATE_ENDPOINT_URL');
    return await heldReply ?? reply;
  }

  @override
  Future<void> close() async {
    closed = true;
    if (failClose) throw StateError('PRIVATE_ENDPOINT_URL');
  }

  @override
  Future<void> publish(List<int> envelope) async =>
      throw StateError('not_chat');
  @override
  Future<List<int>?> blob(
    String method,
    String file,
    int index, {
    List<int>? sealed,
  }) async => throw StateError('not_chat');
}

final class _ChatSession extends _PushSession {
  _ChatSession(this.connector);
  final ProtocolClient connector;
  final delivery = MailboxDeliveryFixture();
  final _published = <String>{};
  final _envelopes = <Map<String, dynamic>>[];
  final _replies = <Map<String, dynamic>>[];
  @override
  void send(Map<String, dynamic> frame) {
    expect(frame['type'], isNot('push_target'));
    if (frame['type'] == 'lists') {
      _replies.add({'type': 'list_batch', 'lists': <Object?>[], 'more': false});
    } else if (frame['type'] == 'fetch') {
      final available = _envelopes
          .where((e) => e['header']['seq'] > frame['after'])
          .toList();
      _replies.add(
        delivery.batch(frame, {
          'type': 'batch',
          'envelopes': available.take(frame['limit'] as int).toList(),
          'more': available.length > (frame['limit'] as int),
        }),
      );
    } else if (frame['type'] == 'erase') {
      _replies.add(delivery.erase(frame));
    } else {
      fail('unexpected chat mailbox operation: ${frame['type']}');
    }
  }

  @override
  Future<Map<String, dynamic>> next() async => _replies.removeAt(0);
  @override
  Future<void> publish(List<int> wire) async {
    final id = protocolMap(parseCanonical(wire))['header']['id'] as String;
    if (!_published.add(id)) return;
    final payload = await connector.receive(wire);
    if (payload == null || payload['kind'] == 'delivery_ack') return;
    final operation = payload['operation'];
    final responseOperation = operation == 'agent_profile_v1'
        ? 'error'
        : '${operation}_result';
    final body = switch (operation) {
      'agent_profile_v1' => {
        'code': 'unsupported_operation',
        'retry_after_ms': null,
      },
      'protocol' => {
        'protocolVersion': 3,
        'capabilities': [
          'typed_text_actions',
          'typed_text_events',
          'history_gaps',
          'conversation_threads',
        ],
        'actions': ['send_text'],
        'eventTypes': ['message_created', 'message_edited'],
      },
      'conversations' => {
        'protocolVersion': 3,
        'deviceGeneration': '22222222-2222-4222-8222-222222222222',
        'capabilityRevision': 1,
        'topologyRevision': 1,
        'conversations': <Object?>[],
        'nextAfter': null,
      },
      _ => throw StateError('unexpected_operation'),
    };
    final state = await connector.store.readSnapshot();
    validateHermesE2ePayload(
      {
        'kind': 'app_v3',
        'operation': responseOperation,
        'request_id': payload['request_id'],
        'scope': null,
        'body': body,
        'preview': null,
      },
      sender: connector.endpoint,
      endpoint: state['list']['body']['devices'][0]['id'] as String,
      connector: connector.endpoint,
      binding: 'gw-vector',
    );
    _envelopes.add(
      protocolMap(
        parseCanonical(
          await connector.queue({
            'kind': 'app_v3',
            'operation': responseOperation,
            'request_id': payload['request_id'],
            'scope': null,
            'body': body,
            'preview': null,
          }, now: 1),
        ),
      ),
    );
  }
}
