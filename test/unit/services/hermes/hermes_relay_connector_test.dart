// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/config/hermes_build_settings.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/hermes/hermes_relay_connector.dart';

import '../../../helpers/deployment_fixtures.dart';

final primary = Uri.parse('https://hermes.unboundchat.net');
final v4 = InternetAddress('192.0.2.1');
final v6 = InternetAddress('2001:db8::1');
final fallback = InternetAddress('192.0.2.2');

class TestSocket implements Socket {
  bool destroyed = false;
  @override
  void destroy() => destroyed = true;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  BackendBuildProfile? previousProfile;
  setUp(() {
    previousProfile = BackendBuildProfile.debugSelectedOverride;
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
  });
  tearDown(() => BackendBuildProfile.debugSelectedOverride = previousProfile);
  test('IPv6 starts first even when DNS returns IPv4 first', () async {
    final attempts = <InternetAddress>[];
    final connector = HermesRelayConnector(
      origin: primary,
      lookup: (_) async => [v4, v6],
      startConnect: (address, port) async {
        attempts.add(address);
        return ConnectionTask.fromSocket(Future.value(TestSocket()), () {});
      },
      secure: (socket, host) async => socket,
    );
    addTearDown(connector.dispose);
    final task = await connector.connectionFactory(primary, null, null);
    await task.socket;
    expect(attempts, [v6]);
  });
  testWidgets('IPv4 races IPv6 after 250 ms when the IPv6 route is unusable', (
    tester,
  ) async {
    final attempts = <InternetAddress>[];
    final pending = Completer<Socket>();
    final connector = HermesRelayConnector(
      origin: primary,
      lookup: (_) async => [v4, v6],
      startConnect: (address, port) async {
        attempts.add(address);
        return ConnectionTask.fromSocket(
          address == v6 ? pending.future : Future.value(TestSocket()),
          () {},
        );
      },
      secure: (socket, host) async => socket,
    );
    var connected = false;
    unawaited(open(connector).then<void>((_) => connected = true));
    await tester.pump();
    expect(attempts, [v6]);
    await tester.pump(const Duration(milliseconds: 249));
    expect(connected, isFalse);
    await tester.pump(const Duration(milliseconds: 1));
    expect(attempts, [v6, v4]);
    expect(connected, isTrue);
    final late = TestSocket();
    pending.complete(late);
    await tester.pump();
    expect(late.destroyed, isTrue);
    connector.dispose();
  });

  testWidgets(
    'IPv4 blackhole times out then fallback validates the primary TLS name',
    (tester) async {
      final h = Harness()..blackhole = true;
      Socket? connected;
      unawaited(open(h.connector).then<void>((socket) => connected = socket));
      await tester.pump();
      expect(h.attempts, [(v4, 443)]);
      await tester.pump(const Duration(milliseconds: 3999));
      expect(connected, isNull);
      expect(h.tlsHosts, isEmpty);
      await tester.pump(const Duration(milliseconds: 1));
      expect(connected, isNotNull);
      expect(h.attempts, [(v4, 443), (fallback, 17443)]);
      expect(h.tlsHosts, ['hermes.unboundchat.net']);
      expect(h.cancelled, [v4]);
      final late = TestSocket();
      h.lateSockets.single.complete(late);
      await tester.pump();
      expect(late.destroyed, isTrue);
      h.connector.dispose();
    },
  );

  test(
    'wrong certificate on fallback is rejected, with no sticky success',
    () async {
      final h = Harness()
        ..primaryError = const SocketException('refused')
        ..tlsError = const HandshakeException('CERTIFICATE_VERIFY_FAILED');
      addTearDown(h.connector.dispose);
      await expectLater(open(h.connector), throwsA(isA<HandshakeException>()));
      await expectLater(open(h.connector), throwsA(isA<HandshakeException>()));
      expect(h.lookups, [
        primary.host,
        'relay-fallback.unboundchat.net',
        primary.host,
        'relay-fallback.unboundchat.net',
      ]);
      expect(h.tlsHosts, [primary.host, primary.host]);
      expect(h.sockets.every((socket) => socket.destroyed), isTrue);
    },
  );

