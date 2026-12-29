// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/app.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

import '../helpers/local_data_boundary_router_harness.dart';

final class _MemoryIdentity implements LocalDataIdentityPersistence {
  LocalDataIdentity value = const LocalDataIdentity.guest();

  @override
  Future<LocalDataIdentity> read() async => value;

  @override
  Future<void> write(LocalDataIdentity identity) async => value = identity;
}

final class _NoConfirmation implements LocalDataSyncConfirmationPersistence {
  @override
  Future<void> clear(LocalDataIdentity identity) async {}

  @override
  Future<bool> isRequired(LocalDataIdentity identity) async => false;

  @override
  Future<void> setRequired(LocalDataIdentity identity) async {}
}

/// Holds the first quiescence step so a caller can retire its cutover.
final class _GatedHooks implements LocalDataPartitionHooks {
  final release = Completer<void>();
  final rebuilds = <LocalDataIdentity>[];
  bool _held = false;

  @override
  Future<void> cancelChatStreamingIfActive() async {
    if (_held) return;
    _held = true;
    await release.future;
  }

  @override
  Future<void> cancelAgentRunsIfActive() async {}

  @override
  Future<void> quiesceBackupsIfActive() async {}

  @override
  Future<void> quiesceSyncIfActive() async {}

  @override
  Future<void> closeDatabaseIfActive() async {}

  @override
  Future<void> eraseActiveAccountData(LocalDataIdentity identity) async {}

  @override
  Future<void> eraseClosedAccountDatabase(LocalDataIdentity identity) async {}

  @override
  Future<void> invalidateAndRebuild(LocalDataIdentity targetIdentity) async {
    rebuilds.add(targetIdentity);
  }
}

final class _RetryTrackingController extends LocalDataPartitionController {
  int retryCalls = 0;
  bool canRetry = true;

  @override
  LocalDataPartitionState build() {
    return LocalDataPartitionState.error(
      activeIdentity: const LocalDataIdentity.guest(),
      targetIdentity: LocalDataIdentity.authenticated('test-account'),
      errorCode: 'startup_failed',
    );
  }

  @override
  Future<bool> retryFailedOperation() async {
    retryCalls++;
    return canRetry;
  }
}

String get _exportStarted =>
    'event=${LogEvents.settingsDiagnosticLogsExportStarted.id}';

List<String> _sessionLogs() {
  final logs = <String>[];
  AppLogger.instance.installSessionSink(logs.add);
  addTearDown(AppLogger.instance.clearSessionSink);
  return logs;
}

/// Records what Flutter tells the platform, as a running (resumed) app does.
List<MethodCall> _recordPlatformCalls(WidgetTester tester) {
  final calls = <MethodCall>[];
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
    calls.add(call);
    return null;
  });
  addTearDown(
    () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
  );
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  return calls;
}

/// The last answer Flutter gave Android about who handles system Back.
Object? _frameworkHandlesBack(List<MethodCall> calls) => calls
    .lastWhere(
      (call) => call.method == 'SystemNavigator.setFrameworkHandlesBack',
    )
    .arguments;

int _appCloses(List<MethodCall> calls) =>
    calls.where((call) => call.method == 'SystemNavigator.pop').length;

/// Delivers one step of an Android predictive Back gesture.
Future<void> _sendBackGesture(WidgetTester tester, String method) =>
    tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      SystemChannels.backGesture.name,
      SystemChannels.backGesture.codec.encodeMethodCall(
        MethodCall(method, const {
          'touchOffset': [5.0, 300.0],
          'progress': 0.0,
          'swipeEdge': 0,
        }),
      ),
      null,
    );

/// The error branch inside the app's `MaterialApp.router` hierarchy.
Future<LocalDataBoundaryRouterHarness> _pumpRouterErrorBoundary(
  WidgetTester tester,
) async {
  PlatformUI.debugIsDesktopOverride = true;
  addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
  final harness = LocalDataBoundaryRouterHarness(isError: true);
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    harness.dispose();
  });
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        localDataPartitionControllerProvider.overrideWith(
          _RetryTrackingController.new,
        ),
      ],
      child: harness.app(),
    ),
  );
  await tester.pumpAndSettle();
  return harness;
}

