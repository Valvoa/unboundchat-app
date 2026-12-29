// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/subscription/subscription_sync_service.dart';

import '../../../helpers/mock_services.dart';

class _Auth extends Mock implements GoTrueClient {}

class _Channel extends Mock implements RealtimeChannel {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late MockSupabaseClient client;
  late _Auth auth;
  late SubscriptionSyncService service;
  late List<_Channel> channels;
  late List<RealtimeChannel> removed;
  late List<String> logs;
  String? userId;
  Completer<String>? removalHold;
  void Function()? onSubscribe;
  Object? removalError;

  setUp(() {
    db = AppDatabase.forTesting(
      NativeDatabase.memory(),
      localDataIdentity: LocalDataIdentity.authenticated('user-1'),
    );
    client = MockSupabaseClient();
    auth = _Auth();
    userId = 'user-1';
    removalHold = null;
    onSubscribe = null;
    removalError = null;
    channels = [];
    removed = [];
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
    when(() => client.auth).thenReturn(auth);
    when(() => auth.currentUser).thenAnswer(
      (_) => userId == null
          ? null
          : User(
              id: userId!,
              appMetadata: const {},
              userMetadata: const {},
              aud: 'authenticated',
              createdAt: '2030-08-01T00:00:00Z',
            ),
    );
    when(() => client.channel(any())).thenAnswer((_) {
      final channel = _Channel();
      when(
        () => channel.onPostgresChanges(
          event: any(named: 'event'),
          schema: any(named: 'schema'),
          table: any(named: 'table'),
          filter: any(named: 'filter'),
          callback: any(named: 'callback'),
        ),
      ).thenReturn(channel);
      when(() => channel.subscribe()).thenAnswer((_) {
        onSubscribe?.call();
        return channel;
      });
      when(() => client.removeChannel(channel)).thenAnswer((_) async {
        removed.add(channel);
        if (removalError != null) throw removalError!;
        return await removalHold?.future ?? 'ok';
      });
      channels.add(channel);
      return channel;
    });
    service = SubscriptionSyncService(client, db);
  });

  setUpAll(() {
    registerFallbackValue(PostgresChangeEvent.all);
    registerFallbackValue(
      const PostgresChangeFilter(
        type: PostgresChangeFilterType.eq,
        column: 'user_id',
        value: 'user-1',
      ),
    );
  });

  tearDown(() async {
    service.dispose();
    await db.close();
    AppLogger.instance.clearSessionSink();
  });

  test(
    'disposal during old-channel removal invalidates pending setup',
    () async {
      await service.subscribeToRealtimeUpdates();
      removalHold = Completer<String>();
      final setup = service.subscribeToRealtimeUpdates();
      service.dispose();
      removalHold!.complete('ok');
      await setup;
      expect(channels, hasLength(1));
      expect(removed, hasLength(1));
      expect(logs.join(), contains('reason=setup_superseded'));
      await service.subscribeToRealtimeUpdates();
      expect(channels, hasLength(1));
    },
  );

  test('resources acquired during disposal are removed', () async {
    onSubscribe = service.dispose;
    await service.subscribeToRealtimeUpdates();
    expect(channels, hasLength(1));
    expect(removed, channels);
    expect(logs.join(), contains('reason=setup_superseded'));
  });

  test(
    'failed removal logs and retains ownership for explicit cleanup',
    () async {
      await service.subscribeToRealtimeUpdates();
      removalError = StateError('PRIVATE_REMOVAL_FAILURE');
      await service.subscribeToRealtimeUpdates();
      expect(channels, hasLength(1));
      expect(logs.join(), contains('subscription.realtime.failed'));
      expect(logs.join(), contains('errorCode=operation_invalid_state'));
      expect(logs.join(), contains('errorRuntimeType=StateError'));
      expect(logs.join(), isNot(contains('PRIVATE_REMOVAL_FAILURE')));
      removalError = null;
      await service.unsubscribeFromRealtimeUpdates();
      expect(removed, hasLength(2));
    },
  );

  test('concurrent replacement installs only the latest channel', () async {
    await service.subscribeToRealtimeUpdates();
    removalHold = Completer<String>();
    final older = service.subscribeToRealtimeUpdates();
    final newer = service.subscribeToRealtimeUpdates();
    removalHold!.complete('ok');
    await Future.wait([older, newer]);
    expect(channels, hasLength(2));
    expect(removed, hasLength(1));
    expect(logs.join(), contains('reason=setup_superseded'));
    await service.unsubscribeFromRealtimeUpdates();
    expect(removed, hasLength(2));
  });

  test(
    'account changes during removal cannot install the old channel',
    () async {
      await service.subscribeToRealtimeUpdates();
      removalHold = Completer<String>();
      final setup = service.subscribeToRealtimeUpdates();
      userId = 'user-2';
      removalHold!.complete('ok');
      await setup;
      expect(channels, hasLength(1));
      expect(logs.join(), contains('reason=setup_superseded'));
    },
  );
}
