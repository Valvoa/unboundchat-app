// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/navigation/chat_route_record.dart';
import 'package:unboundchat/services/analytics/process_exit_reasons.dart';

class _Exits implements ProcessExitReasonSource {
  _Exits(this.records);
  final List<ProcessExitRecord>? records;

  @override
  Future<List<ProcessExitRecord>?> recentSince(int? sinceMs) async => records;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late int now;
  late int saved;

  setUp(() {
    now = DateTime.now().millisecondsSinceEpoch;
    saved = now - 1000;
    SharedPreferences.setMockInitialValues({
      BackgroundChatStore.preferenceKey: ['42', 'guest', saved.toString()],
    });
  });

  ProcessExitRecord exit(
    String reason, {
    String importance = 'cached',
    int status = 0,
    int? timestamp,
  }) => ProcessExitRecord(
    reason: reason,
    importance: importance,
    status: status,
    timestampMs: timestamp ?? now,
    pssKb: 0,
  );

  for (final reason in [
    'low_memory',
    'other',
    'freezer',
    'dependency_died',
    'excessive_resource_usage',
    'signaled',
  ]) {
    test('$reason background system kill allows one claim', () async {
      final store = BackgroundChatStore(_Exits([exit(reason, status: 9)]));
      expect((await store.claim())?.chatId, 42);
      expect(await store.claim(), isNull);
    });
  }

  for (final reason in [
    'user_requested',
    'user_stopped',
    'permission_change',
    'package_updated',
    'package_state_change',
    'crash',
    'crash_native',
    'anr',
    'exit_self',
    'initialization_failure',
    'unknown',
    'unrecognized',
  ]) {
    test('$reason never allows a claim', () async {
      expect(await BackgroundChatStore(_Exits([exit(reason)])).claim(), isNull);
    });
  }

  test(
    'fatal signal without SIGKILL is not proved to be a system kill',
    () async {
      expect(
        await BackgroundChatStore(
          _Exits([exit('signaled', status: 11)]),
        ).claim(),
        isNull,
      );
    },
  );

  for (final importance in [
    'foreground',
    'visible',
    'perceptible',
    'unrecognized',
  ]) {
    test('$importance death is not proved to be in background', () async {
      expect(
        await BackgroundChatStore(
          _Exits([exit('low_memory', importance: importance)]),
        ).claim(),
        isNull,
      );
    });
  }

  test('a later user stop beats an older system kill', () async {
    expect(
      await BackgroundChatStore(
        _Exits([
          exit('low_memory', timestamp: now - 100),
          exit('user_requested'),
        ]),
      ).claim(),
      isNull,
    );
  });

  test('an exit older than the snapshot cannot restore it', () async {
    expect(
      await BackgroundChatStore(
        _Exits([exit('low_memory', timestamp: saved - 1)]),
      ).claim(),
      isNull,
    );
  });

  test('a stale snapshot cannot restore', () async {
    SharedPreferences.setMockInitialValues({
      BackgroundChatStore.preferenceKey: [
        '42',
        'guest',
        (now - const Duration(hours: 13).inMilliseconds).toString(),
      ],
    });
    expect(
      await BackgroundChatStore(_Exits([exit('low_memory')])).claim(),
      isNull,
    );
  });

  for (final records in [null, <ProcessExitRecord>[]]) {
    test(
      'unavailable or empty exit history cannot restore: $records',
      () async {
        expect(await BackgroundChatStore(_Exits(records)).claim(), isNull);
      },
    );
  }

  test('no platform source cannot restore', () async {
    expect(await BackgroundChatStore(null).claim(), isNull);
  });
}
