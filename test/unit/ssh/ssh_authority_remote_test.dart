// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/features/ssh/data/ssh_authority_remote.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/platform_failure_diagnosis.dart';

import '../../support/sentry_boundary_harness.dart';

const _row = SshAuthorityRow(
  revision: 2,
  resetGeneration: 1,
  ciphertext: 'PRIVATE_CIPHERTEXT',
  nonce: 'PRIVATE_NONCE',
);
Map<String, Object> _json(SshAuthorityRow row) => {
  'revision': row.revision,
  'reset_generation': row.resetGeneration,
  'ciphertext': row.ciphertext,
  'nonce': row.nonce,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late List<String> logs;
  setUp(() {
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);

  SupabaseSshAuthorityRemote remote(
    Future<http.Response> Function(http.Request) handle,
  ) {
    final client = SupabaseClient(
      'http://localhost',
      'synthetic',
      httpClient: MockClient((request) async {
        final response = await handle(request);
        return http.Response.bytes(
          response.bodyBytes,
          response.statusCode,
          headers: response.headers,
          request: request,
        );
      }),
    );
    addTearDown(client.dispose);
    return SupabaseSshAuthorityRemote(
      () => client,
      deadline: const Duration(milliseconds: 20),
    );
  }

  test('Authority outcomes reach Sentry without a sequence', () async {
    installPlatformFailureClassifier();
    final boundary = SentryBoundaryHarness();
    boundary.watchBreadcrumbSink(await boundary.start());
    final successful = remote(
      (request) async => http.Response(
        request.method == 'GET' ? jsonEncode(_json(_row)) : '[{"revision":2}]',
        200,
      ),
    );
    expect(await successful.read('owner'), isNotNull);
    expect(
      await successful.write('owner', expectedRevision: 1, next: _row),
      isTrue,
    );
    final timeout = remote((_) => Completer<http.Response>().future);
    await expectLater(timeout.read('owner'), throwsA(isA<TimeoutException>()));
    final failed = remote(
      (_) async => http.Response('{"code":"42501","message":"refused"}', 403),
    );
    // The SDK's maybeSingle read replaces a rejection's SQLSTATE with the
    // HTTP status. Use the real write path to exercise the SQLSTATE.
    await expectLater(
      failed.write('owner', expectedRevision: 1, next: _row),
      throwsA(isA<PostgrestException>()),
    );

    final wire = await boundary.captureEmbeddedBreadcrumbs();
    final actions = {'ssh_authority_read', 'ssh_authority_write'};
    final messages = [
      'agent.capability_execution.started',
      'agent.capability_execution.ok',
      'agent.capability_execution.started',
      'agent.capability_execution.ok',
      'agent.capability_execution.started',
      'performance.bounded_operation.timed_out',
      'agent.capability_execution.started',
      'performance.bounded_operation.failed',
    ];
    void check(List<(Object?, Map)> all) {
      final relevant = all
          .where((entry) => actions.contains(entry.$2['name']))
          .toList();
      expect(relevant.map((entry) => entry.$1), messages);
      final data = relevant.map((entry) => entry.$2).toList();
      for (final index in [0, 2, 4, 6]) {
        expect(data[index], {
          'name': index == 2 || index == 6
              ? 'ssh_authority_write'
              : 'ssh_authority_read',
        });
      }
      expect(data[1], {'name': 'ssh_authority_read', 'elapsedMs': isA<int>()});
      expect(data[3], {
        'name': 'ssh_authority_write',
        'elapsedMs': isA<int>(),
        'accepted': true,
      });
      for (final index in [5, 7]) {
        expect(
          data[index].keys,
          unorderedEquals([
            'name',
            'elapsedMs',
            'timedOut',
            'reason',
            'errorCode',
            'errorRuntimeType',
            if (index == 7) ...['serverCode', 'boundedEvent'],
          ]),
        );
        expect(data[index]['elapsedMs'], isA<int>());
        expect(data[index]['timedOut'], index == 5);
      }
      expect(data[5]['name'], 'ssh_authority_read');
      expect(data[5]['reason'], 'deadline_exceeded');
      expect(data[7], containsPair('name', 'ssh_authority_write'));
      expect(data[7], containsPair('reason', 'remote_permission_denied'));
      expect(data[7]['serverCode'], '42501');
    }

    check(boundary.sink.map((b) => (b.message, b.data ?? {})).toList());
    check(boundary.ingress.map((b) => (b.message, b.data ?? {})).toList());
    check(
      (wire['breadcrumbs'] as List)
          .cast<Map>()
          .map((b) => (b['message'], (b['data'] as Map?) ?? {}))
          .toList(),
    );
  });

  test('shared authority read has a logged deadline', () async {
    final adapter = remote((_) => Completer<http.Response>().future);
    await expectLater(adapter.read('owner'), throwsA(isA<TimeoutException>()));
    expect(logs.join(), contains('ssh_authority_read'));
    expect(
      logs.join(),
      contains('event=performance.bounded_operation.timed_out'),
    );
  });

  test('timed-out committed write reconciles without replay', () async {
    var writes = 0;
    final adapter = remote((request) async {
      if (request.method == 'GET') {
        return http.Response(jsonEncode(_json(_row)), 200);
      }
      writes++;
      return Completer<http.Response>().future;
    });
    expect(
      await adapter.write('owner', expectedRevision: 1, next: _row),
      isTrue,
    );
    expect(writes, 1);
    expect(logs.join(), contains('ssh_authority_write_reconciled'));
    expect(logs.join(), isNot(contains('PRIVATE_')));
  });

  test(
    'unconfirmed write stays unknown and late result does not replay',
    () async {
      final response = Completer<http.Response>();
      var writes = 0;
      final adapter = remote((request) async {
        if (request.method == 'GET') return http.Response('null', 200);
        writes++;
        return response.future;
      });
      await expectLater(
        adapter.write('owner', expectedRevision: 1, next: _row),
        throwsA(isA<TimeoutException>()),
      );
      response.complete(http.Response('[{"revision":2}]', 200));
      await Future<void>.delayed(Duration.zero);
      expect(writes, 1);
      expect(logs.join(), contains('ssh_authority_write'));
    },
  );

  test('failed reconciliation preserves the write timeout diagnosis', () async {
    final adapter = remote((request) async {
      if (request.method == 'GET') throw const SocketException('PRIVATE_READ');
      return Completer<http.Response>().future;
    });
    await expectLater(
      adapter.write('owner', expectedRevision: 1, next: _row),
      throwsA(isA<TimeoutException>()),
    );
    expect(logs.join(), contains('ssh_authority_write'));
    expect(logs.join(), contains('ssh_authority_read'));
    expect(logs.join(), isNot(contains('PRIVATE_READ')));
  });

  test('CAS conflict and insert uniqueness conflict remain refusals', () async {
    final adapter = remote(
      (request) async => request.method == 'POST'
          ? http.Response('{"code":"23505","message":"conflict"}', 409)
          : http.Response('[]', 200),
    );
    expect(
      await adapter.write('owner', expectedRevision: 1, next: _row),
      isFalse,
    );
    expect(
      await adapter.write(
        'owner',
        expectedRevision: 0,
        next: const SshAuthorityRow(
          revision: 1,
          resetGeneration: 1,
          ciphertext: 'private',
          nonce: 'private',
        ),
      ),
      isFalse,
    );
  });
}
