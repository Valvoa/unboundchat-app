// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:cryptography/cryptography.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/app.dart';
import 'package:unboundchat/core/config/layout_class.dart';
import 'package:unboundchat/core/config/motion.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/config/theme_provider.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/errors/exceptions.dart' show AppErrorCode;
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/navigation/navigation_diagnostics.dart';
import 'package:unboundchat/core/navigation/navigator_keys.dart';
import 'package:unboundchat/core/navigation/app_router.dart';
import 'package:unboundchat/core/navigation/app_routes.dart';
import 'package:unboundchat/core/navigation/chat_route_record.dart';
import 'package:unboundchat/core/navigation/notification_route_admission.dart';
import 'package:unboundchat/core/navigation/update_flow_admission.dart';
import 'package:unboundchat/features/agent/data/providers/agent_runtime_provider.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/screens/conversations_list_screen.dart';
import 'package:unboundchat/features/e2e/data/e2e_runtime_provider.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart'
    show SyncUnlockAttemptResult, SyncUnlockAttemptStatus;
import 'package:unboundchat/features/settings/presentation/screens/lock_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/dialog_primitives.dart';
import 'package:unboundchat/features/settings/presentation/widgets/legacy_guest_workspace_offer.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sections/about_section.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_passphrase_dialog.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_unlock_prompt_host.dart';
import 'package:unboundchat/features/settings/presentation/widgets/update_dialog.dart';
import 'package:unboundchat/features/workspace/data/workspace_providers.dart';
import 'package:unboundchat/services/local_data/legacy_guest_workspace_service.dart';
import 'package:unboundchat/home_shell_gate.dart';
import 'package:unboundchat/home_shell_startup_update.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/agent/agent_run_notification_service.dart';
import 'package:unboundchat/services/hermes/desktop/hermes_desktop_notification_provider.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_settings_provider.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';
import 'package:unboundchat/services/sync/sync_unlock_state.dart';
import 'package:unboundchat/services/update/app_update_service.dart';
import 'package:unboundchat/services/update/play_update_port.dart';
import 'package:unboundchat/services/update/update_info.dart';
import 'package:unboundchat/services/update/update_provider.dart';
import 'package:unboundchat/shared/providers/pending_identity_action.dart';
import 'package:unboundchat/shared/widgets/lock_overlay.dart';
import 'package:unboundchat/shared/widgets/open_rail/theme_reveal.dart';

import '../../helpers/fake_workspace_file_store.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';
import '../../helpers/update_manifest_adapter.dart';
import '../../helpers/update_return_fixtures.dart'
    show HeldPlayAboutFixture, createAndroidUpdateService;

const _stampKey = 'flutter.last_update_check';
const _expiredStamp = 1;
const _preferencesChannel = MethodChannel(
  'plugins.flutter.io/shared_preferences',
);
const _windowsDownloadUrl =
    'https://releases.unboundchat.net/v1.5.141/windows/'
    'UnboundChat-1.5.141+526-direct-Setup.exe';

Future<(ResponseBody, UpdateManifestVerifier)> _signedWindowsManifest() =>
    _signManifest({
      'manifest_version': 2,
      'windows_update_enabled': true,
      'version': '1.5.141',
      'build_number': 526,
      'download_url': _windowsDownloadUrl,
      'release_date': '2026-09-26T00:00:00Z',
      'file_size': 10,
      'installer_sha256': 'a' * 64,
    });

Future<(ResponseBody, UpdateManifestVerifier)> _signManifest(
  Map<String, Object> payload,
) async {
  final algorithm = Ed25519();
  final keyPair = await algorithm.newKeyPairFromSeed(
    List<int>.generate(32, (index) => index),
  );
  try {
    final publicKey = await keyPair.extractPublicKey();
    final bytes = utf8.encode(jsonEncode(payload));
    final signature = await algorithm.sign(bytes, keyPair: keyPair);
    String encode(List<int> value) =>
        base64Url.encode(value).replaceAll('=', '');
    return (
      ResponseBody.fromString(
        jsonEncode({
          ...payload,
          'signature_algorithm': 'Ed25519',
          'signed_payload': encode(bytes),
          'signature': encode(signature.bytes),
        }),
        200,
      ),
      UpdateManifestVerifier.fromBase64Url(encode(publicKey.bytes)),
    );
  } finally {
    keyPair.destroy();
  }
}

class _UpdateStampBackend {
  final _values = <String, Object>{_stampKey: _expiredStamp};
  final attempts = <int>[];
  Completer<bool>? acknowledgement;

  int? get storedStamp => _values[_stampKey] as int?;

  Future<Object?> handleCall(MethodCall call) async {
    switch (call.method) {
      case 'getAll':
        return _values;
      case 'setBool':
      case 'setDouble':
      case 'setString':
      case 'setStringList':
        _values[call.arguments['key'] as String] =
            call.arguments['value'] as Object;
        return true;
      case 'remove':
        _values.remove(call.arguments['key']);
        return true;
      case 'setInt':
        final key = call.arguments['key'] as String;
        final stamp = call.arguments['value'] as int;
        if (key == _stampKey) {
          attempts.add(stamp);
          final pending = acknowledgement;
          if (pending != null && !await pending.future) return false;
        }
        _values[key] = stamp;
        return true;
      default:
        throw MissingPluginException(call.method);
    }
  }
}

_UpdateStampBackend _installStampBackend() {
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final backend = _UpdateStampBackend();
  SharedPreferences.resetStatic();
  messenger.setMockMethodCallHandler(_preferencesChannel, backend.handleCall);
  addTearDown(() {
    messenger.setMockMethodCallHandler(_preferencesChannel, null);
    SharedPreferences.resetStatic();
  });
  return backend;
}

List<String> _captureUpdateLogs() {
  final logs = <String>[];
  AppLogger.instance
    ..updateSettings(
      const LogSettings(debugEnabled: true, analyticsEnabled: true),
    )
    ..installSessionSink(logs.add);
  addTearDown(() {
    AppLogger.instance
      ..clearSessionSink()
      ..updateSettings(const LogSettings());
  });
  return logs;
}