void main() {
  setUp(
    () => PackageInfo.setMockInitialValues(
      appName: 'UnboundChat',
      packageName: 'test.unboundchat',
      version: '1.5.198',
      buildNumber: '583',
      buildSignature: '',
    ),
  );
  testWidgets('error boundary retry invokes preserved controller operation', (
    tester,
  ) async {
    late _RetryTrackingController controller;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          localDataPartitionControllerProvider.overrideWith(
            () => controller = _RetryTrackingController(),
          ),
        ],
        child: const MaterialApp(
          localizationsDelegates: [
            AppLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          supportedLocales: [Locale('en')],
          home: Scaffold(body: LocalDataBoundary(isError: true)),
        ),
      ),
    );

    await tester.tap(find.text('Try again'));
    await tester.pump();

    expect(controller.retryCalls, 1);
  });
  testWidgets('retired sign-in cutover shows retry, not a bare spinner', (
    tester,
  ) async {
    final hooks = _GatedHooks();
    final account = LocalDataIdentity.authenticated('test-account');
    final container = ProviderContainer(
      overrides: [
        localDataIdentityPersistenceProvider.overrideWithValue(
          _MemoryIdentity()..value = account,
        ),
        localDataSyncConfirmationPersistenceProvider.overrideWithValue(
          _NoConfirmation(),
        ),
        localDataPartitionHooksProvider.overrideWithValue(hooks),
      ],
    );
    addTearDown(container.dispose);
    await tester.runAsync(
      () =>
          container.read(localDataIdentityProvider.notifier).activate(account),
    );
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          // The same root decision app.dart makes for a non-ready partition.
          home: Scaffold(
            body: Consumer(
              builder: (context, ref, _) {
                final partition = ref.watch(
                  localDataPartitionControllerProvider,
                );
                if (partition.isReady) return const Text('partition-ready');
                return LocalDataBoundary(
                  isError: partition.status == LocalDataPartitionStatus.error,
                );
              },
            ),
          ),
        ),
      ),
    );
    var current = true;
    final retired = container
        .read(localDataPartitionControllerProvider.notifier)
        .switchTo(const LocalDataIdentity.guest(), isCurrent: () => current);
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    current = false;
    hooks.release.complete();
    await tester.pump();
    expect((await retired).isReady, isFalse);
    await tester.pumpAndSettle();
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text('Try again'), findsOneWidget);
    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();
    expect(find.text('partition-ready'), findsOneWidget);
    expect(hooks.rebuilds, [account]);
  });
  testWidgets(
    'missing retry operation shows escalation immediately and logs it',
    (tester) async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            localDataPartitionControllerProvider.overrideWith(
              () => _RetryTrackingController()..canRetry = false,
            ),
          ],
          child: const MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(body: LocalDataBoundary(isError: true)),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Try again'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Restart your device'), findsOneWidget);
      expect(
        logs,
        contains(
          allOf(
            contains('event=ui.startup_retry.blocked'),
            contains('errorCode=startup_retry_unavailable'),
          ),
        ),
      );
    },
  );
  testWidgets('router app opens the error boundary log dialog and cancels', (
    tester,
  ) async {
    final logs = _sessionLogs();
    final harness = await _pumpRouterErrorBoundary(tester);

    await harness.openLogExport(tester);
    await harness.cancelLogExport(tester);

    expect(logs, isNot(contains(contains(_exportStarted))));
  });
  testWidgets('partition ready retires the open boundary log dialog', (
    tester,
  ) async {
    final logs = _sessionLogs();
    final platformCalls = _recordPlatformCalls(tester);
    final harness = await _pumpRouterErrorBoundary(tester);
    await harness.openLogExport(tester);
    final l10n = harness.l10n(tester);

    harness.ready.value = true;
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.byType(LocalDataBoundary), findsNothing);
    expect(find.text(l10n.exportLogs), findsNothing);
    expect(find.text('routed-content'), findsOneWidget);
    expect(harness.routedBuilds, greaterThan(0));
    expect(logs, isNot(contains(contains(_exportStarted))));
    // The retired dialog no longer claims system Back.
    expect(_frameworkHandlesBack(platformCalls), isFalse);
  });
  testWidgets('system Back closes the boundary log dialog, not the app', (
    tester,
  ) async {
    final logs = _sessionLogs();
    final platformCalls = _recordPlatformCalls(tester);
    final harness = await _pumpRouterErrorBoundary(tester);
    await harness.openLogExport(tester);
    // With predictive back, Android sends Back to Flutter only after this.
    expect(_frameworkHandlesBack(platformCalls), isTrue);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    harness.expectDialogClosed(tester);
    expect(_appCloses(platformCalls), 0);
    expect(logs, isNot(contains(contains(_exportStarted))));

    // Without a dialog, Back is left to the system and still closes the app.
    expect(_frameworkHandlesBack(platformCalls), isFalse);
    await tester.binding.handlePopRoute();
    expect(_appCloses(platformCalls), 1);
  });
  testWidgets('predictive Back gesture cancels or closes the log dialog', (
    tester,
  ) async {
    final platformCalls = _recordPlatformCalls(tester);
    final harness = await _pumpRouterErrorBoundary(tester);
    await harness.openLogExport(tester);
    final l10n = harness.l10n(tester);

    await _sendBackGesture(tester, 'startBackGesture');
    await _sendBackGesture(tester, 'cancelBackGesture');
    await tester.pumpAndSettle();
    expect(find.text(l10n.exportLogs), findsOneWidget);

    await _sendBackGesture(tester, 'startBackGesture');
    await _sendBackGesture(tester, 'commitBackGesture');
    await tester.pumpAndSettle();
    harness.expectDialogClosed(tester);
    expect(_appCloses(platformCalls), 0);
  });
}
