// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/navigation/update_flow_admission.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sections/about_section.dart';
import 'package:unboundchat/features/settings/presentation/widgets/update_dialog.dart';
import 'package:unboundchat/services/update/app_update_service.dart';
import 'package:unboundchat/services/update/play_update_port.dart';
import 'package:unboundchat/services/update/update_info.dart';
import 'package:unboundchat/services/update/update_provider.dart';

import '../../helpers/test_app.dart';
import '../../helpers/update_manifest_adapter.dart';
import '../../helpers/update_return_fixtures.dart';

typedef _Store = LeasedPlayStore;

class _Open extends ConsumerWidget {
  const _Open({this.force = true});

  final bool force;

  @override
  Widget build(BuildContext context, WidgetRef ref) => Scaffold(
    body: TextButton(
      onPressed: () async {
        await ref
            .read(updateNotifierProvider.notifier)
            .checkForUpdates(force: force);
        if (context.mounted) showUpdateDialog(context, ref);
      },
      child: const Text('Open'),
    ),
  );
}

void main() {
  setUp(() {
    initTestPreferences();
    PackageInfo.setMockInitialValues(
      appName: 'UnboundChat',
      packageName: 'com.marko.unboundchat',
      version: '1.0.0',
      buildNumber: '1',
      buildSignature: '',
      installerStore: 'com.android.vending',
    );
  });

  Future<void> open(
    WidgetTester tester,
    _Store store, {
    bool force = true,
  }) async {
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
        child: _Open(force: force),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
  }

  UpdateNotifier notifier(WidgetTester tester) => ProviderScope.containerOf(
    tester.element(find.byType(_Open)),
  ).read(updateNotifierProvider.notifier);

  Future<void> resume(WidgetTester tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
  }

  testWidgets('replacement_requires_a_new_tap_on_the_latest_offer', (
    tester,
  ) async {
    final store = _Store();
    await open(tester, store);
    await tester.pump(const Duration(minutes: 16));
    store.version = 3;
    await tester.tap(find.text('Download & Install'));
    await tester.pumpAndSettle();
    expect(store.selections, isEmpty);
    await tester.tap(find.text('Download & Install'));
    await tester.pumpAndSettle();
    expect(store.selections, ['3']);
  });

  testWidgets(
    'cold automatic lookup adopts downloaded work inside the offer floor',
    (tester) async {
      SharedPreferences.setMockInitialValues({
        'last_update_check': DateTime.now().millisecondsSinceEpoch,
      });
      final store = _Store();
      store.sample = store.work(StoreUpdatePhase.downloaded);
      await open(tester, store, force: false);
      expect(find.text('Restart to update'), findsWidgets);
      expect(store.checks, 0);
      expect(store.reconciliations, 2);
    },
  );

  testWidgets('pre-dispatch restart timeout allows retry after attempt zero', (
    tester,
  ) async {
    final store = _Store();
    store.sample = store.work(StoreUpdatePhase.downloaded);
    await open(tester, store);
    final retry = notifier(tester);
    final initial = retry.startPlayUpdate();
    await tester.pump();
    await tester.pump(const Duration(seconds: 16));
    await initial;
    await resume(tester);
    await retry.startPlayUpdate();
    expect(store.restarts, 2);
  });

  testWidgets('foreground return drains after a held timeout status read', (
    tester,
  ) async {
    final store = _Store()..immediate = true;
    await open(tester, store);
    await tester.tap(find.text('Download & Install'));
    await tester.pump();
    final read = Completer<PlatformResult<StoreUpdateOperation?>>();
    store.pendingStatus = read.future;
    await tester.pump(const Duration(seconds: 60));
    expect(store.reconciliations, 1);
    await resume(tester);
    expect(store.continuations, isEmpty);
    store.pendingStatus = null;
    read.complete(PlatformResult.ok(store.sample));
    await tester.pumpAndSettle();
    expect(store.continuations, ['1']);
  });

  testWidgets(
    'a replacement dialog recovers after an initially unknown status',
    (tester) async {
      final store = _Store();
      store.sample = store.work(StoreUpdatePhase.downloaded);
      await open(tester, store);
      final first = notifier(tester).startPlayUpdate();
      await tester.pump();
      expect(store.restarts, 1);
      await tester.pumpWidget(const SizedBox.shrink());

      store.sample = null;
      store.refuseWithoutFreshDownload = true;
      store.availabilityKnown = false;
      await open(tester, store);
      expect(store.restarts, 1);
      store.completion.complete(
        PlatformResult.ok(
          store.work(
            StoreUpdatePhase.failed,
            completionAttempt: 1,
            completionFailed: true,
          ),
        ),
      );
      await first;
      store.sample = store.work(
        StoreUpdatePhase.downloaded,
        completionAttempt: 1,
        completionFailed: true,
      );
      store.freshDownload = true;
      await resume(tester);
      expect(find.text('Restart to update'), findsWidgets);
      await notifier(tester).startPlayUpdate();
      expect(store.restarts, 2);
    },
  );

  testWidgets('remind me later closes only the Play dialog', (tester) async {
    await open(tester, _Store());
    await tester.tap(find.text('Remind Me Later'));
    await tester.pumpAndSettle();
    expect(find.byType(_Open), findsOneWidget);
    expect(find.text('Download & Install'), findsNothing);
  });

  testWidgets('play_decline_allows_fresh_selection_and_second_start', (
    tester,
  ) async {
    final store = _Store();
    await open(tester, store);
    await resume(tester);
    expect(store.reconciliations, 0);
    for (var attempt = 0; attempt < 2; attempt++) {
      await tester.tap(find.text('Download & Install'));
      await tester.pumpAndSettle();
    }
    expect(store.selections, ['2', '3']);
    await resume(tester);
    expect(store.reconciliations, 0);
    expect(find.text('Download & Install'), findsOneWidget);
  });

  for (final success in [true, false]) {
    testWidgets(
      'downloaded_work_is_adopted_and_late_restart_settles_once success=$success',
      (tester) async {
        final store = _Store()
          ..sample = const StoreUpdateOperation(
            id: '1',
            immediate: false,
            phase: StoreUpdatePhase.downloaded,
            versionCode: 2,
          );
        await open(tester, store);
        final controller = notifier(tester);
        final restart = controller.startPlayUpdate();
        await tester.pump();
        expect(store.restarts, 1);
        await tester.pump(const Duration(seconds: 16));
        await restart;
        final phase = success
            ? StoreUpdatePhase.installing
            : StoreUpdatePhase.failed;
        store.completion.complete(
          PlatformResult.ok(
            store.work(phase, completionAttempt: 1, completionFailed: !success),
          ),
        );
        if (success) {
          store.sample = store.work(phase, completionAttempt: 1);
          await resume(tester);
        }
        // A failed task and fresh status can already be combined by native
        // before the caller sees its next sample.
        store.sample = store.work(
          StoreUpdatePhase.downloaded,
          completionAttempt: 1,
          completionFailed: !success,
        );
        await resume(tester);
        final retry = controller.startPlayUpdate();
        await tester.pump();
        await retry;
        expect(store.restarts, success ? 1 : 2);
        expect(store.selections, isEmpty);
      },
    );
  }

  testWidgets('immediate_resume_reuses_operation_while_initial_reply_is_held', (
    tester,
  ) async {
    final store = _Store()..immediate = true;
    await open(tester, store);
    await tester.tap(find.text('Download & Install'));
    await tester.pump();
    expect(store.selections, ['2']);
    await resume(tester);
    expect(store.continuations, ['1']);
    await tester.pump(const Duration(seconds: 61));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    final controller = notifier(tester);
    await controller.startPlayUpdate();
    expect(store.continuations, ['1']);
    expect(store.selections, ['2']);
    store.sample = store.work(StoreUpdatePhase.declined);
    store.consent.complete(PlatformResult.ok(store.sample));
    await resume(tester);
    final retry = controller.startPlayUpdate();
    await tester.pump();
    await retry;
    expect(store.selections, ['2', '3']);
  });

  testWidgets('checking route remains live through cover and exit', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(overrides: [], child: const Scaffold()),
    );
    final context = tester.element(find.byType(Scaffold));
    final navigator = Navigator.of(context);
    final admission = ProviderScope.containerOf(
      context,
    ).read(updateFlowAdmissionProvider);
    late TransitionRoute<dynamic> checking;
    final dialog = showUpdateCheckingDialog(
      context,
      onRouteCreated: (route) {
        checking = route as TransitionRoute<dynamic>;
        expect(route.navigator, isNull);
        expect(admission.hasLiveUpdateRoute, isTrue);
      },
    );
    await tester.pump();
    await tester.pump(checking.transitionDuration);

    final cover = MaterialPageRoute<void>(builder: (_) => const Scaffold());
    unawaited(navigator.push(cover));
    await tester.pump();
    await tester.pump(cover.transitionDuration);
    expect(checking.isCurrent, isFalse);
    expect(admission.hasLiveUpdateRoute, isTrue);

    navigator.pop();
    await tester.pump();
    await tester.pump(cover.reverseTransitionDuration);
    expect(checking.isCurrent, isTrue);
    navigator.pop();
    await tester.pump();
    await dialog;
    expect(checking.animation!.status, AnimationStatus.reverse);
    expect(find.text('Checking...'), findsOneWidget);
    expect(admission.hasLiveUpdateRoute, isTrue);
    await tester.pump(checking.reverseTransitionDuration);
    // The animation endpoint and overlay unmount can land on later frames.
    await tester.pumpAndSettle();
    expect(admission.hasLiveUpdateRoute, isFalse);
  });

  testWidgets('removing the offer retires only its registered route', (
    tester,
  ) async {
    await open(tester, _Store());
    final host = tester.element(find.byType(_Open, skipOffstage: false));
    final admission = ProviderScope.containerOf(
      host,
    ).read(updateFlowAdmissionProvider);
    final offer = ModalRoute.of(
      tester.element(find.text('Download & Install')),
    )!;
    expect(admission.hasLiveUpdateRoute, isTrue);

    late TransitionRoute<dynamic> checking;
    unawaited(
      showUpdateCheckingDialog(
        host,
        onRouteCreated: (route) => checking = route as TransitionRoute<dynamic>,
      ),
    );
    await tester.pump();
    await tester.pump(checking.transitionDuration);
    expect(offer.isCurrent, isFalse);
    offer.navigator!.removeRoute(offer);
    await tester.pump();
    await tester.pump();
    expect(admission.hasLiveUpdateRoute, isTrue);

    checking.navigator!.removeRoute(checking);
    await tester.pumpAndSettle();
    expect(admission.hasLiveUpdateRoute, isFalse);
  });

  testWidgets('a synchronous push failure unwinds route registration', (
    tester,
  ) async {
    final observer = _PushObserver();
    await tester.pumpWidget(
      createTestApp(
        overrides: [],
        child: const Scaffold(),
        navigatorObservers: [observer],
      ),
    );
    final context = tester.element(find.byType(Scaffold));
    final admission = ProviderScope.containerOf(
      context,
    ).read(updateFlowAdmissionProvider);
    observer.onPush = () {
      // A nested push from didPush reaches Navigator while it is locked.
      expect(
        () => showUpdateCheckingDialog(
          context,
          onRouteCreated: (_) => expect(admission.hasLiveUpdateRoute, isTrue),
        ),
        throwsAssertionError,
      );
      expect(admission.hasLiveUpdateRoute, isFalse);
    };
    unawaited(
      Navigator.of(
        context,
      ).push(MaterialPageRoute<void>(builder: (_) => const Scaffold())),
    );
    await tester.pumpAndSettle();
  });

  testWidgets('tearing down the navigator retires its update offer', (
    tester,
  ) async {
    await open(tester, _Store());
    final host = tester.element(find.byType(_Open, skipOffstage: false));
    final admission = ProviderScope.containerOf(
      host,
    ).read(updateFlowAdmissionProvider);
    expect(admission.hasLiveUpdateRoute, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(admission.hasLiveUpdateRoute, isFalse);
  });

  _automaticSettlementTests();
  _automaticServiceGuards();
  _observationPreservationTests();
  _invocationObservationTests();
}