void main() {
  setUp(() {
    PackageInfo.setMockInitialValues(
      appName: 'UnboundChat',
      packageName: 'com.marko.unboundchat',
      version: '1.0.0',
      buildNumber: '1',
      buildSignature: '',
      installerStore: 'com.android.vending',
    );
  });

  testWidgets('a dropped known reply keeps its acknowledged stamp', (
    tester,
  ) async {
    final backend = _installStampBackend();
    final store = HeldPlayAboutFixture();
    final container = await store.mount(tester);
    // The fixture seeds one expired stamp after the initial unknown check.
    final expired = backend.attempts.single;
    final acknowledgement = backend.acknowledgement = Completer<bool>();
    final fallback = container.read(updateNotifierProvider).lastResult;
    final automatic = container
        .read(updateNotifierProvider.notifier)
        .checkForUpdates();
    await tester.pump(Duration.zero);
    expect(store.selectionDispatches, 2);
    store.replyWithKnownNegative();
    await tester.pump(Duration.zero);

    expect(backend.attempts, hasLength(2));
    final attempted = backend.attempts.last;
    expect(attempted, greaterThan(expired));
    expect(backend.storedStamp, expired);
    expect(container.read(updateNotifierProvider).isChecking, isTrue);
    expect(container.read(updateNotifierProvider).lastResult, same(fallback));

    final route = await store.openOffer(tester);
    expect(route.isCurrent, isTrue);
    acknowledgement.complete(true);
    await tester.pumpAndSettle();
    expect(container.read(updateNotifierProvider).isChecking, isFalse);
    await automatic;

    expect(backend.storedStamp, attempted);
    expect(container.read(updateNotifierProvider).lastResult, same(fallback));
    expect(route.isCurrent, isTrue);
    expect(find.byType(AppDialog), findsOneWidget);

    // Re-read the stored value from a fresh preference cache and service.
    SharedPreferences.resetStatic();
    final coldStore = HeldPlayAboutFixture();
    final manifest = UpdateManifestAdapter();
    final coldCheck = createAndroidUpdateService(
      coldStore,
      manifest,
    ).checkForUpdates();
    await tester.pump(Duration.zero);
    final result = await coldCheck;
    expect(result.updateAvailable, isFalse);
    expect(result.playAction, isNull);
    expect(result.error, isNull);
    expect(coldStore.reconciliations, 1);
    expect(coldStore.selectionDispatches, 0);
    expect(manifest.requests, 0);
    expect(backend.attempts, [expired, attempted]);
    expect(backend.storedStamp, attempted);
    expect(route.isCurrent, isTrue);
  });

  testWidgets('a dropped unknown reply leaves the stored stamp unchanged', (
    tester,
  ) async {
    final backend = _installStampBackend();
    final store = HeldPlayAboutFixture();
    final container = await store.mount(tester);
    final expired = backend.attempts.single;
    final fallback = container.read(updateNotifierProvider).lastResult;
    final automatic = container
        .read(updateNotifierProvider.notifier)
        .checkForUpdates();
    await tester.pump(Duration.zero);
    expect(store.selectionDispatches, 2);
    final route = await store.openOffer(tester);
    store.selection.complete(
      const PlatformResult.ok(
        StoreUpdate(
          available: false,
          availabilityKnown: false,
          flexibleAllowed: false,
          immediateAllowed: false,
          priority: 0,
          downloaded: false,
          versionCode: 0,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(container.read(updateNotifierProvider).isChecking, isFalse);
    await automatic;

    expect(backend.attempts, [expired]);
    expect(backend.storedStamp, expired);
    expect(container.read(updateNotifierProvider).lastResult, same(fallback));
    expect(route.isCurrent, isTrue);
    expect(find.byType(AppDialog), findsOneWidget);
  });

  testWidgets('identified Play expiry leaves the live offer intact', (
    tester,
  ) async {
    final logs = _captureUpdateLogs();
    final backend = _installStampBackend();
    final store = HeldPlayAboutFixture();
    final container = await store.mount(tester);
    final expired = backend.attempts.single;
    final acknowledgement = backend.acknowledgement = Completer<bool>();
    final fallback = container.read(updateNotifierProvider).lastResult;
    final automatic = container
        .read(updateNotifierProvider.notifier)
        .checkForUpdates();
    await tester.pump(Duration.zero);
    store.replyWithKnownNegative();
    await tester.pump(Duration.zero);
    expect(backend.attempts, hasLength(2));
    final route = await store.openOffer(tester);

    await tester.pump(const Duration(seconds: 24));
    expect(container.read(updateNotifierProvider).isChecking, isTrue);
    expect(backend.storedStamp, expired);
    // Opening the cached offer advanced fake time by 400 ms.
    await tester.pump(const Duration(milliseconds: 600));
    final settled = container.read(updateNotifierProvider);
    expect(settled.isChecking, isFalse);
    await automatic;
    expect(settled.lastResult, same(fallback));
    expect(settled.error, isNull);
    expect(route.isCurrent, isTrue);
    expect(
      logs.where((line) => line.contains('operation=bounded_update_check')),
      [
        allOf(
          contains('event=performance.bounded_operation.timed_out'),
          contains('timedOut=true'),
        ),
      ],
    );

    acknowledgement.complete(true);
    await tester.pumpAndSettle();
    expect(backend.storedStamp, backend.attempts.last);
    expect(container.read(updateNotifierProvider), same(settled));
    expect(route.isCurrent, isTrue);
  });

  testWidgets('Windows automatic offers publish with a live checking route', (
    tester,
  ) async {
    final (response, verifier) = (await tester.runAsync(
      _signedWindowsManifest,
    ))!;
    final logs = _captureUpdateLogs();
    final backend = _installStampBackend();
    final store = HeldPlayAboutFixture();
    final reply = Completer<ResponseBody>();
    final manifest = UpdateManifestAdapter()..pendingResponse = reply.future;
    final launched = <Uri>[];
    final service = AppUpdateService(
      dio: Dio()..httpClientAdapter = manifest,
      manifestVerifier: verifier,
      playUpdates: NativePlayUpdatePort(updates: store),
      isWindows: () => true,
      isStoreWindows: () => false,
      isAndroid: () => false,
      directDownloadLauncher: (uri) async {
        launched.add(uri);
        return true;
      },
    );
    await tester.pumpWidget(
      createTestApp(
        overrides: [appUpdateServiceProvider.overrideWithValue(service)],
        child: const Scaffold(body: SizedBox(key: ValueKey('windows-check'))),
      ),
    );
    final context = tester.element(find.byKey(const ValueKey('windows-check')));
    final container = ProviderScope.containerOf(context);
    final notifier = container.read(updateNotifierProvider.notifier);
    final automatic = notifier.checkForUpdates();
    await tester.pump(Duration.zero);
    expect(manifest.requests, 1);
    expect(container.read(updateNotifierProvider).isChecking, isTrue);
    expect(backend.attempts, isEmpty);
    expect(backend.storedStamp, _expiredStamp);

    late Route<dynamic> checking;
    final dialog = showUpdateCheckingDialog(
      context,
      onRouteCreated: (route) => checking = route,
    );
    await tester.pump(Duration.zero);
    expect(checking.isCurrent, isTrue);
    expect(
      container.read(updateFlowAdmissionProvider).hasLiveUpdateRoute,
      isTrue,
    );

    reply.complete(response);
    await tester.pump(Duration.zero);
    final settled = container.read(updateNotifierProvider);
    expect(settled.isChecking, isFalse);
    await automatic;
    expect(settled.hasUpdate, isTrue);
    expect(settled.isForced, isFalse);
    expect(settled.error, isNull);
    expect(settled.currentVersion, '1.0.0');
    expect(settled.currentBuildNumber, 1);
    expect(settled.lastResult?.latestBuildCode, 526);
    expect(settled.behindCount, 525);
    expect(settled.updateInfo?.version, '1.5.141');
    expect(settled.updateInfo?.downloadUrl, _windowsDownloadUrl);
    expect(settled.updateInfo?.canInstallWindowsUpdate, isFalse);
    expect(settled.playAction, isNull);
    expect(settled.lastResult?.playStatusUnknown, isFalse);
    expect(checking.isCurrent, isTrue);
    expect(store.selectionDispatches, 0);
    expect(store.reconciliations, 0);
    expect(store.selections, isEmpty);
    expect(store.restarts, 0);
    expect(backend.attempts, [greaterThan(_expiredStamp)]);
    expect(backend.storedStamp, backend.attempts.single);
    expect(
      logs.where((line) => line.contains('event=ui.update_check.observed')),
      [
        allOf(
          contains('result=available'),
          contains('latestVersion=1_5_141'),
          contains('latestBuild=526'),
          contains('behindCount=525'),
          contains('forced=false'),
        ),
      ],
    );
    expect(
      await notifier.openDirectDownloadPage(),
      UpdatePageLaunchResult.opened,
    );
    expect(launched, [Uri.parse('https://unboundchat.net/#download')]);

    checking.navigator!.pop();
    await tester.pumpAndSettle();
    await dialog;
  });

  testWidgets('a late Play stamp acknowledgement confirms only the stamp', (
    tester,
  ) async {
    final logs = _captureUpdateLogs();
    final backend = _installStampBackend();
    final store = HeldPlayAboutFixture();
    final container = await store.mount(tester);
    final expired = backend.attempts.single;
    final acknowledgement = backend.acknowledgement = Completer<bool>();
    final service = container.read(appUpdateServiceProvider);
    final published = <UpdateCheckResult>[];
    final subscription = container.listen(
      updateNotifierProvider.select((state) => state.lastResult),
      (_, result) {
        if (result != null) published.add(result);
      },
    );

    final automatic = container
        .read(updateNotifierProvider.notifier)
        .checkForUpdates();
    final waiter = service.checkForUpdates();
    await tester.pump(Duration.zero);
    expect(store.selectionDispatches, 2);
    store.replyWithKnownNegative();
    await tester.pump(Duration.zero);
    expect(backend.attempts, [expired, greaterThan(expired)]);

    await tester.pump(const Duration(seconds: 24, milliseconds: 999));
    expect(container.read(updateNotifierProvider).isChecking, isTrue);
    expect(published, isEmpty);
    expect(backend.storedStamp, expired);

    await tester.pump(const Duration(milliseconds: 1));
    final settled = container.read(updateNotifierProvider);
    expect(settled.isChecking, isFalse);
    await automatic;
    final timeout = published.single;
    expect(await waiter, same(timeout));
    expect(service.isAutomaticPlayReply(timeout), isTrue);
    expect(
      timeout.error,
      AppErrorCode.remoteOperationOutcomeUnknownUnclassified,
    );
    expect(timeout.updateAvailable, isFalse);
    expect(backend.storedStamp, expired);
    expect(logs.where((line) => line.contains('timedOut=true')), [
      contains('operation=bounded_update_check'),
    ]);

    acknowledgement.complete(true);
    await tester.pump(Duration.zero);
    expect(backend.storedStamp, backend.attempts.last);
    expect(published, [same(timeout)]);
    expect(container.read(updateNotifierProvider), same(settled));
    subscription.close();

    final coldStore = HeldPlayAboutFixture();
    final coldCheck = createAndroidUpdateService(
      coldStore,
      UpdateManifestAdapter(),
    ).checkForUpdates();
    await tester.pump(Duration.zero);
    expect((await coldCheck).updateAvailable, isFalse);
    expect(coldStore.reconciliations, 1);
    expect(coldStore.selectionDispatches, 0);
    expect(backend.attempts, hasLength(2));
  });

  testWidgets('dropped Play replies use only confirmed times for throttling', (
    tester,
  ) async {
    for (final writeFailure in ['false', 'throws', 'unknown']) {
      final backend = _installStampBackend();
      final store = HeldPlayAboutFixture();
      final container = await store.mount(tester);
      final expired = backend.attempts.single;
      final prefs = await SharedPreferences.getInstance();
      final notifier = container.read(updateNotifierProvider.notifier);
      final fallback = container.read(updateNotifierProvider).lastResult;
      final automatic = notifier.checkForUpdates();
      await tester.pump(Duration.zero);
      expect(store.selectionDispatches, 2);
      final route = await store.openOffer(tester);

      if (writeFailure == 'unknown') {
        store.selection.complete(
          const PlatformResult.ok(
            StoreUpdate(
              available: false,
              availabilityKnown: false,
              flexibleAllowed: false,
              immediateAllowed: false,
              priority: 0,
              downloaded: false,
              versionCode: 0,
            ),
          ),
        );
        await tester.pump(Duration.zero);
        expect(backend.attempts, [expired]);
        expect(backend.storedStamp, expired);
        expect(prefs.getInt('last_update_check'), expired);
      } else {
        final acknowledgement = backend.acknowledgement = Completer<bool>();
        store.replyWithKnownNegative();
        await tester.pump(Duration.zero);
        expect(backend.attempts, [expired, greaterThan(expired)]);
        final attempted = backend.attempts.last;
        expect(prefs.getInt('last_update_check'), attempted);
        expect(backend.storedStamp, expired);
        expect(container.read(updateNotifierProvider).isChecking, isTrue);

        Future<void> expectSelectionDespiteCachedAttempt() async {
          final probeStore = HeldPlayAboutFixture();
          final manifest = UpdateManifestAdapter(newer: false);
          final service = createAndroidUpdateService(probeStore, manifest);
          final check = service.checkForUpdates();
          await tester.pump(Duration.zero);
          final reply = await check;
          expect(service.isAutomaticPlayReply(reply), isTrue);
          expect(probeStore.selectionDispatches, 1, reason: writeFailure);
          expect(manifest.requests, 1);
          expect(probeStore.reconciliations, 0);
          expect(backend.attempts, [expired, attempted]);
          expect(backend.storedStamp, expired);
          expect(prefs.getInt('last_update_check'), attempted);
        }

        await expectSelectionDespiteCachedAttempt();
        if (writeFailure == 'throws') {
          acknowledgement.completeError(PlatformException(code: 'stamp_write'));
        } else {
          acknowledgement.complete(false);
        }
        await tester.pump(Duration.zero);
        expect(container.read(updateNotifierProvider).isChecking, isFalse);
        expect(
          container.read(updateNotifierProvider).lastResult,
          same(fallback),
        );
        await expectSelectionDespiteCachedAttempt();

        backend.acknowledgement = null;
        final retry = notifier.checkForUpdates();
        await tester.pump(Duration.zero);
        expect(container.read(updateNotifierProvider).isChecking, isFalse);
        await retry;
        expect(store.selectionDispatches, 3);
        expect(backend.attempts, [expired, attempted, greaterThan(expired)]);
        expect(backend.storedStamp, backend.attempts.last);

        // Use the same preference cache with a fresh service and empty status.
        final coldStore = HeldPlayAboutFixture();
        final manifest = UpdateManifestAdapter();
        final coldService = createAndroidUpdateService(coldStore, manifest);
        final cold = coldService.checkForUpdates();
        await tester.pump(Duration.zero);
        final reply = await cold;
        expect(coldService.isAutomaticPlayReply(reply), isTrue);
        expect(reply.updateAvailable, isFalse);
        expect(reply.error, isNull);
        expect(coldStore.reconciliations, 1);
        expect(coldStore.selectionDispatches, 0);
        expect(manifest.requests, 0);
        expect(backend.attempts, hasLength(3));
      }

      final settled = container.read(updateNotifierProvider);
      expect(settled.isChecking, isFalse);
      await automatic;
      expect(settled.lastResult, same(fallback));
      expect(settled.error, isNull);
      expect(route.isCurrent, isTrue);
      expect(find.byType(AppDialog), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    }
  });

  // These use the method-channel preference store. The other Home fixtures
  // switch SharedPreferences to its in-memory store with setMockInitialValues.
  _testHeldReturnReplies();
  _testFreshEntryAfterKnownNegative();
  _testLaterAcrossHomeReturns();
  _testNonRouteOwners();
  _testNavigatorOwnership();
  _testRoutedHomeOwnership();
  _testProductionHomeOwnership();
  _testDirectApkReturn();
  _testGenuineReturn();
  _testReturnControls();
  _testSilentReturnLayouts();
  _testSilentReturnTheme();
  _testSilentReturnOwners();
  _testSilentReturnUpdateState();
  _testReturnHandoffOwnership();
  _testStartupUpdateUnlock();
  _testReturnStartupOverlap();
  _testReturnReadyOverlap();
  _testReturnRetirementReplacement();
}

void _testStartupUpdateUnlock() {
  for (final showPrompt in [false, true]) {
    testWidgets(
      showPrompt
          ? 'startup update appears once when unlock state and prompt close agree'
          : 'startup update appears when sync unlock resolves without a prompt',
      (tester) async {
        final identity = LocalDataIdentity.authenticated(
          'startup-update-fixture',
        );
        var attempts = 0;
        await _withProductionHome(
          tester,
          (fixture) async {
            final sync = fixture.container.read(
              _returnSyncStatusProvider.notifier,
            );
            if (!showPrompt) {
              fixture.container
                  .read(syncUnlockPromptCoordinatorProvider.notifier)
                  .suppress();
            }
            sync.requireUnlock();
            fixture.offerBuild = 6;
            await tester.pump(const Duration(seconds: 3));
            await _pumpRoutedHomeFrames(tester);
            expect(fixture.playCalls.where((method) => method == 'check'), [
              'check',
            ]);
            expect(
              fixture.container.read(updateNotifierProvider).hasUpdate,
              isTrue,
            );
            await tester.pump(const Duration(milliseconds: 500));
            await _pumpRoutedHomeFrames(tester);

            final shell = tester.element(find.byType(HomeShellGate));
            final l10n = AppLocalizations.of(shell)!;
            final offers = find.byWidgetPredicate(
              (widget) =>
                  widget is AppDialog && widget.title == l10n.updateAvailable,
              skipOffstage: false,
            );
            final prompt = find.byType(SyncPassphraseDialog);
            expect(offers, findsNothing);
            expect(prompt, showPrompt ? findsOneWidget : findsNothing);

            if (showPrompt) {
              await tester.enterText(
                find.descendant(of: prompt, matching: find.byType(TextField)),
                'test passphrase',
              );
              await tester.tap(
                find.descendant(of: prompt, matching: find.text(l10n.unlock)),
              );
            } else {
              sync.resolve();
            }
            await _pumpRoutedHomeFrames(tester);

            expect(attempts, showPrompt ? 1 : 0);
            expect(prompt, findsNothing);
            expect(
              fixture.container.read(syncUnlockStateProvider).isReady,
              isTrue,
            );
            expect(offers, findsOneWidget);
          },
          identity: identity,
          extraOverrides: [
            homeShellAndroidStartupUpdatesProvider.overrideWithValue(true),
            localDataSyncConfirmationProvider.overrideWith(
              () => _GuestConfirmation(identity),
            ),
            syncUnlockStateProvider.overrideWith(
              (ref) => ref.watch(_returnSyncStatusProvider),
            ),
            legacyGuestWorkspaceDetectionProvider.overrideWith(
              (_) async => const LegacyGuestWorkspaceDetection(
                hasLegacyData: false,
                rowCount: 0,
                targetIsEmpty: true,
                choice: null,
              ),
            ),
            syncUnlockAttemptHandlerProvider.overrideWith((ref) {
              final sync = ref.read(_returnSyncStatusProvider.notifier);
              return (_) async {
                attempts++;
                sync.resolve();
                return const SyncUnlockAttemptResult(
                  status: SyncUnlockAttemptStatus.unlocked,
                );
              };
            }),
          ],
        );
      },
    );
  }
}

void _testReturnStartupOverlap() {
  testWidgets('startup keeps the offer already opened by a Home return', (
    tester,
  ) async {
    final binding = tester.binding;
    final start = binding.clock.now();
    await _withProductionHome(tester, (fixture) async {
      final shell = tester.element(find.byType(HomeShellGate));
      final ref = shell as WidgetRef;
      final title = AppLocalizations.of(shell)!.updateAvailable;
      final offers = find.byWidgetPredicate(
        (widget) => widget is AppDialog && widget.title == title,
        skipOffstage: false,
      );
      fixture.offerBuild = 6;
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await _pumpReturn(tester);
      expect(fixture.playCalls.where((method) => method == 'check'), ['check']);
      expect(offers, findsOneWidget);

      final beforeStartup = binding.clock.now().difference(start);
      const startupDelay = Duration(seconds: 3);
      expect(beforeStartup, lessThan(startupDelay));
      await tester.pump(startupDelay - beforeStartup);

      // The host exits at startup's dart:io platform gate. Replay the
      // remaining hook against the same shell context and ref.
      await ref.read(updateNotifierProvider.notifier).checkForUpdates();
      final state = ref.read(updateNotifierProvider);
      if (state.hasUpdate && shell.mounted) {
        final delay = Future<void>.delayed(const Duration(milliseconds: 500));
        await tester.pump(const Duration(milliseconds: 500));
        await delay;
        if (shell.mounted &&
            !ref.read(syncUnlockStateProvider).isUnlockRequired) {
          showUpdateDialog(shell, ref);
        }
      }
      await _pumpRoutedHomeFrames(tester);
      expect(offers, findsOneWidget);
    });
  });
}

void _testReturnReadyOverlap() {
  testWidgets('Ready uses the offer startup reopened during download', (
    tester,
  ) async {
    final start = tester.binding.clock.now();
    await _withProductionHome(tester, (fixture) async {
      fixture.offerBuild = 6;
      await _pumpReturn(tester);
      final original = ModalRoute.of(tester.element(_allUpdateDialogs))!;
      final update = fixture.container.read(updateNotifierProvider).lastResult;
      final ready = fixture.downloadReady = Completer<Map<String, Object?>>();
      final l10n = AppLocalizations.of(tester.element(_allUpdateDialogs))!;
      await tester.tap(find.text(l10n.downloadAndInstall));
      await _pumpRoutedHomeFrames(tester);
      expect(fixture.playCalls.last, 'observe');
      expect(
        fixture.container.read(updateNotifierProvider).isDownloading,
        isTrue,
      );
      original.navigator!.pop();
      await _pumpRoutedHomeFrames(tester);
      await original.completed;
      expect(_allUpdateDialogs, findsNothing);

      final shell = tester.element(find.byType(HomeShellGate));
      final ref = shell as WidgetRef;
      final beforeStartup = tester.binding.clock.now().difference(start);
      const startupDelay = Duration(seconds: 3);
      expect(beforeStartup, lessThan(startupDelay));
      await tester.pump(startupDelay - beforeStartup);
      // Replay the hook after its native platform gate, as in R-OVERLAP.
      await ref.read(updateNotifierProvider.notifier).checkForUpdates();
      final state = ref.read(updateNotifierProvider);
      if (state.hasUpdate && shell.mounted) {
        final delay = Future<void>.delayed(const Duration(milliseconds: 500));
        await tester.pump(const Duration(milliseconds: 500));
        await delay;
        if (shell.mounted &&
            !ref.read(syncUnlockStateProvider).isUnlockRequired) {
          showUpdateDialog(shell, ref);
        }
      }
      await _pumpRoutedHomeFrames(tester);
      final reopened = ModalRoute.of(tester.element(_allUpdateDialogs))!;
      expect(reopened, isNot(same(original)));

      ready.complete(fixture.downloadOperation('downloaded'));
      await _pumpRoutedHomeFrames(tester);
      expect(ref.read(updateNotifierProvider).lastResult, same(update));
      expect(_allUpdateDialogs, findsOneWidget);
      expect(_restartUpdateDialog, findsOneWidget);
      expect(ModalRoute.of(tester.element(_allUpdateDialogs)), same(reopened));
    });
  });
}

void _testReturnRetirementReplacement() {
  testWidgets('a replacement Ready waits for the old offer to retire', (
    tester,
  ) async {
    await _withProductionHome(tester, (fixture) async {
      fixture.offerBuild = 6;
      await _pumpReturn(tester);
      final dialog = tester.element(_allUpdateDialogs);
      final original = ModalRoute.of(dialog)!;
      final l10n = AppLocalizations.of(dialog)!;
      var retired = false;
      unawaited(original.completed.then((_) => retired = true));

      final selection = fixture.releaseSelection = Completer<void>();
      await tester.tap(find.text(l10n.downloadAndInstall));
      await tester.pump();
      expect(fixture.playCalls.where((method) => method == 'check'), [
        'check',
        'check',
      ]);
      original.navigator!.pop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 24));
      expect(original.isCurrent, isFalse);
      expect(retired, isFalse);

      fixture.offerBuild = 7;
      fixture.offerReady = true;
      selection.complete();
      await tester.pump();
      await tester.pump();
      final state = fixture.container.read(updateNotifierProvider);
      expect(state.lastResult?.latestBuildCode, 7);
      expect(state.playUpdateReady, isTrue);
      expect(retired, isFalse);
      expect(_allUpdateDialogs, findsOneWidget);
      expect(ModalRoute.of(tester.element(_allUpdateDialogs)), same(original));

      await _pumpRoutedHomeFrames(tester);
      expect(retired, isTrue);
      expect(_allUpdateDialogs, findsOneWidget);
      expect(_restartUpdateDialog, findsOneWidget);
      expect(
        ModalRoute.of(tester.element(_allUpdateDialogs)),
        isNot(same(original)),
      );
    });
  });
}

void _testNavigatorOwnership() {
  testWidgets('an imperative popup covers Home until its reverse completes', (
    tester,
  ) async {
    final observer = DiagnosticNavigationObserver('root');
    final home = await _mountNavigatorHome(tester, observer);
    final navigator = home.navigator!;
    final popup = DialogRoute<void>(
      context: navigator.context,
      builder: (_) => const Text('Cover'),
    );
    final beforePush = observer.revision;
    expect(observer.isUncovered(home, paintedRevision: beforePush), isTrue);

    unawaited(navigator.push(popup));
    expect(observer.revision, greaterThan(beforePush));
    expect(observer.isUncovered(home, paintedRevision: beforePush), isFalse);
    await tester.pumpAndSettle();
    final beforePop = observer.revision;
    navigator.pop();
    await tester.pump();
    expect(observer.revision, greaterThan(beforePop));
    expect(home.isCurrent, isTrue);
    expect(find.text('Cover'), findsOneWidget);
    expect(observer.isUncovered(home, paintedRevision: beforePush), isFalse);

    await tester.pumpAndSettle();
    await popup.completed;
    expect(find.text('Cover'), findsNothing);
    expect(observer.isUncovered(home, paintedRevision: beforePush), isTrue);
  });

  testWidgets('an opaque removal without completion needs fresh paint', (
    tester,
  ) async {
    final observer = DiagnosticNavigationObserver('workspace');
    final home = await _mountNavigatorHome(tester, observer);
    final navigator = home.navigator!;
    final cover = _OpaqueCover();
    final previouslyPainted = observer.revision;
    unawaited(navigator.push(cover));
    await tester.pumpAndSettle();
    expect(find.text('Opaque cover'), findsOneWidget);
    expect(
      observer.isUncovered(home, paintedRevision: previouslyPainted),
      isFalse,
    );

    final beforeRemoval = observer.revision;
    navigator.removeRoute(cover);
    expect(observer.revision, greaterThan(beforeRemoval));
    expect(home.isCurrent, isTrue);
    expect(
      observer.isUncovered(home, paintedRevision: previouslyPainted),
      isFalse,
    );
    int? paintedRevision;
    tester.binding.addPostFrameCallback((_) {
      paintedRevision = observer.revision;
    });
    await tester.pump();
    expect(find.text('Opaque cover'), findsNothing);
    expect(
      observer.isUncovered(home, paintedRevision: previouslyPainted),
      isFalse,
    );
    expect(
      observer.isUncovered(home, paintedRevision: paintedRevision),
      isTrue,
    );
  });

  testWidgets('an imperative replacement owns the stack through retirement', (
    tester,
  ) async {
    final observer = DiagnosticNavigationObserver('startup');
    final home = await _mountNavigatorHome(tester, observer);
    final navigator = home.navigator!;
    final cover = MaterialPageRoute<void>(
      builder: (_) => const Text('Cover'),
      settings: const RouteSettings(name: '/'),
    );
    unawaited(navigator.push(cover));
    await tester.pumpAndSettle();
    final replacement = MaterialPageRoute<void>(
      builder: (_) => const Text('Replacement'),
      settings: const RouteSettings(name: '/'),
    );
    final beforeReplace = observer.revision;
    navigator.replace(oldRoute: cover, newRoute: replacement);
    expect(observer.revision, greaterThan(beforeReplace));
    expect(observer.isUncovered(home, paintedRevision: beforeReplace), isFalse);
    expect(
      observer.isUncovered(replacement, paintedRevision: beforeReplace),
      isFalse,
    );
    navigator.removeRoute(replacement);
    expect(home.isCurrent, isTrue);
    expect(observer.isUncovered(home, paintedRevision: beforeReplace), isFalse);
    await tester.pumpAndSettle();
    await Future.wait([cover.completed, replacement.completed]);
    expect(observer.isUncovered(home, paintedRevision: beforeReplace), isTrue);
  });

  testWidgets('a canceled gesture changes the revision on the same route', (
    tester,
  ) async {
    final observer = DiagnosticNavigationObserver('root');
    final home = await _mountNavigatorHome(tester, observer);
    final navigator = home.navigator!;
    final beforeGesture = observer.revision;
    navigator.didStartUserGesture();
    final duringGesture = observer.revision;
    expect(duringGesture, greaterThan(beforeGesture));
    expect(home.isCurrent, isTrue);
    expect(observer.isUncovered(home, paintedRevision: beforeGesture), isFalse);

    navigator.didStopUserGesture();
    expect(observer.revision, greaterThan(duringGesture));
    expect(observer.isUncovered(home, paintedRevision: beforeGesture), isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(observer.isUncovered(home, paintedRevision: beforeGesture), isFalse);
    final remountedHome = await _mountNavigatorHome(tester, observer);
    expect(observer.revision, greaterThan(duringGesture));
    expect(
      observer.isUncovered(home, paintedRevision: observer.revision),
      isFalse,
    );
    expect(
      observer.isUncovered(remountedHome, paintedRevision: observer.revision),
      isTrue,
    );
  });

  testWidgets('forwarded shell events belong to the mounted shell navigator', (
    tester,
  ) async {
    final root = DiagnosticNavigationObserver('root');
    final shell = DiagnosticNavigationObserver('workspace');
    late ModalRoute<dynamic> rootRoute;
    late ModalRoute<dynamic> shellRoute;
    final router = GoRouter(
      observers: [root],
      routes: [
        ShellRoute(
          observers: [shell],
          builder: (context, state, child) {
            rootRoute = ModalRoute.of(context)!;
            return child;
          },
          routes: [
            GoRoute(
              path: '/',
              builder: (context, state) {
                shellRoute = ModalRoute.of(context)!;
                return const SizedBox();
              },
            ),
          ],
        ),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(MaterialApp.router(routerConfig: router));
    await tester.pumpAndSettle();
    final rootPaint = root.revision;
    final shellPaint = shell.revision;
    expect(root.isUncovered(rootRoute, paintedRevision: rootPaint), isTrue);
    expect(shell.isUncovered(shellRoute, paintedRevision: shellPaint), isTrue);
    expect(root.isUncovered(shellRoute, paintedRevision: rootPaint), isFalse);

    final navigator = shellRoute.navigator!;
    unawaited(navigator.push(_OpaqueCover()));
    await tester.pumpAndSettle();
    expect(root.isUncovered(rootRoute, paintedRevision: rootPaint), isTrue);
    expect(shell.isUncovered(shellRoute, paintedRevision: shellPaint), isFalse);
    navigator.pop();
    await tester.pumpAndSettle();
    expect(root.revision, rootPaint);
    expect(root.isUncovered(rootRoute, paintedRevision: rootPaint), isTrue);
    expect(shell.isUncovered(shellRoute, paintedRevision: shellPaint), isFalse);
    expect(
      shell.isUncovered(shellRoute, paintedRevision: shell.revision),
      isTrue,
    );
  });
}

Future<ModalRoute<dynamic>> _mountNavigatorHome(
  WidgetTester tester,
  DiagnosticNavigationObserver observer,
) async {
  late ModalRoute<dynamic> home;
  await tester.pumpWidget(
    MaterialApp(
      navigatorObservers: [observer],
      home: Builder(
        builder: (context) {
          home = ModalRoute.of(context)!;
          return const SizedBox();
        },
      ),
    ),
  );
  await tester.pumpAndSettle();
  return home;
}

class _OpaqueCover extends OverlayRoute<void> {
  @override
  Iterable<OverlayEntry> createOverlayEntries() => [
    OverlayEntry(opaque: true, builder: (_) => const Text('Opaque cover')),
  ];
}

void _testNonRouteOwners() {
  for (final holdImport in [true, false]) {
    testWidgets(
      holdImport
          ? 'Guest import cover stays registered after removal until unmount'
          : 'Guest import removed before mount stays registered through the frame',
      (tester) async {
        final fixture = await _mountGuestImport(tester, holdImport: holdImport);
        final otherContainer = ProviderContainer();
        addTearDown(otherContainer.dispose);
        final otherAdmission = otherContainer.read(updateFlowAdmissionProvider);
        final progress = find.byType(LegacyGuestImportProgressOverlay);
        expect(fixture.admission.hasGuestImportCover, isFalse);

        await tester.tap(find.text('Import into this account'));
        await tester.idle();
        expect(fixture.coverAtImport, isTrue);
        expect(fixture.admission.hasGuestImportCover, isTrue);
        expect(otherAdmission.hasGuestImportCover, isFalse);
        expect(progress, findsNothing);

        if (holdImport) {
          await tester.pump();
          expect(progress, findsOneWidget);
          fixture.importResult.complete(_importedGuestWorkspace);
          await fixture.showDetails;
          expect(progress, findsOneWidget);
          expect(fixture.admission.hasGuestImportCover, isTrue);
        } else {
          await fixture.showDetails;
          expect(progress, findsNothing);
          expect(fixture.admission.hasGuestImportCover, isTrue);
        }

        await tester.pump();
        expect(progress, findsNothing);
        expect(fixture.admission.hasGuestImportCover, isFalse);
        await tester.pumpAndSettle();
      },
    );
  }

  testWidgets('strict admission requires the real lock and theme owners', (
    tester,
  ) async {
    await tester.pumpWidget(const MaterialApp(home: SizedBox.expand()));
    final context = tester.element(find.byType(SizedBox).last);
    expect(LockOverlay.captureInputAdmission(context)(), isTrue);
    expect(LockOverlay.captureStrictInputAdmission(context), isNull);
    expect(ThemeRevealHost.isUncovered(context), isFalse);
  });

  testWidgets('strict lock admission waits for exit paint and rejects relock', (
    tester,
  ) async {
    const content = ValueKey('lock content');
    const lockCover = ValueKey('lock cover');
    final locked = ValueNotifier(false);
    addTearDown(locked.dispose);
    late VoidCallback release;
    await tester.pumpWidget(
      MaterialApp(
        home: ValueListenableBuilder(
          valueListenable: locked,
          builder: (context, isLocked, child) => LockOverlay(
            locked: isLocked,
            lock: (context) => Material(
              key: lockCover,
              child: Center(
                child: TextButton(
                  onPressed: () {
                    release = LockOverlay.retain(context);
                    locked.value = false;
                  },
                  child: const Text('Unlock fixture'),
                ),
              ),
            ),
            child: child!,
          ),
          child: const SizedBox.expand(key: content),
        ),
      ),
    );
    final context = tester.element(find.byKey(content));
    final beforeLock = LockOverlay.captureStrictInputAdmission(context)!;
    expect(beforeLock(), isTrue);

    locked.value = true;
    await tester.pump();
    expect(beforeLock(), isFalse);
    expect(LockOverlay.captureStrictInputAdmission(context), isNull);

    await tester.tap(find.text('Unlock fixture'));
    await tester.pump();
    expect(find.byKey(lockCover), findsOneWidget);
    expect(LockOverlay.captureStrictInputAdmission(context), isNull);

    release();
    expect(find.byKey(lockCover), findsOneWidget);
    expect(LockOverlay.captureStrictInputAdmission(context), isNull);
    await tester.pump();
    expect(find.byKey(lockCover), findsNothing);
    final afterUnlock = LockOverlay.captureStrictInputAdmission(context)!;
    expect(afterUnlock(), isTrue);
    expect(beforeLock(), isFalse);

    await tester.pumpWidget(const SizedBox.shrink());
    expect(afterUnlock(), isFalse);
  });

  testWidgets('explicit theme capture covers Home through the clear paint', (
    tester,
  ) async {
    final capture = Completer<ui.Image?>();
    final context = await _mountThemeReveal(
      tester,
      capture: () => capture.future,
    );
    final overlay = find.byKey(const ValueKey('themeRevealOverlay'));
    expect(ThemeRevealHost.isUncovered(context), isTrue);

    var applied = false;
    final reveal = ThemeReveal.run(
      context,
      tapGlobal: Offset.zero,
      apply: () => applied = true,
    );
    expect(overlay, findsNothing);
    expect(ThemeRevealHost.isUncovered(context), isFalse);

    final recorder = ui.PictureRecorder();
    Canvas(recorder).drawColor(Colors.white, BlendMode.src);
    final picture = recorder.endRecording();
    capture.complete(picture.toImageSync(1, 1));
    picture.dispose();
    await tester.pump();
    await tester.pump();
    await tester.pump();
    expect(applied, isTrue);
    expect(overlay, findsOneWidget);
    expect(ThemeRevealHost.isUncovered(context), isFalse);

    await _expectThemeClearPaint(tester, context, overlay);
    await reveal;
  });

  testWidgets('system brightness capture covers Home through the clear paint', (
    tester,
  ) async {
    tester.platformDispatcher.platformBrightnessTestValue = Brightness.light;
    addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
    final context = await _mountThemeReveal(tester, followSystem: true);
    final overlay = find.byKey(const ValueKey('themeRevealOverlay'));
    expect(ThemeRevealHost.isUncovered(context), isTrue);

    tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
    await tester.pump();
    expect(overlay, findsOneWidget);
    expect(ThemeRevealHost.isUncovered(context), isFalse);
    await tester.pump();

    await _expectThemeClearPaint(tester, context, overlay);
  });
}

Future<BuildContext> _mountThemeReveal(
  WidgetTester tester, {
  bool followSystem = false,
  Future<ui.Image?> Function()? capture,
}) async {
  const content = ValueKey('theme content');
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData.light(),
      darkTheme: ThemeData.dark(),
      themeMode: ThemeMode.system,
      themeAnimationDuration: Duration.zero,
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(disableAnimations: false),
        child: ThemeRevealHost(
          followSystem: followSystem,
          debugCapture: capture,
          child: child!,
        ),
      ),
      home: Builder(
        builder: (context) => Scaffold(
          body: Text(Theme.of(context).brightness.name, key: content),
        ),
      ),
    ),
  );
  return tester.element(find.byKey(content));
}

Future<void> _expectThemeClearPaint(
  WidgetTester tester,
  BuildContext context,
  Finder overlay,
) async {
  bool? admittedBeforeConfirmation;
  tester.binding.addPostFrameCallback((_) {
    admittedBeforeConfirmation = ThemeRevealHost.isUncovered(context);
  });
  // The controller completes on a tick strictly past its duration.
  await tester.pump(AppMotionFx.themeReveal + const Duration(milliseconds: 1));
  expect(admittedBeforeConfirmation, isFalse);
  await tester.pump();
  expect(overlay, findsNothing);
  expect(ThemeRevealHost.isUncovered(context), isTrue);
}

const _importedGuestWorkspace = LegacyGuestImportResult(
  outcome: LegacyGuestImportOutcome.importedAwaitingSyncConfirmation,
);

class _GuestImportFixture {
  final importResult = Completer<LegacyGuestImportResult>();
  late final UpdateFlowAdmission admission;
  late final Future<void> showDetails;
  bool? coverAtImport;
}

Future<_GuestImportFixture> _mountGuestImport(
  WidgetTester tester, {
  required bool holdImport,
}) async {
  await initTestPreferences();
  final identity = LocalDataIdentity.authenticated('guest-import-fixture');
  final database = AppDatabase.forTesting(
    NativeDatabase.memory(),
    localDataIdentity: identity,
  );
  addTearDown(database.close);
  final service = _guestImportService(database, identity);
  final fixture = _GuestImportFixture();
  await tester.pumpWidget(
    createTestApp(
      overrides: [
        localDataIdentityProvider.overrideWith(() => _GuestIdentity(identity)),
        localDataSyncConfirmationProvider.overrideWith(
          () => _GuestConfirmation(identity),
        ),
        legacyGuestWorkspaceServiceProvider.overrideWithValue(service),
      ],
      child: Consumer(
        builder: (context, ref, _) => Scaffold(
          body: TextButton(
            onPressed: () {
              fixture.admission = ref.read(updateFlowAdmissionProvider);
              fixture.showDetails = showLegacyGuestWorkspaceDetails(
                context: context,
                ref: ref,
                detection: const LegacyGuestWorkspaceDetection(
                  hasLegacyData: true,
                  rowCount: 1,
                  targetIsEmpty: true,
                  choice: null,
                ),
                importGuestWorkspace: () {
                  fixture.coverAtImport = fixture.admission.hasGuestImportCover;
                  return holdImport
                      ? fixture.importResult.future
                      : Future.value(_importedGuestWorkspace);
                },
              );
            },
            child: const Text('Open Guest details'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('Open Guest details'));
  await tester.pumpAndSettle();
  return fixture;
}

LegacyGuestWorkspaceService _guestImportService(
  AppDatabase database,
  LocalDataIdentity identity,
) => LegacyGuestWorkspaceService(
  targetIdentity: identity,
  targetDatabase: database,
  syncQueueManager: SyncQueueManager(database),
  ownershipGuard: SyncIdentityGuard(
    identity: identity,
    currentSupabaseUserId: () => identity.userId,
  ),
  replaceDatabase:
      ({
        required prepare,
        required install,
        required canResumePreviousDatabase,
        finalizeBeforeCommit,
        rollbackSidecars,
        onStage,
      }) async => const LocalDataPartitionOperationResult.success(),
  hasAnyRemoteSyncRows: () async => false,
  choiceWriter: (_, _) async => true,
);

class _GuestIdentity extends LocalDataIdentityNotifier {
  _GuestIdentity(this.identity);

  final LocalDataIdentity identity;

  @override
  LocalDataIdentity build() => identity;
}

class _GuestConfirmation extends LocalDataSyncConfirmationNotifier {
  _GuestConfirmation(this.identity);

  final LocalDataIdentity identity;

  @override
  LocalDataSyncConfirmationState build() =>
      LocalDataSyncConfirmationState(identity: identity, isRequired: false);
}

void _testRoutedHomeOwnership() {
  _testRoutedHome(
    'the real router witnesses the exact three phone Home routes',
    (tester, router, capture) async {
      final home = ModalRoute.of(
        tester.element(find.byType(ConversationsListScreen)),
      )!;
      final startup = ModalRoute.of(home.navigator!.context)!;
      final root = ModalRoute.of(startup.navigator!.context)!;
      final initial = capture()!;
      expect(initial.root.route, same(root));
      expect(initial.startup.route, same(startup));
      expect(initial.workspace.route, same(home));
      expect(root.navigator, same(appNavigatorKey.currentState));

      router.go('/?source=fixture');
      await _pumpRoutedHomeFrames(tester);
      expect(
        router.routerDelegate.currentConfiguration.uri.query,
        'source=fixture',
      );
      expect(capture(), isNull);

      router.go('/');
      await _pumpRoutedHomeFrames(tester);
      expect(capture(), isNotNull);
      router.go('/search');
      await _pumpRoutedHomeFrames(tester);
      expect(capture(), isNull);
      router.go('/');
      await _pumpRoutedHomeFrames(tester);
      expect(capture(), isNotNull);

      await tester.pumpWidget(const SizedBox.shrink());
      expect(capture(), isNull);
    },
  );

  _testRoutedHome('all three real navigators block Home through popup exit', (
    tester,
    router,
    capture,
  ) async {
    final mounts = capture()!;
    for (final route in [
      mounts.root.route,
      mounts.startup.route,
      mounts.workspace.route,
    ]) {
      final before = capture()!;
      final navigator = route.navigator!;
      final cover = DialogRoute<void>(
        context: navigator.context,
        settings: const RouteSettings(name: '/'),
        builder: (_) => const Text('Cover on Home'),
      );
      unawaited(navigator.push(cover));
      expect(capture(), isNull);
      await _pumpRoutedHomeFrames(tester);
      expect(find.text('Cover on Home'), findsOneWidget);
      expect(router.routerDelegate.currentConfiguration.uri.path, '/');
      expect(capture(), isNull);

      navigator.pop();
      await tester.pump();
      expect(route.isCurrent, isTrue);
      expect(find.text('Cover on Home'), findsOneWidget);
      expect(capture(), isNull);

      await _pumpRoutedHomeFrames(tester);
      await cover.completed;
      expect(find.text('Cover on Home'), findsNothing);
      expect(capture(), isNotNull);
      expect(capture(), isNot(before));
    }
  });

  _testRoutedHome('opaque removal in the real router needs a new Home paint', (
    tester,
    router,
    capture,
  ) async {
    final home = capture()!;
    final navigator = home.workspace.route.navigator!;
    final cover = _OpaqueCover();
    unawaited(navigator.push(cover));
    await _pumpRoutedHomeFrames(tester);
    expect(find.text('Opaque cover'), findsOneWidget);
    expect(capture(), isNull);

    navigator.removeRoute(cover);
    expect(home.workspace.route.isCurrent, isTrue);
    expect(capture(), isNull);
    await _pumpRoutedHomeFrames(tester);
    expect(find.text('Opaque cover'), findsNothing);
    expect(capture()?.workspace.route, same(home.workspace.route));
  });

  _testRoutedHome('the real split workspace at Home has no phone witness', (
    tester,
    router,
    capture,
  ) async {
    expect(capture(), isNotNull);
    tester.view.physicalSize = const Size(1200, 900);
    await _pumpRoutedHomeFrames(tester);
    expect(router.routerDelegate.currentConfiguration.uri.path, '/');
    expect(find.byType(ChatScreen), findsOneWidget);
    expect(find.byType(ConversationsListScreen), findsNothing);
    expect(capture(), isNull);

    tester.view.physicalSize = const Size(400, 800);
    await _pumpRoutedHomeFrames(tester);
    expect(find.byType(ConversationsListScreen), findsOneWidget);
    expect(capture(), isNotNull);
  });
}

void _testRoutedHome(
  String name,
  Future<void> Function(
    WidgetTester tester,
    GoRouter router,
    UpdateHomeNavigationSnapshot? Function() capture,
  )
  body,
) {
  testWidgets(name, (tester) async {
    await initTestPreferences();
    FlutterSecureStorage.setMockInitialValues({});
    PlatformUI.debugIsDesktopOverride = false;
    AppMotionFx.debugAmbientLoopsEnabled = false;
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(400, 800);
    addTearDown(() {
      tester.view.reset();
      PlatformUI.debugIsDesktopOverride = null;
      AppMotionFx.debugAmbientLoopsEnabled = true;
    });

    final (:db, :overrides) = createTestOverrides(hasApiKey: false);
    final identity = LocalDataIdentity.authenticated('home-fixture');
    final notifications = AgentRunNotificationService(
      runs: const Stream.empty(),
      decodeMetadata: (_) => {},
      isSupportedPlatform: () => false,
    );
    final container = ProviderContainer(
      overrides: [
        ...overrides,
        localDataIdentityProvider.overrideWithBuild((_, _) => identity),
        localDataPartitionControllerProvider.overrideWithBuild(
          (_, _) => LocalDataPartitionState.ready(identity),
        ),
        isAppLockResolvedProvider.overrideWithValue(true),
        isAppLockedProvider.overrideWithValue(false),
        agentRunNotificationServiceProvider.overrideWithValue(notifications),
        hermesDesktopNotificationServiceProvider.overrideWithValue(null),
        hermesAndroidFcmBridgeProvider.overrideWithValue(null),
        hermesIosApnsBridgeProvider.overrideWithValue(null),
        backgroundChatStoreProvider.overrideWithValue(
          BackgroundChatStore(null),
        ),
      ],
    );
    final router = container.read(appRouterProvider);
    final navigation = container
        .read(updateFlowAdmissionProvider)
        .homeNavigation;
    try {
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp.router(
            routerConfig: router,
            theme: AppTheme.light,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
          ),
        ),
      );
      await _pumpRoutedHomeFrames(tester);
      await body(
        tester,
        router,
        () => navigation.capturePhoneHome(
          router.routerDelegate.currentConfiguration.uri,
        ),
      );
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await _pumpRoutedHomeFrames(tester);
      container.dispose();
      await tester.pump(Duration.zero);
      await notifications.dispose();
      await tester.runAsync(db.close);
      await tester.pump(Duration.zero);
    }
  });
}

Future<void> _pumpRoutedHomeFrames(WidgetTester tester) async {
  // Drain the route transition and asynchronous widget work inside the
  // navigator fixture's window, before Home's three-second startup dispatch.
  for (var frame = 0; frame < 30; frame++) {
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump(const Duration(milliseconds: 12));
  }
}

void _testProductionHomeOwnership() {
  testWidgets('production Home is uncovered after the retained lock exits', (
    tester,
  ) async {
    await _withProductionHome(tester, (fixture) async {
      final page = find.byType(ConversationsListScreen);
      final home = tester.element(page);
      expect(ModalRoute.of(home)?.isCurrent, isTrue);
      expect(
        find.ancestor(of: page, matching: find.byType(ChatApp)),
        findsOneWidget,
      );
      expect(
        find.ancestor(of: page, matching: find.byType(LockOverlay)),
        findsOneWidget,
      );
      expect(
        find.ancestor(of: page, matching: find.byType(ThemeRevealHost)),
        findsOneWidget,
      );
      expect(AppLayoutClass.of(home), AppLayoutClass.phone);
      expect(
        fixture.container.read(notificationRouteAdmissionProvider).pending,
        isFalse,
      );
      expect(
        fixture.container.read(syncUnlockStateProvider).status,
        SyncUnlockStatus.notApplicable,
      );
      expect(fixture.captureHome(), isNotNull);
      expect(ThemeRevealHost.isUncovered(home), isTrue);
      final firstLockCapture = LockOverlay.captureStrictInputAdmission(home)!;
      expect(firstLockCapture(), isTrue);

      fixture.lock.setLocked(true);
      await tester.pump();
      expect(firstLockCapture(), isFalse);
      final release = LockOverlay.retain(
        tester.element(find.byType(LockScreen)),
      );
      fixture.lock.setLocked(false);
      await tester.pump();
      expect(fixture.container.read(isAppLockedProvider), isFalse);
      expect(find.byType(LockScreen), findsOneWidget);
      expect(LockOverlay.captureStrictInputAdmission(home), isNull);

      release();
      await _pumpRoutedHomeFrames(tester);
      expect(find.byType(LockScreen), findsNothing);
      expect(tester.element(page), same(home));
      expect(firstLockCapture(), isFalse);
      expect(LockOverlay.captureStrictInputAdmission(home)?.call(), isTrue);
      expect(ThemeRevealHost.isUncovered(home), isTrue);
      expect(fixture.captureHome(), isNotNull);
    });
  });
}

void _testGenuineReturn() {
  testWidgets('genuine phone Home return checks Play and presents one offer', (
    tester,
  ) async {
    await _withProductionHome(tester, (fixture) async {
      final container = fixture.container;
      final page = find.byType(ConversationsListScreen);
      expect(tester.element(page).mounted, isTrue);
      final updateDialog = find.byType(AppDialog, skipOffstage: false);
      final binding = tester.binding;
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);

      // Use startup's notifier entry. The dart:io startup gate exits on Linux.
      final startup = container
          .read(updateNotifierProvider.notifier)
          .checkForUpdates();
      await _pumpRoutedHomeFrames(tester);
      expect(container.read(updateNotifierProvider).isChecking, isFalse);
      await startup;
      final selections = fixture.playCalls.where((method) => method == 'check');
      expect(selections.length, 1);
      expect(container.read(updateNotifierProvider).hasUpdate, isFalse);
      expect(updateDialog, findsNothing);
      final prefs = await SharedPreferences.getInstance();
      expect(await prefs.setInt('last_update_check', _expiredStamp), isTrue);
      fixture.offerBuild = 6;

      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await _pumpRoutedHomeFrames(tester);
      expect(selections.length, 1);

      for (final phase in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        binding.handleAppLifecycleStateChanged(phase);
      }
      await _pumpRoutedHomeFrames(tester);
      expect(selections.length, 2);
      expect(
        container.read(updateNotifierProvider).lastResult?.latestBuildCode,
        6,
      );
      expect(updateDialog, findsOneWidget);
    });
  });
}

void _testReturnControls() {
  testWidgets(
    'detach cancels the edge and a new return can offer without a build',
    (tester) async {
      await _withProductionHome(tester, (fixture) async {
        fixture.offerWithoutBuild = true;
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await _pumpReturn(tester, detach: true);
        expect(fixture.playCalls, isEmpty);
        expect(find.byType(AppDialog), findsNothing);

        await _pumpReturn(tester);
        final offer = fixture.container
            .read(updateNotifierProvider)
            .lastResult!;
        expect(offer.updateAvailable, isTrue);
        expect(offer.updateInfo?.hasReleaseVersion, isFalse);
        expect(offer.latestBuildCode, isNull);
        expect(fixture.playCalls.where((method) => method == 'check'), [
          'check',
        ]);
        expect(find.byType(AppDialog, skipOffstage: false), findsOneWidget);
      });
    },
  );

  testWidgets('returns while checking or Ready do not check or present', (
    tester,
  ) async {
    await _withProductionHome(tester, (fixture) async {
      final container = fixture.container;
      fixture.offerBuild = 6;
      fixture.offerReady = true;
      final releaseSelection = fixture.releaseSelection = Completer<void>();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      final checking = container
          .read(updateNotifierProvider.notifier)
          .checkForUpdates();
      await _pumpRoutedHomeFrames(tester);
      final selections = fixture.playCalls.where((method) => method == 'check');
      expect(selections.length, 1);
      expect(container.read(updateNotifierProvider).isChecking, isTrue);
      await _pumpReturn(tester);
      expect(selections.length, 1);
      expect(find.byType(AppDialog), findsNothing);

      releaseSelection.complete();
      await _pumpRoutedHomeFrames(tester);
      expect(container.read(updateNotifierProvider).playUpdateReady, isTrue);
      await checking;
      expect(find.byType(AppDialog), findsNothing);
      await _pumpReturn(tester);
      expect(selections.length, 1);
      expect(find.byType(AppDialog), findsNothing);
    });
  });
}

void _testDirectApkReturn() {
  for (final (version, build, dialogs) in [('1.1.0', 2, 1), ('1.0.0', 1, 0)]) {
    testWidgets('direct APK return with signed manifest $version+$build', (
      tester,
    ) async {
      final signed = await tester.runAsync(
        () => _signDirectApkManifest(version, build),
      );
      final (response, verifier) = signed!;
      final manifest = UpdateManifestAdapter()
        ..pendingResponse = Future.value(response);
      await initTestPreferences(
        values: {'last_update_check': DateTime.now().millisecondsSinceEpoch},
      );
      await _withProductionHome(
        tester,
        (fixture) async {
          expect(manifest.requests, 0);
          await _pumpReturn(tester);

          expect(manifest.requests, 1);
          expect(fixture.playCalls, isEmpty);
          final result = fixture.container
              .read(updateNotifierProvider)
              .lastResult;
          expect(result?.error, isNull);
          expect(result?.currentBuildNumber, 1);
          expect(result?.updateAvailable, dialogs == 1);
          expect(find.byType(AppDialog), findsNWidgets(dialogs));
        },
        useExistingPreferences: true,
        manifest: manifest,
        directAndroid: true,
        manifestVerifier: verifier,
      );
    });
  }

  for (final (label, later, version, build, requiredUpdate, dialogs, openChat)
      in [
        ('Later suppresses the same APK', true, '1.1.0', 2, false, 0, false),
        ('Back suppresses the same APK', false, '1.1.0', 2, false, 0, false),
        ('Back allows a newer APK', false, '1.2.0', 3, false, 1, false),
        ('Back allows a newly required APK', false, '1.1.0', 2, true, 1, false),
        (
          'A required APK waits for Home after Back',
          false,
          '1.1.0',
          2,
          true,
          1,
          true,
        ),
      ]) {
    testWidgets('$label when startup overlaps a return', (tester) async {
      final (returnResponse, verifier) = (await tester.runAsync(
        () => _signDirectApkManifest('1.1.0', 2),
      ))!;
      final (startupResponse, _) = (await tester.runAsync(
        () => _signDirectApkManifest(
          version,
          build,
          requiredUpdate: requiredUpdate,
        ),
      ))!;
      final manifest = UpdateManifestAdapter()
        ..pendingResponse = Future.value(returnResponse);
      final start = tester.binding.clock.now();
      await _withProductionHome(
        tester,
        (fixture) async {
          await _pumpReturn(tester);
          expect(manifest.requests, 1);
          expect(_allUpdateDialogs, findsOneWidget);

          final reply = Completer<ResponseBody>();
          manifest.pendingResponse = reply.future;
          const startupDelay = Duration(seconds: 3);
          final elapsed = tester.binding.clock.now().difference(start);
          expect(elapsed, lessThan(startupDelay));
          await tester.pump(startupDelay - elapsed);
          await _pumpRoutedHomeFrames(tester);
          expect(manifest.requests, 2);
          expect(fixture.playCalls, isEmpty);
          expect(
            fixture.container.read(updateNotifierProvider).isChecking,
            isTrue,
          );

          if (later) {
            await tester.tap(find.text('Remind Me Later'));
          } else {
            expect(await tester.binding.handlePopRoute(), isTrue);
          }
          await _pumpRoutedHomeFrames(tester);
          expect(_allUpdateDialogs, findsNothing);
          expect(fixture.captureHome(), isNotNull);

          if (openChat) {
            fixture.router.go(NewChatRoute.path);
            await _pumpRoutedHomeFrames(tester);
            expect(find.byType(ChatScreen), findsOneWidget);
            expect(fixture.captureHome(), isNull);
          }

          reply.complete(startupResponse);
          await _pumpRoutedHomeFrames(tester);
          expect(
            fixture.container.read(updateNotifierProvider).isChecking,
            isFalse,
          );
          await tester.pump(const Duration(milliseconds: 500));
          await _pumpRoutedHomeFrames(tester);
          if (openChat) {
            expect(_allUpdateDialogs, findsNothing);
            final chat = ModalRoute.of(
              tester.element(find.byType(ChatScreen)),
            )!;
            fixture.router.go(HomeRoute.path);
            await tester.pump();
            await tester.pump(chat.reverseTransitionDuration);
            await _pumpRoutedHomeFrames(tester);
            expect(chat.navigator, isNull);
            expect(find.text('Required Update'), findsOneWidget);
          }
          expect(_allUpdateDialogs, findsNWidgets(dialogs));
          final state = fixture.container.read(updateNotifierProvider);
          expect(state.hasUpdate, !later);
          expect(state.isForced, requiredUpdate);
        },
        manifest: manifest,
        directAndroid: true,
        manifestVerifier: verifier,
        extraOverrides: [
          homeShellAndroidStartupUpdatesProvider.overrideWithValue(true),
        ],
      );
    });
  }

  for (final (action, requiredUpdate, build, cover) in [
    ('Back', true, 2, null),
    ('Remind Me Later', true, 2, null),
    ('Skip This Version', true, 2, null),
    ('Back', true, 2, 'chat'),
    ('Back', true, 2, 'lock'),
    ('Back', false, 2, null),
    ('barrier', false, 2, null),
    ('Remind Me Later', false, 3, null),
  ]) {
    final update = requiredUpdate
        ? 'required APK'
        : 'optional APK build $build';
    testWidgets(
      'startup returns $update before $action${cover == null ? '' : ' with $cover'}',
      (tester) async {
        final (returnResponse, verifier) = (await tester.runAsync(
          () => _signDirectApkManifest('1.1.0', 2),
        ))!;
        final (startupResponse, _) = (await tester.runAsync(
          () => _signDirectApkManifest(
            '1.1.0',
            build,
            requiredUpdate: requiredUpdate,
          ),
        ))!;
        final manifest = UpdateManifestAdapter()
          ..pendingResponse = Future.value(returnResponse);
        final start = tester.binding.clock.now();
        await _withProductionHome(
          tester,
          (fixture) async {
            await _pumpReturn(tester);
            expect(manifest.requests, 1);
            expect(_allUpdateDialogs, findsOneWidget);
            expect(find.text('Remind Me Later'), findsOneWidget);

            final reply = Completer<ResponseBody>();
            manifest.pendingResponse = reply.future;
            final elapsed = tester.binding.clock.now().difference(start);
            await tester.pump(const Duration(seconds: 3) - elapsed);
            await _pumpRoutedHomeFrames(tester);
            expect(manifest.requests, 2);
            expect(fixture.playCalls, isEmpty);
            expect(
              fixture.container.read(updateNotifierProvider).isChecking,
              isTrue,
            );

            reply.complete(startupResponse);
            await _pumpRoutedHomeFrames(tester);
            await tester.pump(const Duration(milliseconds: 500));
            await _pumpRoutedHomeFrames(tester);
            expect(_allUpdateDialogs, findsOneWidget);
            expect(find.text('Remind Me Later'), findsOneWidget);
            expect(
              fixture.container.read(updateNotifierProvider).isForced,
              requiredUpdate,
            );

            switch (action) {
              case 'Back':
                expect(await tester.binding.handlePopRoute(), isTrue);
              case 'barrier':
                await tester.tapAt(const Offset(5, 5));
              default:
                await tester.tap(find.text(action));
            }
            if (cover == 'chat') fixture.router.go(NewChatRoute.path);
            if (cover == 'lock') fixture.lock.setLocked(true);
            await _pumpRoutedHomeFrames(tester);
            if (cover == 'chat') {
              expect(
                fixture.router.routerDelegate.currentConfiguration.uri.path,
                NewChatRoute.path,
              );
              expect(_allUpdateDialogs, findsNothing);
              final chat = ModalRoute.of(
                tester.element(find.byType(ChatScreen)),
              )!;
              fixture.router.go(HomeRoute.path);
              await tester.pump();
              await tester.pump(chat.reverseTransitionDuration);
              await _pumpRoutedHomeFrames(tester);
              expect(chat.navigator, isNull);
            }
            if (cover == 'lock') {
              expect(_allUpdateDialogs, findsNothing);
              final release = LockOverlay.retain(
                tester.element(find.byType(LockScreen)),
              );
              fixture.lock.setLocked(false);
              await _pumpRoutedHomeFrames(tester);
              expect(find.byType(LockScreen), findsOneWidget);
              expect(_allUpdateDialogs, findsNothing);
              release();
            }
            if (cover == 'lock') await _pumpRoutedHomeFrames(tester);

            final dialogCount = requiredUpdate || build != 2 ? 1 : 0;
            expect(_allUpdateDialogs, findsNWidgets(dialogCount));
            final state = fixture.container.read(updateNotifierProvider);
            expect(state.hasUpdate, isTrue);
            expect(state.lastResult?.latestBuildCode, build);
            if (requiredUpdate) {
              expect(find.text('Remind Me Later'), findsNothing);
              expect(find.text('Skip This Version'), findsNothing);
              expect(find.text('Required Update'), findsOneWidget);
              expect(find.text('Download & Install'), findsOneWidget);
              expect(await tester.binding.handlePopRoute(), isTrue);
              await _pumpRoutedHomeFrames(tester);
              expect(_allUpdateDialogs, findsOneWidget);
            }
          },
          manifest: manifest,
          directAndroid: true,
          manifestVerifier: verifier,
          extraOverrides: [
            homeShellAndroidStartupUpdatesProvider.overrideWithValue(true),
          ],
        );
      },
    );
  }
}

Future<(ResponseBody, UpdateManifestVerifier)> _signDirectApkManifest(
  String version,
  int build, {
  bool requiredUpdate = false,
}) => _signManifest({
  'manifest_version': 2,
  'windows_update_enabled': false,
  'version': version,
  'build_number': build,
  'android_version': version,
  'android_build_number': build,
  if (requiredUpdate) 'android_min_version': version,
  'android_download_url':
      'https://releases.unboundchat.net/v$version/android/'
      'UnboundChat-$version+$build-direct.apk',
  'android_file_size': 11,
  'android_sha256': 'b' * 64,
});

Future<void> _pumpReturn(WidgetTester tester, {bool detach = false}) async {
  _signalReturn(tester, detach: detach);
  await _pumpRoutedHomeFrames(tester);
}

void _signalReturn(WidgetTester tester, {bool detach = false}) {
  final binding = tester.binding;
  for (final phase in [
    AppLifecycleState.inactive,
    AppLifecycleState.hidden,
    AppLifecycleState.paused,
    if (detach)
      AppLifecycleState.detached
    else ...[
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
    ],
    AppLifecycleState.resumed,
  ]) {
    binding.handleAppLifecycleStateChanged(phase);
  }
}

const _shellPlayChannel = MethodChannel('com.marko.unboundchat/play_update');

class _ProductionHomeFixture {
  _ProductionHomeFixture(this.container, this.lock);

  final ProviderContainer container;
  final _ProductionHomeLock lock;
  final playCalls = <String>[];
  final mountStatuses = <Completer<Map<String, Object?>>>[];
  int? knownNegativeBuild;
  int? offerBuild;
  bool offerWithoutBuild = false;
  bool offerReady = false;
  Completer<void>? releaseSelection;
  Completer<Map<String, Object?>>? downloadReady;

  Map<String, Object?> downloadOperation(String phase) => {
    'id': 'return-download',
    'immediate': false,
    'phase': phase,
    'versionCode': offerBuild,
  };

  GoRouter get router => container.read(appRouterProvider);

  UpdateHomeNavigationSnapshot? captureHome() => container
      .read(updateFlowAdmissionProvider)
      .homeNavigation
      .capturePhoneHome(router.routerDelegate.currentConfiguration.uri);

  Future<Object?> handlePlayCall(MethodCall call) async {
    playCalls.add(call.method);
    if (call.method == 'check') await releaseSelection?.future;
    final build = offerBuild;
    return switch (call.method) {
      'check' when build != null || offerWithoutBuild => {
        'available': true,
        'availabilityKnown': true,
        'flexibleAllowed': true,
        'immediateAllowed': false,
        'downloaded': offerReady,
        'inProgress': false,
        'versionCode': build,
        'priority': 0,
        'lease': 'selection',
      },
      'check' when knownNegativeBuild != null => {
        'available': false,
        'availabilityKnown': true,
        'flexibleAllowed': false,
        'immediateAllowed': false,
        'downloaded': false,
        'inProgress': false,
        'versionCode': knownNegativeBuild,
        'priority': 0,
      },
      'check' => throw PlatformException(code: 'unavailable'),
      'launch' when downloadReady != null => downloadOperation('downloading'),
      'observe' when downloadReady != null => downloadReady!.future,
      'reconcile' when mountStatuses.isNotEmpty =>
        mountStatuses.removeAt(0).future,
      'reconcile' => {'status': 'ok', 'operation': null},
      _ => throw MissingPluginException(call.method),
    };
  }
}

class _ProductionHomeLock extends AppLockService {
  @override
  AppLockState build() => const AppLockState(isResolved: true, isLocked: false);

  @override
  Future<int> getPinLength() async => 4;

  void setLocked(bool locked) => state = state.copyWith(isLocked: locked);
}

Future<void> _withProductionHome(
  WidgetTester tester,
  Future<void> Function(_ProductionHomeFixture) body, {
  LocalDataIdentity identity = const LocalDataIdentity.guest(),
  List<Override> extraOverrides = const [],
  bool omitLockOwner = false,
  bool newerManifest = false,
  bool useExistingPreferences = false,
  UpdateManifestAdapter? manifest,
  bool directAndroid = false,
  UpdateManifestVerifier? manifestVerifier,
}) async {
  if (!useExistingPreferences) {
    await initTestPreferences(values: {'last_update_check': _expiredStamp});
  }
  FlutterSecureStorage.setMockInitialValues({});
  PlatformUI.debugIsDesktopOverride = false;
  AppMotionFx.debugAmbientLoopsEnabled = false;
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(400, 800);
  addTearDown(() {
    tester.view.reset();
    PlatformUI.debugIsDesktopOverride = null;
    AppMotionFx.debugAmbientLoopsEnabled = true;
  });

  final (:db, :overrides) = createTestOverrides(hasApiKey: false);
  final notifications = AgentRunNotificationService(
    runs: const Stream.empty(),
    decodeMetadata: (_) => {},
    isSupportedPlatform: () => false,
  );
  final dio = Dio()
    ..httpClientAdapter = UpdateManifestAdapter(newer: newerManifest);
  if (manifest != null) dio.httpClientAdapter = manifest;
  final lock = _ProductionHomeLock();
  // Keep unrelated sync and runtime work behind the startup migration until
  // the fixture unmounts. Startup's update check runs independently.
  final runtimeMigration = Completer<void>();
  final container = ProviderContainer(
    overrides: [
      ...overrides,
      ...extraOverrides,
      localDataIdentityProvider.overrideWithBuild((_, _) => identity),
      localDataPartitionControllerProvider.overrideWithBuild(
        (_, _) => LocalDataPartitionState.ready(identity),
      ),
      appLockServiceProvider.overrideWith(() => lock),
      agentRunNotificationServiceProvider.overrideWithValue(notifications),
      hermesDesktopNotificationServiceProvider.overrideWithValue(null),
      hermesAndroidFcmBridgeProvider.overrideWithValue(null),
      hermesIosApnsBridgeProvider.overrideWithValue(null),
      hermesRelaySessionProvider.overrideWith((_) async => null),
      hermesE2eStartupProvider.overrideWith((_) {}),
      backgroundChatStoreProvider.overrideWithValue(BackgroundChatStore(null)),
      runtimeV2DataMigrationProvider.overrideWith(
        (_) => runtimeMigration.future,
      ),
      workspaceFileStoreProvider.overrideWith(
        (_) async => FakeWorkspaceFileStore(),
      ),
      appUpdateServiceProvider.overrideWithValue(
        AppUpdateService(
          dio: dio,
          isAndroid: () => true,
          isWindows: () => false,
          isDirectAndroid: () => directAndroid,
          manifestVerifier: manifestVerifier,
        ),
      ),
    ],
  );
  final fixture = _ProductionHomeFixture(container, lock);
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(_shellPlayChannel, fixture.handlePlayCall);
  debugDefaultTargetPlatformOverride = TargetPlatform.android;
  try {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: omitLockOwner
            ? MaterialApp.router(
                routerConfig: fixture.router,
                theme: AppTheme.light,
                localizationsDelegates: AppLocalizations.localizationsDelegates,
                supportedLocales: AppLocalizations.supportedLocales,
                builder: (_, child) => ThemeRevealHost(child: child!),
              )
            : const ChatApp(),
      ),
    );
    await _pumpRoutedHomeFrames(tester);
    await body(fixture);
  } finally {
    debugDefaultTargetPlatformOverride = null;
    await tester.pumpWidget(const SizedBox.shrink());
    runtimeMigration.complete();
    await _pumpRoutedHomeFrames(tester);
    container.dispose();
    await tester.pump(Duration.zero);
    await notifications.dispose();
    await tester.runAsync(db.close);
    await tester.pump(Duration.zero);
    dio.close(force: true);
    messenger.setMockMethodCallHandler(_shellPlayChannel, null);
  }
}

void _testHeldReturnReplies() {
  testWidgets('Back leaves a fallback that blocks a genuine Home return', (
    tester,
  ) async {
    _installStampBackend();
    await _withProductionHome(
      tester,
      (fixture) async {
        final fallback = await _checkStartupFallback(tester, fixture);
        final original = await _showStartupFallback(tester);
        expect(await tester.binding.handlePopRoute(), isTrue);
        await _pumpRoutedHomeFrames(tester);
        await original.completed;
        expect(original.navigator, isNull);
        expect(fixture.captureHome(), isNotNull);
        expect(
          fixture.container.read(updateNotifierProvider).lastResult,
          same(fallback),
        );

        final callsBeforeReturn = List<String>.of(fixture.playCalls);
        fixture.offerBuild = 6;
        _signalReturn(tester);
        expect(
          fixture.container.read(updateNotifierProvider).isChecking,
          isFalse,
        );
        await _pumpRoutedHomeFrames(tester);

        expect(fixture.playCalls, callsBeforeReturn);
        expect(
          fixture.container.read(updateNotifierProvider).lastResult,
          same(fallback),
        );
        expect(_allUpdateDialogs, findsNothing);
      },
      newerManifest: true,
      useExistingPreferences: true,
    );
  });

  for (final openDuringWrite in [false, true]) {
    testWidgets(
      openDuringWrite
          ? 'a retired status restores an offer opened during the return stamp write'
          : 'a retired status restores an offer opened before the return reply',
      (tester) async {
        final backend = _installStampBackend();
        await _withProductionHome(
          tester,
          (fixture) async {
            await _checkStartupFallback(tester, fixture);
            final oldMount = Completer<Map<String, Object?>>();
            final aboutMount = Completer<Map<String, Object?>>();
            fixture.mountStatuses.addAll([oldMount, aboutMount]);
            final original = await _showStartupFallback(tester);
            expect(fixture.playCalls, ['check', 'reconcile']);
            expect(oldMount.isCompleted, isFalse);

            await tester.tap(find.text('Remind Me Later'));
            await _pumpRoutedHomeFrames(tester);
            await original.completed;
            final container = fixture.container;
            final dismissed = container.read(updateNotifierProvider);
            expect(dismissed.lastResult, isNotNull);
            expect(dismissed.hasUpdate, isFalse);
            expect(dismissed.playAction, isNull);
            expect(fixture.captureHome(), isNotNull);

            final selection = fixture.releaseSelection = Completer<void>();
            fixture.knownNegativeBuild = 3;
            await _pumpReturn(tester);
            expect(container.read(updateNotifierProvider).isChecking, isTrue);
            expect(fixture.playCalls, ['check', 'reconcile', 'check']);
            oldMount.complete(_retainedFailure);
            await _pumpRoutedHomeFrames(tester);
            final restored = container.read(updateNotifierProvider).lastResult!;
            expect(restored.updateAvailable, isTrue);
            expect(restored.playAction, PlayUpdateAction.restart);
            expect(restored.playOperation?.phase, StoreUpdatePhase.failed);
            expect(restored.playOperation?.completionAttempt, 1);
            expect(restored.playOperation?.versionCode, 2);
            expect(_allUpdateDialogs, findsNothing);

            final acknowledgement = backend.acknowledgement = Completer<bool>();
            try {
              if (openDuringWrite) {
                await _reachHeldReturnWrite(
                  tester,
                  fixture,
                  backend,
                  selection,
                );
                expect(_allUpdateDialogs, findsNothing);
              }
              final route = await _openShellAboutOffer(tester, fixture);
              expect(route.isCurrent, isTrue);
              expect(fixture.playCalls, [
                'check',
                'reconcile',
                'check',
                'reconcile',
              ]);
              expect(aboutMount.isCompleted, isFalse);
              if (!openDuringWrite) {
                await _reachHeldReturnWrite(
                  tester,
                  fixture,
                  backend,
                  selection,
                );
              }
              expect(
                container.read(updateNotifierProvider).lastResult,
                same(restored),
              );
              acknowledgement.complete(true);
              await _pumpRoutedHomeFrames(tester);

              final settled = container.read(updateNotifierProvider);
              expect(settled.isChecking, isFalse);
              expect(_restartUpdateDialog, findsOneWidget);
              expect(settled.lastResult, same(restored));
              expect(settled.error, AppErrorCode.apiUnclassified);
              expect(route.isCurrent, isTrue);
              expect(
                ModalRoute.of(tester.element(_allUpdateDialogs)),
                same(route),
              );
              expect(_allUpdateDialogs, findsOneWidget);
              expect(aboutMount.isCompleted, isFalse);
              expect(backend.storedStamp, backend.attempts.last);
              expect(fixture.playCalls, [
                'check',
                'reconcile',
                'check',
                'reconcile',
              ]);
            } finally {
              if (!selection.isCompleted) selection.complete();
              if (!acknowledgement.isCompleted) acknowledgement.complete(true);
              aboutMount.complete(const {
                'status': 'unavailable',
                'operation': null,
              });
              await _pumpRoutedHomeFrames(tester);
            }
          },
          newerManifest: true,
          useExistingPreferences: true,
        );
      },
    );
  }
}

const _retainedFailure = {
  'status': 'unavailable',
  'operation': {
    'id': 'retained',
    'immediate': false,
    'phase': 'failed',
    'versionCode': 2,
    'completionAttempt': 1,
    'completionFailed': true,
  },
};

Finder get _allUpdateDialogs => find.byType(AppDialog, skipOffstage: false);

Finder get _restartUpdateDialog => find.byWidgetPredicate(
  (widget) => widget is AppDialog && widget.title == 'Restart to update',
  description: 'AppDialog titled Restart to update',
  skipOffstage: false,
);

Future<UpdateCheckResult> _checkStartupFallback(
  WidgetTester tester,
  _ProductionHomeFixture fixture,
) async {
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  final checking = fixture.container
      .read(updateNotifierProvider.notifier)
      .checkForUpdates();
  await _pumpRoutedHomeFrames(tester);
  final state = fixture.container.read(updateNotifierProvider);
  expect(state.isChecking, isFalse);
  await checking;
  expect(fixture.playCalls, ['check']);
  final fallback = state.lastResult!;
  expect(fallback.updateAvailable, isTrue);
  expect(fallback.isForced, isFalse);
  expect(fallback.playAction, isNull);
  expect(fallback.playStatusUnknown, isTrue);
  expect(fallback.updateInfo?.version, '1.1.0');
  final preferences = await SharedPreferences.getInstance();
  expect(await preferences.setInt('last_update_check', _expiredStamp), isTrue);
  return fallback;
}

Future<TransitionRoute<dynamic>> _showStartupFallback(
  WidgetTester tester,
) async {
  // The native startup platform gate is unreachable on Linux. Use its dialog
  // helper against the same mounted shell and provider container.
  final shell = tester.element(find.byType(HomeShellGate));
  showUpdateDialog(shell, shell as WidgetRef);
  await _pumpRoutedHomeFrames(tester);
  expect(find.text('Version 1.1.0 Available'), findsOneWidget);
  return ModalRoute.of(tester.element(_allUpdateDialogs))!;
}

Future<TransitionRoute<dynamic>> _openShellAboutOffer(
  WidgetTester tester,
  _ProductionHomeFixture fixture,
) async {
  final navigator = fixture.captureHome()!.root.route.navigator!;
  // About registers this tile only on native Android or Windows. Mount the
  // real tile as in the cached-About fixture, in the running app's container.
  unawaited(
    navigator.push(
      MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: CheckForUpdatesTile()),
      ),
    ),
  );
  await _pumpRoutedHomeFrames(tester);
  final tile = find.byType(CheckForUpdatesTile);
  await tester.tap(tile);
  await _pumpRoutedHomeFrames(tester);
  expect(_restartUpdateDialog, findsOneWidget);
  return ModalRoute.of(tester.element(_restartUpdateDialog))!;
}

