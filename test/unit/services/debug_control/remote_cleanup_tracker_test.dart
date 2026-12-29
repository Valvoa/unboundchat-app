// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/services/debug_control/account_lifecycle_handler.dart';
import 'package:unboundchat/services/debug_control/remote_cleanup_tracker.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../../../helpers/service_failure_logs.dart';

class _Auth extends Mock implements SyncAuthService {}

void main() {
  test(
    'failed cleanup remains retryable and concurrent callers share work',
    () async {
      final auth = _Auth();
      final tracker = RemoteCleanupTracker.forTesting('user');
      final pending = Completer<WipeRemoteResult>();
      when(
        () => auth.wipeAllRemoteData(expectedUserId: 'user'),
      ).thenAnswer((_) => pending.future);
      final first = tracker.flush(auth: auth);
      final second = tracker.flush(auth: auth);
      pending.complete(WipeRemoteResult(success: false));
      expect((await first)['verified'], isFalse);
      expect(await second, await first);
      expect(tracker.hasBeenFlushed, isFalse);
      await tracker.flush(auth: auth);
      verify(() => auth.wipeAllRemoteData(expectedUserId: 'user')).called(2);
    },
  );

  test(
    'unverified success retains rows and a later verified retry completes',
    () async {
      final auth = _Auth();
      when(() => auth.userId).thenReturn('user');
      when(
        () => auth.wipeAllRemoteData(expectedUserId: 'user'),
      ).thenAnswer((_) async => WipeRemoteResult(success: true));
      var residual = true;
      final client = SupabaseClient(
        'http://supabase.test',
        'fixture',
        httpClient: MockClient((request) async {
          final profile = request.url.path.endsWith('user_sync_profiles');
          return http.Response(
            profile
                ? '{"is_deleted":true}'
                : residual
                ? '[{"id":"remaining"}]'
                : '[]',
            200,
            headers: {'content-type': 'application/json'},
            request: request,
          );
        }),
      );
      addTearDown(client.dispose);
      final tracker = RemoteCleanupTracker.forTesting('user', client: client);
      expect((await tracker.flush(auth: auth))['verified'], isFalse);
      expect(tracker.hasBeenFlushed, isFalse);
      residual = false;
      expect((await tracker.flush(auth: auth))['verified'], isTrue);
      expect(tracker.hasBeenFlushed, isTrue);
      await tracker.flush(auth: auth);
      verify(() => auth.wipeAllRemoteData(expectedUserId: 'user')).called(2);
    },
  );

  test(
    'legacy cleanup verifies absence and retains failed rows for retry',
    () async {
      var residual = true;
      var deletes = 0;
      final client = SupabaseClient(
        'http://supabase.test',
        'fixture',
        httpClient: MockClient((request) async {
          if (request.method == 'DELETE') deletes++;
          return http.Response(
            request.method == 'DELETE' || residual ? '[{"id":"row"}]' : '[]',
            200,
            headers: {'content-type': 'application/json'},
            request: request,
          );
        }),
      );
      addTearDown(client.dispose);
      final tracker = RemoteCleanupTracker.forTesting(null, client: client);
      tracker.trackRow(resource: 'sync_messages', syncId: 'row');
      expect((await tracker.flush(auth: _Auth()))['verified'], isFalse);
      expect(tracker.hasAnythingToCleanUp, isTrue);
      residual = false;
      expect((await tracker.flush(auth: _Auth()))['verified'], isTrue);
      expect(deletes, 2);
      expect(tracker.hasAnythingToCleanUp, isFalse);
    },
  );

  test('a no-work flush does not disable later cleanup', () async {
    final tracker = RemoteCleanupTracker.forTesting(null);
    final auth = _Auth();
    expect((await tracker.flush(auth: auth))['reason'], 'nothing_tracked');
    tracker.markAccountTracked('user');
    when(
      () => auth.wipeAllRemoteData(expectedUserId: 'user'),
    ).thenAnswer((_) async => WipeRemoteResult(success: false));
    expect((await tracker.flush(auth: auth))['attempted'], isTrue);
  });

  test(
    'delete preserves authentication and local state after failed wipe',
    () async {
      final logs = captureServiceFailureLogs();
      RemoteCleanupTracker.instance.reset();
      addTearDown(RemoteCleanupTracker.instance.reset);
      final auth = _Auth();
      when(() => auth.userId).thenReturn('user');
      when(
        () => auth.wipeAllRemoteData(expectedUserId: 'user'),
      ).thenAnswer((_) async => WipeRemoteResult(success: false));
      final container = ProviderContainer(
        overrides: [syncAuthProvider.overrideWithValue(auth)],
      );
      addTearDown(container.dispose);
      var cleared = false;
      final result =
          await AccountLifecycleHandler(
            container: container,
            cleanupTracker: RemoteCleanupTracker.forTesting('user'),
          ).deleteAccount(
            onLocalClear: () async {
              cleared = true;
            },
          );
      expect(result['ok'], isFalse);
      expect(cleared, isFalse);
      verifyNever(() => auth.signOut());
      expect(
        logs.any(
          (line) =>
              line.contains('event=tools.debug_harness.degraded') &&
              line.contains('remote_cleanup_unconfirmed'),
        ),
        isTrue,
      );
    },
  );
}