class _PushObserver extends NavigatorObserver {
  VoidCallback? onPush;

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      onPush?.call();
}

void _automaticSettlementTests() {
  testWidgets('a known automatic negative leaves the cached About offer open', (
    tester,
  ) async {
    final store = HeldStore();
    final container = await mountAboutWithFallback(tester, store);
    final fallback = container.read(updateNotifierProvider).lastResult;
    final original = await openCachedAboutOffer(tester);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(original.navigator, isNull);
    expect(container.read(updateNotifierProvider).lastResult, same(fallback));

    final automatic = container
        .read(updateNotifierProvider.notifier)
        .checkForUpdates();
    await tester.pump();
    expect(store.selectionDispatches, 2);
    expect(container.read(updateNotifierProvider).isChecking, isTrue);
    final reopened = await openCachedAboutOffer(tester);
    expect(reopened, isNot(same(original)));
    expect(reopened.isCurrent, isTrue);
    expect(store.selectionDispatches, 2);

    store.replyWithKnownNegative();
    await tester.pumpAndSettle();
    expect(container.read(updateNotifierProvider).isChecking, isFalse);
    await automatic;

    final settled = container.read(updateNotifierProvider);
    expect(settled.lastResult, same(fallback));
    expect(reopened.isCurrent, isTrue);
    expect(offerDialog('Version 1.1.0 Available'), findsOneWidget);
    expect(store.selections, isEmpty);
    expect(store.restarts, 0);
  });

  testWidgets('a late status can restore the About offer before a negative', (
    tester,
  ) async {
    final oldMount = Completer<PlatformResult<StoreUpdateReconciliation>>();
    final aboutMount = Completer<PlatformResult<StoreUpdateReconciliation>>();
    final store = HeldStore()..mountStatuses.addAll([oldMount, aboutMount]);
    final container = await mountAboutWithFallback(tester, store);
    final original = await openCachedAboutOffer(tester);
    expect(store.reconciliations, 1);
    await tester.tap(find.text('Remind Me Later'));
    await tester.pumpAndSettle();
    expect(original.navigator, isNull);
    final dismissed = container.read(updateNotifierProvider);
    expect(dismissed.lastResult, isNotNull);
    expect(dismissed.hasUpdate, isFalse);
    expect(dismissed.playAction, isNull);

    final automatic = container
        .read(updateNotifierProvider.notifier)
        .checkForUpdates();
    await tester.pump();
    expect(store.selectionDispatches, 2);
    expect(container.read(updateNotifierProvider).isChecking, isTrue);

    final failedWork = store.work(
      StoreUpdatePhase.failed,
      completionAttempt: 1,
      completionFailed: true,
    );
    oldMount.complete(
      PlatformResult.ok(
        StoreUpdateReconciliation(
          status: PlatformStatus.unavailable,
          operation: failedWork,
        ),
      ),
    );
    await tester.pump();
    final restored = container.read(updateNotifierProvider);
    expect(restored.hasUpdate, isTrue);
    expect(restored.playAction, PlayUpdateAction.restart);
    expect(restored.lastResult?.playOperation, same(failedWork));

    final reopened = await openCachedAboutOffer(
      tester,
      title: 'Restart to update',
    );
    expect(reopened.isCurrent, isTrue);
    expect(store.reconciliations, 2);
    expect(store.selectionDispatches, 2);

    try {
      store.replyWithKnownNegative();
      await tester.pumpAndSettle();
      expect(container.read(updateNotifierProvider).isChecking, isFalse);
      await automatic;
      final settled = container.read(updateNotifierProvider);
      final keptRoute = reopened.isCurrent;
      final visibleOffers = offerDialog('Restart to update').evaluate().length;
      expect(aboutMount.isCompleted, isFalse);
      expect(settled.lastResult, same(restored.lastResult));
      expect(settled.error, restored.error);
      expect(keptRoute, isTrue);
      expect(visibleOffers, 1);
      expect(store.selections, isEmpty);
      expect(store.restarts, 0);
    } finally {
      aboutMount.complete(
        const PlatformResult.ok(
          StoreUpdateReconciliation(status: PlatformStatus.unavailable),
        ),
      );
      await tester.pumpAndSettle();
    }
  });
}