Future<void> _reachHeldReturnWrite(
  WidgetTester tester,
  _ProductionHomeFixture fixture,
  _UpdateStampBackend backend,
  Completer<void> selection,
) async {
  selection.complete();
  await _pumpRoutedHomeFrames(tester);
  expect(backend.attempts, [_expiredStamp, greaterThan(_expiredStamp)]);
  expect(backend.storedStamp, _expiredStamp);
  expect(fixture.container.read(updateNotifierProvider).isChecking, isTrue);
}

void _testReturnHandoffOwnership() {
  testWidgets(
    'a superseded return offer cannot be presented from observation',
    (tester) async {
      await _withProductionHome(tester, (fixture) async {
        final container = fixture.container;
        final notifier = container.read(updateNotifierProvider.notifier);
        final home = fixture.captureHome();
        expect(home, isNotNull);
        fixture.offerBuild = 6;
        UpdateCheckResult? published;
        final listener = container.listen(updateNotifierProvider, (
          previous,
          next,
        ) {
          if (previous?.isChecking == true && next.hasUpdate) {
            published = next.lastResult;
            notifier.dismiss();
          }
        });
        addTearDown(listener.close);

        await _pumpReturn(tester);

        expect(published?.latestBuildCode, 6);
        final settled = container.read(updateNotifierProvider);
        expect(settled.hasUpdate, isFalse);
        expect(settled.lastResult, isNot(same(published)));
        expect(fixture.captureHome(), home);
        expect(fixture.playCalls, ['check']);
        expect(_allUpdateDialogs, findsNothing);
      });
    },
  );

  testWidgets('notification ownership at publication prevents a return push', (
    tester,
  ) async {
    await _withProductionHome(tester, (fixture) async {
      final container = fixture.container;
      final notification = container.read(notificationRouteAdmissionProvider);
      final home = fixture.captureHome();
      expect(home, isNotNull);
      expect(notification.pending, isFalse);
      fixture.offerBuild = 6;
      final selection = fixture.releaseSelection = Completer<void>();
      UpdateCheckResult? published;
      VoidCallback? release;
      final listener = container.listen(updateNotifierProvider, (
        previous,
        next,
      ) {
        if (previous?.isChecking == true && next.hasUpdate) {
          published = next.lastResult;
          release = notification.accept();
        }
      });
      addTearDown(listener.close);

      await _pumpReturn(tester);
      expect(fixture.playCalls, ['check']);
      expect(container.read(updateNotifierProvider).isChecking, isTrue);
      expect(notification.pending, isFalse);
      selection.complete();
      // Settle the check before the notification owner paints its cover.
      await tester.idle();

      expect(published?.latestBuildCode, 6);
      expect(
        container.read(updateNotifierProvider).lastResult,
        same(published),
      );
      expect(notification.pending, isTrue);
      expect(fixture.captureHome(), home);
      expect(_allUpdateDialogs, findsNothing);
      await _pumpRoutedHomeFrames(tester);
      expect(_allUpdateDialogs, findsNothing);
      release!();
      await _pumpRoutedHomeFrames(tester);
      expect(notification.pending, isFalse);
      expect(fixture.playCalls, ['check']);
      expect(_allUpdateDialogs, findsNothing);
    });
  });
}

