// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/services/debug_control/network_simulator.dart';
import '../../../helpers/service_failure_logs.dart';

void main() {
  test(
    'Supabase PostgREST transport drops and recovers under the same rule',
    () async {
      final logs = captureServiceFailureLogs();
      final sim = NetworkSimulator.instance;
      var requests = 0;
      final client = SupabaseClient(
        'http://supabase.test',
        'fixture',
        httpClient: NetworkSimulator.wrapHttpClient(
          MockClient((request) async {
            requests++;
            return http.Response(
              '[]',
              200,
              headers: {'content-type': 'application/json'},
              request: request,
            );
          }),
        ),
      );
      addTearDown(client.dispose);
      addTearDown(sim.clear);
      sim.arm(target: 'supabase.test', durationMs: 60000);
      await expectLater(
        client.from('sync_messages').select(),
        throwsA(anything),
      );
      expect(requests, 0);
      expect(logs.any((line) => line.contains('request_dropped')), isTrue);
      sim.clear();
      expect(await client.from('sync_messages').select(), isEmpty);
      expect(requests, 1);
    },
  );

  test(
    'realtime drops an already connected socket and blocks reconnects',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final peers = <WebSocket>[];
      server.transform(WebSocketTransformer()).listen((peer) {
        peers.add(peer);
        unawaited(peer.drain<void>());
      });
      final sim = NetworkSimulator.instance;
      final uri = Uri.parse('ws://127.0.0.1:${server.port}/supabase');
      final channel = sim.realtimeTransport(uri.toString(), {});
      await channel.ready;
      final closed = channel.stream.drain<void>();
      sim.arm(target: '/supabase', durationMs: 60000);
      await closed;
      final blocked = sim.realtimeTransport(uri.toString(), {});
      // The channel owns both a failed readiness future and error stream.
      final streamError = expectLater(
        blocked.stream.drain<void>(),
        throwsA(anything),
      );
      await expectLater(blocked.ready, throwsA(anything));
      await streamError;
      sim.clear();
      final recovered = sim.realtimeTransport(uri.toString(), {});
      await recovered.ready;
      await recovered.sink.close();
      for (final peer in peers) {
        await peer.close();
      }
      await server.close(force: true);
    },
  );
}