class _CachedOfferNotifier extends UpdateNotifier {
  _CachedOfferNotifier(this.offer);

  final UpdateCheckResult offer;

  @override
  UpdateState build() => super.build().copyWith(lastResult: offer);
}

void _automaticServiceGuards() {
  testWidgets('a successor still drops a shared reply after the old waiter', (
    tester,
  ) async {
    final store = HeldStore();
    final service = createAndroidUpdateService(store, UpdateManifestAdapter());
    final initial = service.checkForUpdates();
    await tester.pump(Duration.zero);
    final fallback = await initial;
    expect(fallback.updateAvailable, isTrue);
    expect(fallback.playAction, isNull);

    await tester.pumpWidget(
      createTestApp(
        overrides: [
          appUpdateServiceProvider.overrideWithValue(service),
          updateNotifierProvider.overrideWith(
            () => _CachedOfferNotifier(fallback),
          ),
        ],
        child: const Scaffold(body: CheckForUpdatesTile()),
      ),
    );
    final container = ProviderScope.containerOf(
      tester.element(find.byType(CheckForUpdatesTile)),
    );
    final settlements = <String>[];
    final old = container
        .read(updateNotifierProvider.notifier)
        .checkForUpdates()
        .then((_) => settlements.add('old'));
    await tester.pump(Duration.zero);
    expect(store.selectionDispatches, 2);

    container.invalidate(updateNotifierProvider);
    final successor = container
        .read(updateNotifierProvider.notifier)
        .checkForUpdates()
        .then((_) => settlements.add('successor'));
    await tester.pump(Duration.zero);
    expect(store.selectionDispatches, 2);
    expect(settlements, isEmpty);

    final route = await openCachedAboutOffer(tester);
    final states = <UpdateState>[];
    final subscription = container.listen(updateNotifierProvider, (_, state) {
      states.add(state);
    });
    addTearDown(subscription.close);
    expect(container.read(updateNotifierProvider).isChecking, isTrue);
    expect(route.isCurrent, isTrue);
    store.replyWithKnownNegative();
    await tester.pumpAndSettle();
    expect(settlements, ['old', 'successor']);
    await old;
    await successor;

    expect(states, hasLength(1));
    expect(states.single.isChecking, isFalse);
    expect(states.single.lastResult, same(fallback));
    expect(states.single.error, isNull);
    expect(route.isCurrent, isTrue);
    expect(offerDialog('Version 1.1.0 Available'), findsOneWidget);
    expect(store.selectionDispatches, 2);
  });

  for (final installer in <String?>[null, 'com.example.other.store']) {
    testWidgets(
      'Android with ${installer ?? 'no installer'} publishes a legacy offer',
      (tester) async {
        PackageInfo.setMockInitialValues(
          appName: 'UnboundChat',
          packageName: 'com.marko.unboundchat',
          version: '1.0.0',
          buildNumber: '1',
          buildSignature: '',
          installerStore: installer,
        );
        final store = _Store();
        final reply = Completer<ResponseBody>();
        final manifest = UpdateManifestAdapter()
          ..pendingResponse = reply.future;
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              appUpdateServiceProvider.overrideWithValue(
                createAndroidUpdateService(store, manifest),
              ),
            ],
            child: const Scaffold(body: CheckForUpdatesTile()),
          ),
        );
        final context = tester.element(find.byType(CheckForUpdatesTile));
        final container = ProviderScope.containerOf(context);
        final automatic = container
            .read(updateNotifierProvider.notifier)
            .checkForUpdates();
        await tester.pump(Duration.zero);
        expect(manifest.requests, 1);
        expect(container.read(updateNotifierProvider).isChecking, isTrue);
        late Route<dynamic> checking;
        final dialog = showUpdateCheckingDialog(
          context,
          onRouteCreated: (route) => checking = route,
        );
        await tester.pump(Duration.zero);
        expect(checking.isCurrent, isTrue);

        reply.complete(
          ResponseBody.fromString(
            '{"version":"1.1.0","build_number":2,'
            '"download_url":"https://unboundchat.net/download"}',
            200,
          ),
        );
        await tester.pump(Duration.zero);
        final result = container.read(updateNotifierProvider);
        expect(result.isChecking, isFalse);
        await automatic;
        expect(result.hasUpdate, isTrue);
        expect(result.isForced, isFalse);
        expect(result.currentVersion, '1.0.0');
        expect(result.currentBuildNumber, 1);
        expect(result.lastResult?.latestBuildCode, 2);
        expect(result.updateInfo?.version, '1.1.0');
        expect(result.playAction, isNull);
        expect(result.lastResult?.playStatusUnknown, isFalse);
        expect(result.error, isNull);
        expect(checking.isCurrent, isTrue);
        expect(store.checks, 0);
        expect(store.reconciliations, 0);
        expect(store.selections, isEmpty);
        expect(store.restarts, 0);

        checking.navigator!.pop();
        await tester.pumpAndSettle();
        await dialog;
      },
    );
  }
}