void _testSilentReturnLayouts() {
  testWidgets('manual Guest import and its last painted frame block returns', (
    tester,
  ) async {
    final identity = LocalDataIdentity.authenticated(
      'guest-import-home-fixture',
    );
    final database = AppDatabase.forTesting(
      NativeDatabase.memory(),
      localDataIdentity: identity,
    );
    addTearDown(database.close);
    final service = _guestImportService(database, identity);
    await _withProductionHome(
      tester,
      (fixture) async {
        final shell = tester.element(find.byType(HomeShellGate));
        final importResult = Completer<LegacyGuestImportResult>();
        final details = showLegacyGuestWorkspaceDetails(
          context: shell,
          ref: shell as WidgetRef,
          detection: const LegacyGuestWorkspaceDetection(
            hasLegacyData: true,
            rowCount: 1,
            targetIsEmpty: true,
            choice: null,
          ),
          importGuestWorkspace: () => importResult.future,
        );
        await _pumpRoutedHomeFrames(tester);
        await tester.tap(find.text('Import into this account'));
        await _pumpRoutedHomeFrames(tester);

        final overlay = find.byType(LegacyGuestImportProgressOverlay);
        expect(overlay, findsOneWidget);
        expect(fixture.captureHome(), isNotNull);
        fixture.offerBuild = 6;
        await _pumpReturn(tester);
        _expectNoReturnOffer(fixture);

        importResult.complete(_importedGuestWorkspace);
        await details;
        expect(overlay, findsOneWidget);
        _signalReturn(tester);
        expect(
          fixture.container.read(updateNotifierProvider).isChecking,
          isFalse,
        );
        await _pumpRoutedHomeFrames(tester);
        expect(overlay, findsNothing);
        await _expectFreshReturnOffer(tester, fixture);
      },
      identity: identity,
      extraOverrides: [
        legacyGuestWorkspaceServiceProvider.overrideWithValue(service),
        legacyGuestWorkspaceDetectionProvider.overrideWith(
          (_) async => const LegacyGuestWorkspaceDetection(
            hasLegacyData: false,
            rowCount: 0,
            targetIsEmpty: true,
            choice: null,
          ),
        ),
        localDataSyncConfirmationProvider.overrideWith(
          () => _GuestConfirmation(identity),
        ),
      ],
    );
  });

  testWidgets('Android split Home consumes the edge until a new phone return', (
    tester,
  ) async {
    await _withProductionHome(tester, (fixture) async {
      expect(fixture.captureHome(), isNotNull);
      tester.view.physicalSize = const Size(1200, 900);
      await _pumpRoutedHomeFrames(tester);
      expect(fixture.router.routerDelegate.currentConfiguration.uri.path, '/');
      final split = tester.element(find.byType(ChatScreen));
      expect(AppLayoutClass.of(split), AppLayoutClass.splitTouch);

      fixture.offerBuild = 6;
      await _pumpReturn(tester);
      _expectNoReturnOffer(fixture);

      tester.view.physicalSize = const Size(400, 800);
      await _pumpRoutedHomeFrames(tester);
      await _expectFreshReturnOffer(tester, fixture);
    });
  });

  testWidgets('a popped dialog blocks returns while its exit still paints', (
    tester,
  ) async {
    await _withProductionHome(tester, (fixture) async {
      final home = fixture.captureHome()!.workspace.route;
      final navigator = home.navigator!;
      final cover = DialogRoute<void>(
        context: navigator.context,
        builder: (_) => const Text('Retiring cover'),
      );
      unawaited(navigator.push(cover));
      await _pumpRoutedHomeFrames(tester);
      fixture.offerBuild = 6;
      await _pumpReturn(tester);
      _expectNoReturnOffer(fixture);

      navigator.pop();
      await tester.pump();
      expect(home.isCurrent, isTrue);
      expect(find.text('Retiring cover'), findsOneWidget);
      _signalReturn(tester);
      expect(
        fixture.container.read(updateNotifierProvider).isChecking,
        isFalse,
      );

      await _pumpRoutedHomeFrames(tester);
      await cover.completed;
      expect(find.text('Retiring cover'), findsNothing);
      await _expectFreshReturnOffer(tester, fixture);
    });
  });
}

