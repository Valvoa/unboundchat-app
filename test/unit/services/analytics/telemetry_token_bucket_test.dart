// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/analytics/telemetry_token_bucket.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('consumes, logs one empty episode, and refills lazily', () async {
    var now = DateTime.utc(2026, 7, 30, 12);
    final localLines = <String>[];
    final preferences = await SharedPreferences.getInstance();
    final bucket = TelemetryTokenBucket(
      preferences: preferences,
      clock: () => now,
      localDebugSink: localLines.add,
      capacity: 2,
      refillTokensPerHour: 1,
    );
    await bucket.initialize();

    expect(await bucket.tryConsume(), isTrue);
    expect(await bucket.tryConsume(), isTrue);
    expect(await bucket.tryConsume(), isFalse);
    expect(await bucket.tryConsume(), isFalse);
    expect(localLines, hasLength(1));

    now = now.add(const Duration(hours: 1));
    expect(await bucket.tryConsume(), isTrue);
    expect(await bucket.tryConsume(), isFalse);
    expect(localLines, hasLength(2));
  });

  test('persists every ten consumptions and restores device state', () async {
    final now = DateTime.utc(2026, 7, 30, 12);
    final preferences = await SharedPreferences.getInstance();
    final first = TelemetryTokenBucket(
      preferences: preferences,
      clock: () => now,
    );
    await first.initialize();
    for (var index = 0; index < 10; index++) {
      expect(await first.tryConsume(), isTrue);
    }

    final restored = TelemetryTokenBucket(
      preferences: preferences,
      clock: () => now,
    );
    await restored.initialize();

    expect(restored.tokensForTesting, 50);
    expect(
      preferences.containsKey(TelemetryTokenBucket.statePreferenceKey),
      isTrue,
    );
  });

  test('persists a dirty state after sixty seconds', () async {
    var now = DateTime.utc(2026, 7, 30, 12);
    final preferences = await SharedPreferences.getInstance();
    final bucket = TelemetryTokenBucket(
      preferences: preferences,
      clock: () => now,
      refillTokensPerHour: 0,
    );
    await bucket.initialize();
    expect(await bucket.tryConsume(), isTrue);

    now = now.add(const Duration(seconds: 60));
    expect(await bucket.tryConsume(), isTrue);

    final state =
        jsonDecode(
              preferences.getString(TelemetryTokenBucket.statePreferenceKey)!,
            )
            as Map<String, dynamic>;
    expect(state['tokens'], 58);
  });

  test('clamps a future refill timestamp without negative refill', () async {
    final now = DateTime.utc(2026, 7, 30, 12);
    SharedPreferences.setMockInitialValues({
      TelemetryTokenBucket.statePreferenceKey: jsonEncode({
        'tokens': 7.0,
        'lastRefillEpochMs': now
            .add(const Duration(hours: 5))
            .millisecondsSinceEpoch,
      }),
    });
    final preferences = await SharedPreferences.getInstance();
    final bucket = TelemetryTokenBucket(
      preferences: preferences,
      clock: () => now,
    );

    await bucket.initialize();

    expect(bucket.tokensForTesting, 7);
    expect(bucket.lastRefillEpochMsForTesting, now.millisecondsSinceEpoch);
    expect(await bucket.tryConsume(), isTrue);
    expect(bucket.tokensForTesting, 6);
  });
}