  test('certificate and unknown TLS errors never trigger fallback', () async {
    for (final error in [
      const HandshakeException('CERTIFICATE_VERIFY_FAILED'),
      const HandshakeException(
        'CERTIFICATE_VERIFY_FAILED',
        OSError('certificate verification failed', 104),
      ),
      const HandshakeException('unsupported protocol'),
      StateError('bad TLS'),
    ]) {
      final h = Harness()..tlsError = error;
      await expectLater(open(h.connector), throwsA(same(error)));
      expect(h.lookups, [primary.host]);
      h.connector.dispose();
    }
  });

  test('transport reset before TLS completes may use fallback', () async {
    var count = 0;
    final connector = HermesRelayConnector(
      origin: primary,
      lookup: (_) async => [v4],
      startConnect: (address, port) async =>
          ConnectionTask.fromSocket(Future.value(TestSocket()), () {}),
      secure: (socket, host) async {
        if (++count == 1) {
          throw const HandshakeException(
            'Connection terminated during handshake',
          );
        }
        return socket;
      },
    );
    addTearDown(connector.dispose);
    await open(connector);
    expect(count, 2);
  });

  testWidgets(
    'fallback sticks for ten minutes; a background primary success clears it',
    (tester) async {
      final h = Harness()..primaryError = const SocketException('refused');
      unawaited(open(h.connector));
      await tester.pump();
      unawaited(open(h.connector));
      await tester.pump();
      expect(h.lookups, [
        primary.host,
        'relay-fallback.unboundchat.net',
        'relay-fallback.unboundchat.net',
      ]);
      h.primaryError = null;
      await tester.pump(const Duration(minutes: 9, seconds: 59));
      expect(h.lookups.length, 3);
      await tester.pump(const Duration(seconds: 1));
      expect(h.lookups.last, primary.host);
      expect(h.sockets.last.destroyed, isTrue);
      unawaited(open(h.connector));
      await tester.pump();
      expect(h.lookups.last, primary.host);
      h.connector.dispose();
    },
  );