void _testSilentReturnTheme() {
  testWidgets(
    'a system brightness reveal keeps returns silent through clear paint',
    (tester) async {
      tester.platformDispatcher.platformBrightnessTestValue = Brightness.light;
      addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
      await _withProductionHome(
        tester,
        (fixture) async {
          final home = tester.element(find.byType(ConversationsListScreen));
          expect(ThemeRevealHost.isUncovered(home), isTrue);
          final overlay = find.byKey(const ValueKey('themeRevealOverlay'));
          tester.platformDispatcher.platformBrightnessTestValue =
              Brightness.dark;
          await tester.pump();
          expect(overlay, findsOneWidget);
          expect(fixture.captureHome(), isNotNull);
          fixture.offerBuild = 6;
          _signalReturn(tester);
          expect(
            fixture.container.read(updateNotifierProvider).isChecking,
            isFalse,
          );
          await tester.pump();
          _expectNoReturnOffer(fixture);

          bool? checkingBeforeClearPaint;
          tester.binding.addPostFrameCallback((_) {
            _signalReturn(tester);
            checkingBeforeClearPaint = fixture.container
                .read(updateNotifierProvider)
                .isChecking;
          });
          await tester.pump(
            AppMotionFx.themeReveal + const Duration(milliseconds: 1),
          );
          expect(checkingBeforeClearPaint, isFalse);
          await _pumpRoutedHomeFrames(tester);
          expect(overlay, findsNothing);
          expect(ThemeRevealHost.isUncovered(home), isTrue);
          await _expectFreshReturnOffer(tester, fixture);
        },
        extraOverrides: [
          themeSettingsProvider.overrideWithBuild(
            (_, _) => const ThemeSettings(mode: AppThemeMode.system),
          ),
        ],
      );
    },
  );
}

