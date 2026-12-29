// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'package:unboundchat/features/settings/presentation/widgets/dialog_primitives.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sections/about_section.dart';
import 'package:unboundchat/services/update/app_update_service.dart';
import 'package:unboundchat/services/update/play_update_port.dart';
import 'package:unboundchat/services/update/update_provider.dart';

import 'test_app.dart';
import 'update_manifest_adapter.dart';

class LeasedPlayStore implements LeasedUpdatePort {
  int checks = 0;
  int restarts = 0;
  int reconciliations = 0;
  int version = 2;
  bool immediate = false;
  bool refuseWithoutFreshDownload = false;
  bool freshDownload = false;
  bool availabilityKnown = true;
  Future<PlatformResult<StoreUpdateOperation?>>? pendingStatus;
  StoreUpdateOperation? sample;
  final selections = <String>[];
  final continuations = <String>[];
  final consent = Completer<PlatformResult<StoreUpdateOperation>>();
  final completion = Completer<PlatformResult<StoreUpdateOperation>>();

  StoreUpdateOperation work(
    StoreUpdatePhase phase, {
    String id = '1',
    int completionAttempt = 0,
    bool completionFailed = false,
  }) => StoreUpdateOperation(
    id: id,
    immediate: immediate,
    phase: phase,
    versionCode: 2,
    completionAttempt: completionAttempt,
    completionFailed: completionFailed,
  );

  @override
  bool get supported => true;

  @override
  Future<PlatformResult<StoreUpdate>> check() async => PlatformResult.ok(
    StoreUpdate(
      available: availabilityKnown,
      availabilityKnown: availabilityKnown,
      flexibleAllowed: !immediate,
      immediateAllowed: immediate,
      priority: immediate ? 4 : 0,
      downloaded: sample?.phase == StoreUpdatePhase.downloaded,
      versionCode: version,
      operation: sample,
      lease: '${++checks}',
    ),
  );

  @override
  Future<PlatformResult<StoreUpdateOperation>> launch(
    String lease, {
    required bool immediate,
  }) {
    selections.add(lease);
    if (immediate && selections.length == 1) {
      sample = work(StoreUpdatePhase.consentPending);
      return consent.future;
    }
    return Future.value(
      PlatformResult.ok(sample = work(StoreUpdatePhase.declined)),
    );
  }

  @override
  Future<PlatformResult<StoreUpdateReconciliation>> reconcile({
    String? continuation,
  }) async {
    reconciliations++;
    if (continuation == null && pendingStatus != null) {
      final result = await pendingStatus!;
      return PlatformResult.ok(
        StoreUpdateReconciliation(
          status: result.status,
          operation: result.value,
        ),
      );
    }
    if (continuation != null) {
      continuations.add(continuation);
      sample = work(StoreUpdatePhase.immediate);
    }
    return PlatformResult.ok(
      StoreUpdateReconciliation(
        status: availabilityKnown || sample != null
            ? PlatformStatus.ok
            : PlatformStatus.unavailable,
        operation: sample,
      ),
    );
  }

  @override
  Future<PlatformResult<StoreUpdateOperation>> restart(String operation) async {
    if (refuseWithoutFreshDownload && !freshDownload) {
      return const PlatformResult.withStatus(PlatformStatus.unavailable);
    }
    restarts++;
    if (restarts == 1) return completion.future;
    return PlatformResult.ok(
      sample = work(StoreUpdatePhase.installing, completionAttempt: restarts),
    );
  }

  @override
  Future<PlatformResult<StoreUpdateOperation>> observe(
    String operation,
  ) async => PlatformResult.ok(sample);

  @override
  Future<PlatformResult<StoreUpdateOutcome>> start({required bool immediate}) =>
      throw StateError('unleased consent');

  @override
  Future<PlatformResult<void>> complete() =>
      throw StateError('unleased restart');
}