class _ObservationStore extends _Store {
  _ObservationStore(this.reply);

  final StoreUpdate reply;

  @override
  Future<PlatformResult<StoreUpdate>> check() async {
    checks++;
    return PlatformResult.ok(reply);
  }
}

Future<ProviderContainer> _mountObservationAbout(
  WidgetTester tester,
  _Store store, {
  UpdateManifestAdapter? manifest,
}) async {
  await tester.pumpWidget(
    createTestApp(
      overrides: [
        appUpdateServiceProvider.overrideWithValue(
          createAndroidUpdateService(
            store,
            manifest ?? UpdateManifestAdapter(),
          ),
        ),
      ],
      child: const Scaffold(body: CheckForUpdatesTile()),
    ),
  );
  return ProviderScope.containerOf(
    tester.element(find.byType(CheckForUpdatesTile)),
  );
}

_ObservationStore _versionlessStore() => _ObservationStore(
  const StoreUpdate(
    available: true,
    flexibleAllowed: true,
    immediateAllowed: false,
    downloaded: false,
    lease: '1',
  ),
);

void _observationPreservationTests() {
  testWidgets('About force publishes through its own checking route', (
    tester,
  ) async {
    final response = Completer<ResponseBody>();
    final manifest = UpdateManifestAdapter()..pendingResponse = response.future;
    final store = _Store();
    final container = await _mountObservationAbout(
      tester,
      store,
      manifest: manifest,
    );
    final admission = container.read(updateFlowAdmissionProvider);

    await tester.tap(find.byType(CheckForUpdatesTile));
    await tester.pump(Duration.zero);
    expect(admission.hasLiveUpdateRoute, isTrue);
    expect(container.read(updateNotifierProvider).isChecking, isTrue);
    expect(manifest.requests, 1);

    response.complete(
      ResponseBody.fromString(
        '{"version":"1.1.0","build_number":2,'
        '"download_url":"https://unboundchat.net/download"}',
        200,
      ),
    );
    await tester.pumpAndSettle();
    final published = container.read(updateNotifierProvider);
    expect(published.isChecking, isFalse);
    expect(published.lastResult?.latestBuildCode, 2);
    expect(published.playAction, PlayUpdateAction.flexible);
    expect(offerDialog('Update Available'), findsOneWidget);
    expect(store.checks, 1);
    expect(store.selections, isEmpty);

    await tester.tap(find.text('Remind Me Later'));
    await tester.pumpAndSettle();
    expect(container.read(updateNotifierProvider).hasUpdate, isFalse);
    expect(admission.hasLiveUpdateRoute, isFalse);
    expect(store.selections, isEmpty);
  });

  testWidgets('About can open the cached versionless Play offer', (
    tester,
  ) async {
    final store = _versionlessStore();
    final container = await _mountObservationAbout(tester, store);
    final checking = container
        .read(updateNotifierProvider.notifier)
        .checkForUpdates();
    await tester.pump(Duration.zero);
    await checking;

    final offer = container.read(updateNotifierProvider).lastResult!;
    expect(offer.updateAvailable, isTrue);
    expect(offer.updateInfo!.hasReleaseVersion, isFalse);
    expect(offer.latestBuildCode, isNull);
    expect(offer.playAction, PlayUpdateAction.flexible);
    expect(
      await openCachedAboutOffer(tester, title: 'Update Available'),
      isNotNull,
    );
    expect(container.read(updateNotifierProvider).lastResult, same(offer));
    expect(store.checks, 1);
    expect(store.selections, isEmpty);
  });
}