void _testSilentReturnOwners() {
  testWidgets('a retained lock exit blocks returns until a fresh edge', (
    tester,
  ) async {
    await _withProductionHome(tester, (fixture) async {
      fixture.offerBuild = 6;
      fixture.lock.setLocked(true);
      await tester.pump();
      await _pumpReturn(tester);
      _expectNoReturnOffer(fixture);

      final release = LockOverlay.retain(
        tester.element(find.byType(LockScreen)),
      );
      fixture.lock.setLocked(false);
      await tester.pump();
      expect(fixture.container.read(isAppLockedProvider), isFalse);
      expect(find.byType(LockScreen), findsOneWidget);
      expect(fixture.captureHome(), isNotNull);
      await _pumpReturn(tester);
      _expectNoReturnOffer(fixture);

      release();
      await _pumpRoutedHomeFrames(tester);
      expect(find.byType(LockScreen), findsNothing);
      await _expectFreshReturnOffer(tester, fixture);
    });
  });

  testWidgets('a routed Home with no lock owner cannot admit a return', (
    tester,
  ) async {
    await _withProductionHome(tester, (fixture) async {
      final home = tester.element(find.byType(ConversationsListScreen));
      expect(fixture.captureHome(), isNotNull);
      expect(ThemeRevealHost.isUncovered(home), isTrue);
      expect(fixture.container.read(isAppLockResolvedProvider), isTrue);
      expect(fixture.container.read(isAppLockedProvider), isFalse);
      expect(LockOverlay.captureStrictInputAdmission(home), isNull);
      fixture.offerBuild = 6;
      await _pumpReturn(tester);
      _expectNoReturnOffer(fixture);
    }, omitLockOwner: true);
  });

  testWidgets(
    'pending identity and notification owners each consume the edge',
    (tester) async {
      await _withProductionHome(tester, (fixture) async {
        fixture.offerBuild = 6;
        final identity = fixture.container.read(localDataIdentityProvider);
        final identityActions = fixture.container.read(
          pendingIdentityActionProvider.notifier,
        );
        final pending = PendingIdentityAction(
          kind: PendingIdentityActionKind.enableSync,
          requestedFromIdentity: identity,
          requestedAt: DateTime.now(),
        );
        identityActions.record(pending);
        expect(fixture.captureHome(), isNotNull);
        await _pumpReturn(tester);
        _expectNoReturnOffer(fixture);
        identityActions.clear(pending);
        await _pumpRoutedHomeFrames(tester);
        _expectNoReturnOffer(fixture);

        final notification = fixture.container.read(
          notificationRouteAdmissionProvider,
        );
        final release = notification.accept();
        expect(notification.pending, isTrue);
        expect(fixture.captureHome(), isNotNull);
        await _pumpReturn(tester);
        _expectNoReturnOffer(fixture);
        release();
        await _pumpRoutedHomeFrames(tester);
        expect(notification.pending, isFalse);
        await _expectFreshReturnOffer(tester, fixture);
      });
    },
  );

  testWidgets('unresolved sync consumes the edge without a deferred check', (
    tester,
  ) async {
    final sync = _returnSyncStatusProvider;
    await _withProductionHome(
      tester,
      (fixture) async {
        fixture.offerBuild = 6;
        expect(fixture.captureHome(), isNotNull);
        expect(
          fixture.container.read(syncUnlockStateProvider).status,
          SyncUnlockStatus.resolving,
        );
        await _pumpReturn(tester);
        _expectNoReturnOffer(fixture);

        fixture.container.read(sync.notifier).resolve();
        await _pumpRoutedHomeFrames(tester);
        await _expectFreshReturnOffer(tester, fixture);
      },
      extraOverrides: [
        syncUnlockStateProvider.overrideWith((ref) => ref.watch(sync)),
      ],
    );
  });
}

