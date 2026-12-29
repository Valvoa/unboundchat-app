// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/agent/data/providers/agent_engagement_provider.dart';
import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:mocktail/mocktail.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/ssh/data/ssh_authority_remote.dart';
import 'package:unboundchat/features/ssh/data/ssh_authority_service.dart';
import 'package:unboundchat/features/ssh/presentation/ssh_targets_screen.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/sync/bounded_postgrest.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_types.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/mock_services.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_database.dart';

class _Remote implements SshAuthorityRemote {
  Object? error;
  SshAuthorityRow? row;
  void Function()? beforeReply;
  int reads = 0;

  @override
  Future<SshAuthorityRow?> read(String owner) async {
    reads++;
    beforeReply?.call();
    if (error case final failure?) throw failure;
    return row;
  }

  @override
  Future<bool> write(
    String owner, {
    required int expectedRevision,
    required SshAuthorityRow next,
  }) async => throw UnsupportedError('Read-only test');
}

void main() {
  const owner = 'a79250f1-7349-4a43-ae1b-ef05a526f69c';
  late AppDatabase db;
  late MockSyncAuthService auth;
  late MockSyncEncryptionService encryption;
  late _Remote remote;
  late SshAuthorityService service;
  late List<String> logs;
  late List<String> features;
  String? sessionOwner;
  bool locked = false;
  bool offline = false;

  setUpAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = true);
  tearDownAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = false);
  setUp(() async {
    await initTestPreferences();
    db = createTestDatabase();
    await db
        .into(db.sshTargets)
        .insert(
          SshTargetsCompanion.insert(
            id: '00000000-0000-0000-0000-000000000001',
            label: 'Local target',
            host: 'fixture.local',
            port: 22,
            username: 'fixture',
            authentication: 'key',
            hostKeyType: 'ed25519',
            hostKeyFingerprint: 'SHA256:${'A' * 43}',
            updatedAt: DateTime.utc(2026),
          ),
        );
    auth = MockSyncAuthService();
    encryption = MockSyncEncryptionService();
    when(() => encryption.isInitialized).thenReturn(true);
    when(() => auth.isSyncEnabled()).thenAnswer((_) async => true);
    when(
      () => auth.ensureCurrentResetGeneration(),
    ).thenAnswer((_) async => true);
    when(() => auth.getStoredResetGeneration()).thenAnswer((_) async => 1);
    remote = _Remote();
    sessionOwner = owner;
    locked = false;
    offline = false;
    final storage = MockSecureStorageService();
    when(() => storage.read(any())).thenAnswer((_) async => null);
    when(() => storage.delete(any())).thenAnswer((_) async {});
    service = SshAuthorityService(
      database: db,
      storage: storage,
      identity: LocalDataIdentity.authenticated(owner),
      auth: auth,
      encryption: encryption,
      isAppLocked: () => locked,
      isOffline: () => offline,
      currentSupabaseUserId: () => sessionOwner,
      remote: remote,
    );
    logs = [];
    features = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(() async {
    AppLogger.instance.clearSessionSink();
    service.dispose();
    await db.close();
  });

  Future<void> mount(WidgetTester tester) async {
    prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
    await pumpDesignGolden(
      tester,
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.mobile,
      home: const SshTargetsScreen(),
      overrides: [
        sshAuthorityServiceProvider.overrideWithValue(service),
        agentEngagementProvider.overrideWithValue(features.add),
      ],
    );
    await tester.pumpAndSettle();
  }

  testWidgets('opening SSH targets records a fixed screen counter once', (
    tester,
  ) async {
    await mount(tester);
    await tester.pump();
    expect(features, ['ssh_targets_opened']);
  });

  for (final state in [
    'signed out',
    'not ready',
    'sync disabled',
    'reset not ready',
    'missing generation',
    'known offline',
    'offline',
    'HTTP offline',
    'account probe offline',
    'typed offline',
  ]) {
    testWidgets('$state keeps local targets without reporting an error', (
      tester,
    ) async {
      switch (state) {
        case 'signed out':
          sessionOwner = null;
        case 'not ready':
          when(() => encryption.isInitialized).thenReturn(false);
        case 'sync disabled':
          when(() => auth.isSyncEnabled()).thenAnswer((_) async => false);
        case 'reset not ready':
          when(
            () => auth.ensureCurrentResetGeneration(),
          ).thenAnswer((_) async => false);
        case 'missing generation':
          when(
            () => auth.getStoredResetGeneration(),
          ).thenAnswer((_) async => null);
        case 'known offline':
          offline = true;
        case 'account probe offline':
          when(
            () => auth.ensureCurrentResetGeneration(),
          ).thenThrow(const SocketException('fixture offline'));
        case 'typed offline':
          when(() => auth.ensureCurrentResetGeneration()).thenThrow(
            const SyncReasonException(SyncStatusReason.networkErrorWillRetry),
          );
        case 'offline':
          remote.error = const SocketException('fixture offline');
        case 'HTTP offline':
          remote.error = http.ClientException('fixture offline');
      }
      await mount(tester);
      expect(tester.takeException(), isNull);
      expect(find.text('Local target'), findsOneWidget);
      expect(
        find.text(switch (state) {
          'signed out' => 'Signed out',
          'not ready' ||
          'sync disabled' ||
          'reset not ready' ||
          'missing generation' => 'Not configured',
          _ => 'Offline',
        }),
        findsOneWidget,
      );
      expect(logs.where((line) => line.contains('.failed')), isEmpty);
      expect(logs.where((line) => line.contains('.timed_out')), isEmpty);
      if (state == 'known offline') {
        verifyNever(() => auth.ensureCurrentResetGeneration());
        expect(remote.reads, 0);
      }
    });
  }

  for (final state in [
    'timeout',
    'bounded timeout',
    'decrypt',
    'ownership',
    'ownership after read',
    'server',
    'account probe failed',
    'malformed document',
    'locked',
    'locked after read',
  ]) {
    testWidgets('$state shows an error and retry without an escaped error', (
      tester,
    ) async {
      switch (state) {
        case 'timeout':
          remote.error = TimeoutException('fixture timeout');
        case 'bounded timeout':
          when(() => auth.ensureCurrentResetGeneration()).thenThrow(
            BoundedRemoteTimeout(
              eventId: 'sync.pull.timed_out',
              budget: const Duration(seconds: 20),
              cause: TimeoutException('fixture timeout'),
            ),
          );
        case 'decrypt':
          remote.error = const SyncEncryptionException('fixture decrypt');
        case 'ownership':
          sessionOwner = 'different-owner';
        case 'ownership after read':
          remote.beforeReply = () => sessionOwner = 'different-owner';
        case 'account probe failed':
          when(() => auth.ensureCurrentResetGeneration()).thenThrow(
            const SyncReasonException(
              SyncStatusReason.accountValidityCheckFailed,
            ),
          );
        case 'malformed document':
          remote.error = const FormatException('fixture malformed document');
        case 'server':
          remote.error = const PostgrestException(
            message: 'fixture denied',
            code: '42501',
          );
        case 'locked':
          locked = true;
        case 'locked after read':
          remote.beforeReply = () => locked = true;
      }
      await mount(tester);
      expect(tester.takeException(), isNull);
      expect(
        find.text('SSH access is unavailable. Check sync and try again.'),
        findsOneWidget,
      );
      expect(find.text('Retry'), findsOneWidget);
      expect(find.text('Local target'), findsNothing);
      expect(
        logs,
        contains(
          allOf(
            contains('event=ui.render_section.degraded'),
            contains('entityKind=ssh_targets_load'),
            contains('errorCode=async_read_failed'),
            contains('errorRuntimeType='),
          ),
        ),
      );
      if (state.contains('timeout')) {
        expect(
          logs.any((line) => line.contains('ui.guarded_action.timed_out')),
          isTrue,
        );
        expect(logs.where((line) => line.contains('.failed')), isEmpty);
      }
      remote.error = null;
      remote.beforeReply = null;
      sessionOwner = owner;
      locked = false;
      when(
        () => auth.ensureCurrentResetGeneration(),
      ).thenAnswer((_) async => true);
      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('Retry'), findsNothing);
    });
  }

  testWidgets('refresh attaches its error handler before the next build', (
    tester,
  ) async {
    await mount(tester);
    await tester.tap(find.byTooltip('Add SSH target'));
    await tester.pumpAndSettle();
    remote.error = const SocketException('fixture offline');
    await tester.tap(find.text('Cancel'));
    // The dialog completes and starts the refresh before another frame watches it.
    await tester.idle();
    expect(tester.takeException(), isNull);
    await tester.pumpAndSettle();
    expect(find.text('Offline'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('rebuild does not read cloud again', (tester) async {
    await mount(tester);
    expect(remote.reads, 1);
    tester.element(find.byType(SshTargetsScreen)).markNeedsBuild();
    await tester.pumpAndSettle();
    expect(remote.reads, 1);
    expect(find.text('Retry'), findsNothing);
    expect(
      find.text('SSH access is unavailable. Check sync and try again.'),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('a stalled read becomes a timeout and ignores late errors', (
    tester,
  ) async {
    final pending = Completer<bool>();
    when(
      () => auth.ensureCurrentResetGeneration(),
    ).thenAnswer((_) => pending.future);
    prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
    await pumpDesignGolden(
      tester,
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.mobile,
      home: const SshTargetsScreen(),
      overrides: [sshAuthorityServiceProvider.overrideWithValue(service)],
    );
    await tester.pump(const Duration(seconds: 21));
    await tester.pumpAndSettle();
    expect(find.text('Retry'), findsOneWidget);
    expect(
      logs.any((line) => line.contains('ui.guarded_action.timed_out')),
      isTrue,
    );
    pending.completeError(const FormatException('late fixture failure'));
    await tester.idle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('a synchronous loader error also gets a retry', (tester) async {
    prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
    await pumpDesignGolden(
      tester,
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.mobile,
      home: SshTargetsScreen(
        loadTargets: () => throw const FormatException('fixture'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Retry'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