void _invocationObservationTests() {
  testWidgets('observes its exact versionless offer only once', (tester) async {
    final store = _versionlessStore();
    final container = await _mountObservationAbout(tester, store);
    final notifier = container.read(updateNotifierProvider.notifier);
    final observation = UpdateReturnObservation(notifier);
    addTearDown(observation.discard);

    final checking = observation.run(notifier.checkForUpdates);
    await tester.pump(Duration.zero);
    await checking;

    final published = container.read(updateNotifierProvider).lastResult!;
    expect(published.updateAvailable, isTrue);
    expect(published.updateInfo!.hasReleaseVersion, isFalse);
    expect(published.latestBuildCode, isNull);
    expect(observation.take(), same(published));
    expect(observation.take(), isNull);
    expect(offerDialog('Update Available'), findsNothing);
  });

  testWidgets('a guarded check cannot observe an older Play offer', (
    tester,
  ) async {
    final store = _Store();
    final container = await _mountObservationAbout(tester, store);
    final notifier = container.read(updateNotifierProvider.notifier);
    final firstCheck = notifier.checkForUpdates();
    await tester.pump(Duration.zero);
    await firstCheck;
    final olderOffer = container.read(updateNotifierProvider).lastResult!;
    expect(olderOffer.playAction, PlayUpdateAction.flexible);

    final observation = UpdateReturnObservation(notifier);
    addTearDown(observation.discard);
    await observation.run(notifier.checkForUpdates);

    expect(store.checks, 1);
    expect(container.read(updateNotifierProvider).lastResult, same(olderOffer));
    expect(observation.take(), isNull);
  });

  testWidgets('observes the offer after projection of its own Play work', (
    tester,
  ) async {
    const work = StoreUpdateOperation(
      id: '1',
      immediate: false,
      phase: StoreUpdatePhase.downloading,
      versionCode: 3,
    );
    final store = _ObservationStore(
      const StoreUpdate(
        available: true,
        flexibleAllowed: true,
        immediateAllowed: false,
        downloaded: false,
        versionCode: 2,
        operation: work,
      ),
    );
    final container = await _mountObservationAbout(tester, store);
    final notifier = container.read(updateNotifierProvider.notifier);
    final observation = UpdateReturnObservation(notifier);
    addTearDown(observation.discard);
    final offers = <UpdateCheckResult>[];
    final subscription = container.listen(updateNotifierProvider, (_, state) {
      final result = state.lastResult;
      if (result != null && result.updateAvailable) offers.add(result);
    });
    addTearDown(subscription.close);

    final checking = observation.run(notifier.checkForUpdates);
    await tester.pump(Duration.zero);
    await checking;

    expect(offers.map((offer) => offer.latestBuildCode), [2, 3]);
    expect(offers.first.playOperation, same(work));
    expect(offers.last.playOperation, same(work));
    expect(
      container.read(updateNotifierProvider).lastResult,
      same(offers.last),
    );
    expect(observation.take(), same(offers.last));
  });

  testWidgets('a dropped check cannot observe an offer restored by status', (
    tester,
  ) async {
    final status = Completer<PlatformResult<StoreUpdateReconciliation>>();
    final aboutStatus = Completer<PlatformResult<StoreUpdateReconciliation>>();
    final store = HeldStore()..mountStatuses.addAll([status, aboutStatus]);
    final container = await mountAboutWithFallback(tester, store);
    final notifier = container.read(updateNotifierProvider.notifier);
    final reconciliation = notifier.reconcilePlayDialog();
    await tester.pump(Duration.zero);
    expect(store.reconciliations, 1);
    notifier.dismiss();
    expect(container.read(updateNotifierProvider).hasUpdate, isFalse);

    final observation = UpdateReturnObservation(notifier);
    addTearDown(observation.discard);
    final checking = observation.run(notifier.checkForUpdates);
    await tester.pump(Duration.zero);
    expect(store.selectionDispatches, 2);
    expect(container.read(updateNotifierProvider).isChecking, isTrue);

    final work = store.work(
      StoreUpdatePhase.failed,
      completionAttempt: 1,
      completionFailed: true,
    );
    status.complete(
      PlatformResult.ok(
        StoreUpdateReconciliation(
          status: PlatformStatus.unavailable,
          operation: work,
        ),
      ),
    );
    await tester.pump(Duration.zero);
    await reconciliation;
    final restored = container.read(updateNotifierProvider).lastResult!;
    expect(restored.updateAvailable, isTrue);
    expect(restored.playOperation, same(work));
    final route = await openCachedAboutOffer(
      tester,
      title: 'Restart to update',
    );
    expect(store.reconciliations, 2);

    try {
      store.replyWithKnownNegative();
      await tester.pumpAndSettle();
      await checking;

      final settled = container.read(updateNotifierProvider);
      expect(settled.isChecking, isFalse);
      expect(settled.lastResult, same(restored));
      expect(route.isCurrent, isTrue);
      expect(observation.take(), isNull);
    } finally {
      aboutStatus.complete(
        const PlatformResult.ok(
          StoreUpdateReconciliation(status: PlatformStatus.unavailable),
        ),
      );
      await tester.pumpAndSettle();
    }
  });

  testWidgets('a forced check cannot fill the return observation', (
    tester,
  ) async {
    final store = _Store();
    final container = await _mountObservationAbout(tester, store);
    final notifier = container.read(updateNotifierProvider.notifier);
    final observation = UpdateReturnObservation(notifier);
    addTearDown(observation.discard);

    final checking = observation.run(
      () => notifier.checkForUpdates(force: true),
    );
    await tester.pump(Duration.zero);
    await checking;

    expect(
      container.read(updateNotifierProvider).playAction,
      PlayUpdateAction.flexible,
    );
    expect(store.checks, 1);
    expect(observation.take(), isNull);
  });
}