void _testSilentReturnUpdateState() {
  for (final (label, blockedState) in [
    ('a busy check', const UpdateState(isChecking: true)),
    ('active download', const UpdateState(isDownloading: true)),
    ('Ready', const UpdateState(playUpdateReady: true)),
    (
      'a cached Required offer',
      UpdateState(
        lastResult: UpdateCheckResult.available(
          updateInfo: UpdateInfo.playCompatibility('1.0.0', 1),
          currentVersion: '1.0.0',
          currentBuildNumber: 1,
          isForced: true,
        ),
      ),
    ),
  ]) {
    testWidgets('a return with $label makes no selection or deferred check', (
      tester,
    ) async {
      final notifier = _ReturnUpdateState(blockedState);
      await _withProductionHome(
        tester,
        (fixture) async {
          expect(fixture.captureHome(), isNotNull);
          fixture.offerBuild = 6;
          await _pumpReturn(tester);
          _expectNoReturnOffer(fixture);
          expect(
            fixture.container.read(updateNotifierProvider),
            same(blockedState),
          );

          notifier.clearBlocker();
          await _pumpRoutedHomeFrames(tester);
          await _expectFreshReturnOffer(tester, fixture);
        },
        extraOverrides: [updateNotifierProvider.overrideWith(() => notifier)],
      );
    });
  }
}