  testWidgets(
    'failed and timed-out probes keep fallback; probes do not overlap',
    (tester) async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final h = Harness()..primaryError = const SocketException('refused');
      unawaited(open(h.connector));
      await tester.pump();
      h.primaryError = null;
      h.blackhole = true;
      await tester.pump(const Duration(minutes: 10));
      unawaited(open(h.connector));
      await tester.pump();
      expect(h.lookups.last, 'relay-fallback.unboundchat.net');
      await tester.pump(const Duration(seconds: 4));
      unawaited(open(h.connector));
      await tester.pump();
      expect(h.lookups.last, 'relay-fallback.unboundchat.net');
      expect(h.lookups.where((host) => host == primary.host), hasLength(2));
      expect(
        logs,
        contains(
          allOf(
            contains('event=api.hermes_connect.timed_out'),
            contains('stage=relay_probe'),
            contains('gateway=none'),
            contains('errorRuntimeType=TimeoutException'),
            contains('errorCode=async_read_failed'),
            contains('reason=timeout_unknown'),
          ),
        ),
      );
      h.connector.dispose();
    },
  );

  testWidgets('failed probe logs safe connection context', (tester) async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final h = Harness()..primaryError = const SocketException('PRIVATE-CANARY');
    addTearDown(h.connector.dispose);
    unawaited(open(h.connector));
    await tester.pump();
    await tester.pump(const Duration(minutes: 10));
    expect(
      logs,
      contains(
        allOf(
          contains('event=api.hermes_connect.degraded'),
          contains('stage=relay_probe'),
          contains('gateway=none'),
          contains('errorRuntimeType=SocketException'),
          contains('errorCode=async_read_failed'),
          contains('reason=local_unavailable'),
        ),
      ),
    );
    expect(logs.join(), isNot(contains('PRIVATE-CANARY')));
    h.connector.dispose();
  });

  testWidgets('fallback transport failure probes primary immediately', (
    tester,
  ) async {
    final h = Harness()..primaryError = const SocketException('refused');
    unawaited(open(h.connector));
    await tester.pump();
    h.primaryError = null;
    h.fallbackError = const SocketException('unreachable');
    unawaited(open(h.connector));
    await tester.pump();
    expect(h.lookups, [
      primary.host,
      'relay-fallback.unboundchat.net',
      'relay-fallback.unboundchat.net',
      primary.host,
    ]);
    h.connector.dispose();
  });

  testWidgets(
    'DNS and both paths are bounded; timeout cannot mark fallback healthy',
    (tester) async {
      final lookups = <String>[];
      final connector = HermesRelayConnector(
        origin: primary,
        lookup: (host) {
          lookups.add(host);
          return Completer<List<InternetAddress>>().future;
        },
      );
      Object? error;
      unawaited(
        open(connector).then<void>(
          (_) => fail('Timeout is not success'),
          onError: (Object value) => error = value,
        ),
      );
      await tester.pump(const Duration(seconds: 8));
      expect(error, isA<TimeoutException>());
      unawaited(
        open(connector).then<void>(
          (_) => fail('Timeout is not success'),
          onError: (Object value) => error = value,
        ),
      );
      await tester.pump();
      expect(lookups.last, primary.host);
      connector.dispose();
      await tester.pump();
    },
  );

  testWidgets('cancellation destroys late sockets and never starts fallback', (
    tester,
  ) async {
    final h = Harness()..blackhole = true;
    ConnectionTask<Socket>? task;
    Object? error;
    unawaited(
      h.connector.connectionFactory(primary, null, null).then((value) {
        task = value;
        unawaited(
          value.socket.then<void>(
            (_) => fail('cancelled connect succeeded'),
            onError: (Object value) => error = value,
          ),
        );
      }),
    );
    await tester.pump();
    task!.cancel();
    await tester.pump(const Duration(seconds: 8));
    expect(error, isA<SocketException>());
    expect(h.lookups, [primary.host]);
    final late = TestSocket();
    h.lateSockets.single.complete(late);
    await tester.pump();
    expect(late.destroyed, isTrue);
    h.connector.dispose();
  });

  test('staging and unapproved origins do not inherit production fallback', () {
    expect(
      hermesRelayFallbackForOrigin(
        Uri.parse(DeploymentFixtures.staging.hermesRelayOrigin!),
      ),
      isNull,
    );
    expect(
      hermesRelayFallbackForOrigin(Uri.parse('https://other.test')),
      isNull,
    );
    expect(
      hermesRelayFallbackForOrigin(primary),
      'relay-fallback.unboundchat.net',
    );
  });

  test(
    'path changes produce one safe structured event in full diagnostics',
    () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final h = Harness();
      addTearDown(h.connector.dispose);
      await open(h.connector);
      await open(h.connector);
      h.primaryError = const SocketException('refused');
      await open(h.connector);
      await open(h.connector);
      final events = lines
          .where((line) => line.contains('event=api.hermes_path.observed'))
          .toList();
      expect(events, hasLength(2));
      expect(events[0], contains('path=primary_v4'));
      expect(events[1], contains('path=fallback'));
      expect(events[1], contains('failureClass=transport'));
      expect(events.join(), isNot(contains('unboundchat.net')));
    },
  );
}

Future<Socket> open(HermesRelayConnector connector) async =>
    (await connector.connectionFactory(primary, null, null)).socket;

class Harness {
  final lookups = <String>[];
  final attempts = <(InternetAddress, int)>[];
  final tlsHosts = <String>[];
  final sockets = <TestSocket>[];
  bool blackhole = false;
  Object? primaryError;
  Object? fallbackError;
  Object? tlsError;
  List<InternetAddress> primaryAddresses = [v4];
  final lateSockets = <Completer<Socket>>[];
  final cancelled = <InternetAddress>[];

  late final connector = HermesRelayConnector(
    origin: primary,
    lookup: (host) async {
      lookups.add(host);
      return host == primary.host ? primaryAddresses : [fallback];
    },
    startConnect: (address, port) async {
      attempts.add((address, port));
      final error = address == fallback ? fallbackError : primaryError;
      if (error != null) throw error;
      if (blackhole && address != fallback) {
        final pending = Completer<Socket>();
        lateSockets.add(pending);
        return ConnectionTask.fromSocket(pending.future, () {
          cancelled.add(address);
        });
      }
      final socket = TestSocket();
      sockets.add(socket);
      return ConnectionTask.fromSocket(Future.value(socket), () {});
    },
    secure: (socket, host) async {
      tlsHosts.add(host);
      if (tlsError != null) throw tlsError!;
      return socket;
    },
  );
}
