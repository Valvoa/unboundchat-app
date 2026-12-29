// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/cloud/cloud_grant_headers.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('only the trusted TLS relay may receive a cached Cloud grant', () {
    final trusted = Uri.parse('https://relay.example.test');
    expect(
      cloudGrantDestinationAllowed(
        Uri.parse('wss://relay.example.test/e2e/v1'),
        trusted,
      ),
      isTrue,
    );
    for (final url in [
      'wss://other.example.test/e2e/v1',
      'ws://relay.example.test/e2e/v1',
      'wss://relay.example.test:444/e2e/v1',
      'wss://user@relay.example.test/e2e/v1',
    ]) {
      expect(cloudGrantDestinationAllowed(Uri.parse(url), trusted), isFalse);
    }
  });

  test(
    'failed and unknown grant headers fall back without leaking the source',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      expect(
        await cloudGrantHeaders(() => throw StateError('private-token-canary')),
        isEmpty,
      );
      expect(
        await cloudGrantHeaders(
          () => throw TimeoutException('private-id-canary'),
        ),
        isEmpty,
      );
      expect(logs.join(), contains('subscription.cloud_refresh.degraded'));
      expect(logs.join(), isNot(contains('canary')));
    },
  );
}
