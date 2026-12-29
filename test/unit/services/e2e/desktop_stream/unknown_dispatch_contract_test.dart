// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_payload.dart';

void main() {
  test('actual unknown-dispatch branch emits frozen Dart LiveFrame', () async {
    final result = await Process.run('bun', [
      '--no-env-file',
      'test/cross_stack/unknown_dispatch.ts',
    ]);
    expect(result.exitCode, 0, reason: result.stderr.toString());
    final body = jsonDecode(result.stdout as String) as Map<String, dynamic>;
    validateHermesE2ePayload(
      {
        'kind': 'app_v3',
        'operation': 'live',
        'request_id': '11' * 16,
        'scope': null,
        'body': body,
        'preview': null,
      },
      sender: '22' * 16,
      endpoint: '33' * 16,
      connector: '22' * 16,
      binding: 'gw-test',
    );
    expect(body, {
      'type': 'live',
      'event': {'version': 2, 'type': 'transient_status_reset'},
    });
  });
}