class HeldStore extends LeasedPlayStore {
  HeldStore() {
    availabilityKnown = false;
  }

  int selectionDispatches = 0;
  final selection = Completer<PlatformResult<StoreUpdate>>();
  final mountStatuses =
      <Completer<PlatformResult<StoreUpdateReconciliation>>>[];

  @override
  Future<PlatformResult<StoreUpdate>> check() {
    selectionDispatches++;
    return selectionDispatches == 1 ? super.check() : selection.future;
  }

  @override
  Future<PlatformResult<StoreUpdateReconciliation>> reconcile({
    String? continuation,
  }) {
    if (continuation != null || mountStatuses.isEmpty) {
      return super.reconcile(continuation: continuation);
    }
    return mountStatuses[reconciliations++].future;
  }

  void replyWithKnownNegative() {
    selection.complete(
      const PlatformResult.ok(
        StoreUpdate(
          available: false,
          availabilityKnown: true,
          inProgress: false,
          flexibleAllowed: false,
          immediateAllowed: false,
          priority: 0,
          downloaded: false,
          versionCode: 3,
        ),
      ),
    );
  }
}

Future<ProviderContainer> mountAboutWithFallback(
  WidgetTester tester,
  HeldStore store,
) async {
  final service = AppUpdateService(
    dio: Dio()..httpClientAdapter = UpdateManifestAdapter(),
    playUpdates: NativePlayUpdatePort(updates: store),
    isAndroid: () => true,
    isWindows: () => false,
    isDirectAndroid: () => false,
  );
  await tester.pumpWidget(
    createTestApp(
      overrides: [appUpdateServiceProvider.overrideWithValue(service)],
      child: const Scaffold(body: CheckForUpdatesTile()),
    ),
  );
  final container = ProviderScope.containerOf(
    tester.element(find.byType(CheckForUpdatesTile)),
  );
  final initial = container
      .read(updateNotifierProvider.notifier)
      .checkForUpdates();
  await tester.pumpAndSettle();
  expect(container.read(updateNotifierProvider).isChecking, isFalse);
  await initial;
  final fallback = container.read(updateNotifierProvider).lastResult;
  expect(fallback?.updateAvailable, isTrue);
  expect(fallback?.playAction, isNull);
  expect(fallback?.playStatusUnknown, isTrue);
  expect(fallback?.updateInfo?.version, '1.1.0');
  expect(store.selectionDispatches, 1);
  final preferences = await SharedPreferences.getInstance();
  expect(
    await preferences.setInt(
      'last_update_check',
      DateTime.now().subtract(const Duration(hours: 2)).millisecondsSinceEpoch,
    ),
    isTrue,
  );
  return container;
}

Future<TransitionRoute<dynamic>> openCachedAboutOffer(
  WidgetTester tester, {
  String title = 'Version 1.1.0 Available',
}) async {
  await tester.tap(find.byType(CheckForUpdatesTile));
  // The About tile animates while a check is held.
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  return ModalRoute.of(tester.element(offerDialog(title)))!;
}

Finder offerDialog(String title) => find.byWidgetPredicate(
  (widget) => widget is AppDialog && widget.title == title,
);

/// Reuses the held Play job and cached About route in the stamp suite.
class HeldPlayAboutFixture extends HeldStore {
  Future<ProviderContainer> mount(WidgetTester tester) =>
      mountAboutWithFallback(tester, this);

  Future<TransitionRoute<dynamic>> openOffer(WidgetTester tester) =>
      openCachedAboutOffer(tester);
}

/// Builds the Android service with in-memory manifest and Play inputs.
AppUpdateService createAndroidUpdateService(
  LeasedUpdatePort store,
  UpdateManifestAdapter manifest,
) => AppUpdateService(
  dio: Dio()..httpClientAdapter = manifest,
  playUpdates: NativePlayUpdatePort(updates: store),
  isAndroid: () => true,
  isWindows: () => false,
  isDirectAndroid: () => false,
);
