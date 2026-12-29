// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/trusted_add_auto_relay.dart';
import 'package:unboundchat/services/e2e/trusted_add_auto_socket.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

class _Socket implements AddAutoReadSocket {
  final sent = <Map<String, dynamic>>[];
  Map<String, dynamic> answer = {'pending': true};
  bool closed = false;
  @override
  void send(Map<String, dynamic> frame) => sent.add(frame);
  @override
  Future<Map<String, dynamic>> next() async => answer;
  @override
  Future<void> close() async {
    closed = true;
  }
}

class _Http implements HttpClientAdapter {
  final sent = <RequestOptions>[];
  @override
  Future<ResponseBody> fetch(
    RequestOptions r,
    Stream<Uint8List>? s,
    Future<void>? c,
  ) async {
    sent.add(r);
    return ResponseBody.fromString('{"pending":true}', 200);
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  final v = jsonDecode(
    File('protocol/vectors/trusted-add-auto-v1-r7.json').readAsStringSync(),
  );
  final packet = protocolMap(
    (v['hpke'] as List).firstWhere(
      (h) => h['id'] == 'ticket_request',
    )['packet'],
  );
  test(
    'socket close preserves packet and selection for bounded HTTP catch-up',
    () async {
      final socket = _Socket()
        ..answer = {'type': 'error', 'code': 'quota_exceeded'};
      final http = _Http();
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final relay = TrustedAddAutoRelay(
        origin: Uri.parse(v['ticket']['origin']),
        enabled: false,
        dio: Dio()..httpClientAdapter = http,
        socketConnect: (uri) async {
          expect(uri.scheme, 'wss');
          expect(uri.path, '/e2e/v7/add-auto/ticket/read');
          expect(uri.hasQuery, false);
          return socket;
        },
      );
      addTearDown(relay.close);
      expect(await relay.waitTicket(packet, admitRetry: () async => true), {
        'pending': true,
      });
      expect(socket.closed, true);
      expect(socket.sent.single['packet'], packet);
      expect(jsonDecode(http.sent.single.data as String)['packet'], packet);
      expect(logs.join(), contains('errorCode=quota_exceeded'));
    },
  );
  test(
    'socket disconnect is unknown and never a native storage failure',
    () async {
      final http = _Http();
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final relay = TrustedAddAutoRelay(
        origin: Uri.parse(v['ticket']['origin']),
        enabled: false,
        dio: Dio()..httpClientAdapter = http,
        socketConnect: (_) async =>
            throw const SocketException('private-socket-canary'),
      );
      addTearDown(relay.close);
      expect(await relay.waitTicket(packet, admitRetry: () async => true), {
        'pending': true,
      });
      expect(logs.join(), contains('event=add_auto.ticket.degraded'));
      expect(logs.join(), contains('errorCode=delivery_unknown'));
      expect(logs.join(), isNot(contains('errorCode=local_store_failed')));
      expect(logs.join(), isNot(contains('private-socket-canary')));
      expect(jsonDecode(http.sent.single.data as String)['packet'], packet);
    },
  );
  test(
    'socket successful pending is one attempt; quota cannot mint a retry',
    () async {
      final socket = _Socket();
      final http = _Http();
      final relay = TrustedAddAutoRelay(
        origin: Uri.parse(v['ticket']['origin']),
        enabled: true,
        dio: Dio()..httpClientAdapter = http,
        socketConnect: (_) async => socket,
      );
      addTearDown(relay.close);
      expect(await relay.waitTicket(packet, admitRetry: () async => false), {
        'pending': true,
      });
      expect(http.sent, isEmpty);
      expect(socket.closed, true);
      socket.answer = {'type': 'error', 'code': 'quota_exceeded'};
      await expectLater(
        relay.waitTicket(packet, admitRetry: () async => false),
        throwsFormatException,
      );
      expect(http.sent, isEmpty);
    },
  );
  test(
    'packet closure interrupts the ordinary ticket wait without a positive retry',
    () async {
      final adapter = protocolMap(
        jsonDecode(
          File(
            'protocol/vectors/trusted-add-auto-v1-r7-adapter.json',
          ).readAsStringSync(),
        ),
      );
      final result = protocolMap(
        adapter['packet_terminal']['results'][0]['value'],
      );
      final socket = _Socket()..answer = result;
      final relay = TrustedAddAutoRelay(
        origin: Uri.parse(v['ticket']['origin']),
        enabled: true,
        socketConnect: (_) async => socket,
      );
      addTearDown(relay.close);
      expect(
        await relay.waitTicket(
          protocolMap(adapter['group_terminal']['anchor']['packet']),
          admitRetry: () async =>
              throw StateError('negative evidence cannot retry'),
        ),
        result,
      );
      expect(socket.closed, true);
    },
  );
  for (final refused in [false, true]) {
    test(
      'exact withdrawal uses only negative WSS and diagnoses refusal=$refused',
      () async {
        final adapter = protocolMap(
          jsonDecode(
            File(
              'protocol/vectors/trusted-add-auto-v1-r7-adapter.json',
            ).readAsStringSync(),
          ),
        );
        final request = protocolMap(adapter['packet_terminal']['withdrawal']);
        final socket = _Socket()
          ..answer = refused
              ? {'type': 'error', 'code': 'quota_exceeded'}
              : {'pending': true};
        final http = _Http(), logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final relay = TrustedAddAutoRelay(
          origin: Uri.parse(v['ticket']['origin']),
          enabled: false,
          dio: Dio()..httpClientAdapter = http,
          socketConnect: (_) async => socket,
        );
        addTearDown(relay.close);
        if (refused) {
          await expectLater(relay.withdraw(request), throwsFormatException);
          expect(logs.join(), contains('event=add_auto.cancel.blocked'));
          expect(logs.join(), contains('errorCode=quota_exceeded'));
        } else {
          expect(await relay.withdraw(request), {'pending': true});
          expect(logs.join(), contains('event=add_auto.cancel.ok'));
        }
        expect(socket.sent.single, {
          'type': 'add_auto_packet_withdraw',
          ...request,
          'wait_ms': 0,
        });
        expect(socket.closed, true);
        expect(http.sent, isEmpty);
      },
    );
  }
}