final _returnSyncStatusProvider =
    NotifierProvider<_ReturnSyncStatus, SyncUnlockState>(_ReturnSyncStatus.new);

class _ReturnSyncStatus extends Notifier<SyncUnlockState> {
  @override
  SyncUnlockState build() => const SyncUnlockState.resolving();

  void requireUnlock() => state = const SyncUnlockState.unlockRequired(
    SyncUnlockReason.keyMaterialAbsent,
  );

  void resolve() => state = const SyncUnlockState.ready();
}

class _ReturnUpdateState extends UpdateNotifier {
  _ReturnUpdateState(this.initialState);

  final UpdateState initialState;

  @override
  UpdateState build() {
    super.build();
    return initialState;
  }

  void clearBlocker() => state = const UpdateState();
}

void _expectNoReturnOffer(_ProductionHomeFixture fixture) {
  expect(fixture.playCalls.where((method) => method == 'check'), isEmpty);
  expect(find.byType(AppDialog, skipOffstage: false), findsNothing);
}

Future<void> _expectFreshReturnOffer(
  WidgetTester tester,
  _ProductionHomeFixture fixture,
) async {
  expect(fixture.captureHome(), isNotNull);
  _expectNoReturnOffer(fixture);
  await _pumpReturn(tester);
  expect(fixture.playCalls.where((method) => method == 'check'), ['check']);
  expect(
    fixture.container.read(updateNotifierProvider).lastResult?.latestBuildCode,
    6,
  );
  expect(find.byType(AppDialog, skipOffstage: false), findsOneWidget);
}

void _testFreshEntryAfterKnownNegative() {
  testWidgets(
    'a recent known no-update stamp does not block a fresh Home return',
    (tester) async {
      final logs = _captureUpdateLogs();
      final backend = _installStampBackend();
      final manifest = UpdateManifestAdapter(newer: false);
      await _withProductionHome(
        tester,
        (fixture) async {
          fixture.knownNegativeBuild = 1;
          await _pumpReturn(tester);
          _expectEntryRequests(
            fixture,
            manifest,
            checks: 1,
            gets: 1,
            statuses: 0,
          );
          expect(_allUpdateDialogs, findsNothing);
          expect(
            fixture.container.read(updateNotifierProvider).hasUpdate,
            isFalse,
          );
          expect(backend.attempts, hasLength(1));
          final stamp = backend.storedStamp!;
          expect(stamp, backend.attempts.single);
          expect(
            DateTime.now().millisecondsSinceEpoch - stamp,
            lessThan(const Duration(hours: 1).inMilliseconds),
          );

          fixture.offerBuild = 6;
          logs.clear();
          await _pumpReturn(tester);

          expect(_allUpdateDialogs, findsOneWidget, reason: logs.join('\n'));
          _expectEntryRequests(
            fixture,
            manifest,
            checks: 2,
            gets: 2,
            statuses: 0,
          );
          expect(
            fixture.container
                .read(updateNotifierProvider)
                .lastResult
                ?.latestBuildCode,
            6,
          );
        },
        useExistingPreferences: true,
        manifest: manifest,
      );
    },
  );
}

void _expectEntryRequests(
  _ProductionHomeFixture fixture,
  UpdateManifestAdapter manifest, {
  required int checks,
  required int gets,
  required int statuses,
}) {
  expect(
    fixture.playCalls.where((method) => method == 'check'),
    hasLength(checks),
  );
  expect(manifest.requests, gets);
  expect(
    fixture.playCalls.where((method) => method == 'reconcile'),
    hasLength(statuses),
  );
}

void _testLaterAcrossHomeReturns() {
  testWidgets('Later throttles Home returns inside the hour in this process', (
    tester,
  ) async {
    final logs = _captureUpdateLogs();
    final backend = _installStampBackend();
    final manifest = UpdateManifestAdapter(newer: false);
    await _withProductionHome(
      tester,
      (fixture) async {
        await _offerAndTapLater(tester, fixture, manifest);
        expect(backend.attempts, hasLength(1));
        logs.clear();
        await _pumpReturn(tester);

        expect(
          _allUpdateDialogs,
          findsNothing,
          reason:
              'Later must not reopen A. Play calls: ${fixture.playCalls}. '
              'Manifest GETs: ${manifest.requests}.',
        );
        expect(
          fixture.container.read(updateNotifierProvider).hasUpdate,
          isFalse,
        );
        _expectEntryRequests(
          fixture,
          manifest,
          checks: 1,
          gets: 1,
          statuses: 0,
        );
        expect(
          logs.where((line) => line.contains('reason=rate_limited')),
          hasLength(1),
        );
        expect(backend.attempts, hasLength(1));
      },
      useExistingPreferences: true,
      manifest: manifest,
    );

    final committedStamp = backend.storedStamp;
    expect(committedStamp, isNot(_expiredStamp));
    SharedPreferences.resetStatic();
    final freshManifest = UpdateManifestAdapter(newer: false);
    await _withProductionHome(
      tester,
      (fixture) async {
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getInt('last_update_check'), committedStamp);
        fixture.offerBuild = 6;
        await _pumpReturn(tester);
        expect(_allUpdateDialogs, findsOneWidget);
        _expectEntryRequests(
          fixture,
          freshManifest,
          checks: 1,
          gets: 1,
          statuses: 1,
        );
        expect(
          fixture.container
              .read(updateNotifierProvider)
              .lastResult
              ?.latestBuildCode,
          6,
        );
      },
      useExistingPreferences: true,
      manifest: freshManifest,
    );
  });

  testWidgets('a forced check still finds the offer after Later', (
    tester,
  ) async {
    final manifest = UpdateManifestAdapter(newer: false);
    await _withProductionHome(tester, (fixture) async {
      await _offerAndTapLater(tester, fixture, manifest);
      final checking = fixture.container
          .read(updateNotifierProvider.notifier)
          .checkForUpdates(force: true);
      await _pumpRoutedHomeFrames(tester);
      await checking;

      _expectEntryRequests(fixture, manifest, checks: 2, gets: 2, statuses: 0);
      expect(
        fixture.container
            .read(updateNotifierProvider)
            .lastResult
            ?.latestBuildCode,
        6,
      );
    }, manifest: manifest);
  });
}

Future<void> _offerAndTapLater(
  WidgetTester tester,
  _ProductionHomeFixture fixture,
  UpdateManifestAdapter manifest,
) async {
  fixture.offerBuild = 6;
  await _pumpReturn(tester);
  expect(_allUpdateDialogs, findsOneWidget);
  expect(
    fixture.container.read(updateNotifierProvider).lastResult?.latestBuildCode,
    6,
  );
  _expectEntryRequests(fixture, manifest, checks: 1, gets: 1, statuses: 0);
  await tester.tap(find.text('Remind Me Later'));
  await _pumpRoutedHomeFrames(tester);
  expect(_allUpdateDialogs, findsNothing);
  expect(fixture.container.read(updateNotifierProvider).hasUpdate, isFalse);
  expect(fixture.captureHome(), isNotNull);
}
