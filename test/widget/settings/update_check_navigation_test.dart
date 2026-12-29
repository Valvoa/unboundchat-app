// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:unboundchat/core/config/store_config.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sections/about_section.dart';
import 'package:unboundchat/services/update/app_update_service.dart';
import 'package:unboundchat/services/update/update_provider.dart';
import 'package:unboundchat/services/update/update_info.dart';
// ignore: depend_on_referenced_packages
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';

import '../../helpers/fake_play_updates.dart';
import '../../helpers/silent_error_log_capture.dart';
import '../../helpers/test_app.dart';
import '../../helpers/update_manifest_adapter.dart';

// The Flutter test host reports Linux through dart:io. Model the existing
// provider's five-second behavior after its native platform check succeeds.
Future<void> _delayedUpdateCheck(Ref ref) async {
  await Future<void>.delayed(const Duration(seconds: 5));
  await ref.read(updateNotifierProvider.notifier).checkForUpdates();
}

class _PendingUpdateNotifier extends UpdateNotifier {
  _PendingUpdateNotifier(this.done, {this.initialState = const UpdateState()});

  final Completer<void> done;
  final UpdateState initialState;
  int checks = 0;

  @override
  UpdateState build() => initialState;

  @override
  Future<void> checkForUpdates({bool force = false}) {
    checks++;
    return done.future;
  }
}

class _StoreLauncher extends UrlLauncherPlatform {
  final urls = <String>[];
  bool opened = false;

  @override
  Null get linkDelegate => null;

  @override
  Future<bool> launchUrl(String url, LaunchOptions options) async {
    urls.add(url);
    return opened;
  }
}

Future<(ResponseBody, UpdateManifestVerifier)> _retiredWindowsManifest() async {
  const release = '1.1.0';
  final payload = utf8.encode(
    jsonEncode({
      'manifest_version': 2,
      'version': release,
      'build_number': 2,
      'windows_update_enabled': false,
      'android_version': release,
      'android_build_number': 2,
      'android_download_url':
          'https://releases.unboundchat.net/v$release/'
          'android/UnboundChat-$release+2-direct.apk',
      'android_file_size': 10,
      'android_sha256': 'b' * 64,
    }),
  );
  final algorithm = Ed25519();
  final key = await algorithm.newKeyPairFromSeed(List<int>.filled(32, 1));
  try {
    final publicKey = await key.extractPublicKey();
    final signature = await algorithm.sign(payload, keyPair: key);
    String encode(List<int> bytes) =>
        base64Url.encode(bytes).replaceAll('=', '');
    return (
      ResponseBody.fromString(
        jsonEncode({
          'signature_algorithm': 'Ed25519',
          'signed_payload': encode(payload),
          'signature': encode(signature.bytes),
        }),
        200,
      ),
      UpdateManifestVerifier.fromBase64Url(encode(publicKey.bytes)),
    );
  } finally {
    key.destroy();
  }
}

void main() {
  setUp(initTestPreferences);

  test(
    'Microsoft Store records one terminal outcome per launch attempt',
    () async {
      final previousLauncher = UrlLauncherPlatform.instance;
      final launcher = _StoreLauncher();
      UrlLauncherPlatform.instance = launcher;
      addTearDown(() => UrlLauncherPlatform.instance = previousLauncher);
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);
      final service = AppUpdateService();
      final container = ProviderContainer(
        overrides: [appUpdateServiceProvider.overrideWithValue(service)],
      );
      addTearDown(container.dispose);

      final notifier = container.read(updateNotifierProvider.notifier);
      expect(await notifier.openStorePage(), UpdatePageLaunchResult.failed);
      launcher.opened = true;
      expect(await notifier.openStorePage(), UpdatePageLaunchResult.opened);

      final listing = StoreConfig.storeUri.toString();
      expect(launcher.urls, [listing, listing]);
      final entries = logs.lines
          .where((line) => line.contains('event=settings.update_store_open.'))
          .toList();
      expect(entries, [
        contains('event=settings.update_store_open.started'),
        allOf(
          contains('event=settings.update_store_open.failed'),
          contains('errorCode=store_launch_refused'),
          contains('elapsedMs='),
        ),
        contains('event=settings.update_store_open.started'),
        allOf(
          contains('event=settings.update_store_open.ok'),
          contains('elapsedMs='),
        ),
      ]);
      final operationId = RegExp(r'\boperationId=\d+');
      for (final started in [0, 2]) {
        final id = operationId.stringMatch(entries[started]);
        expect(id, isNotNull);
        expect(operationId.stringMatch(entries[started + 1]), id);
      }
      expect(
        logs.lines,
        isNot(contains(contains('event=ui.store_launch.failed'))),
      );
      expect(logs.lines, isNot(contains(contains(listing))));
    },
  );

  for (final matching in [true, false]) {
    testWidgets(
      'About uses the localized offer label, matching metadata=$matching',
      (tester) async {
        final metadata = matching
            ? UpdateInfo.fromLegacyAndroidJson({
                'version': '1.1.0',
                'build_number': 2,
                'download_url': 'https://unboundchat.net/download',
              })
            : UpdateInfo.playCompatibility('1.0.0', 1);
        final offer = UpdateCheckResult.available(
          updateInfo: metadata,
          currentVersion: '1.0.0',
          currentBuildNumber: 1,
          playAction: PlayUpdateAction.flexible,
          latestBuildCode: matching ? 2 : 3,
        );
        final tile = find.byType(CheckForUpdatesTile);
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              updateNotifierProvider.overrideWith(
                () => _PendingUpdateNotifier(
                  Completer<void>(),
                  initialState: UpdateState(lastResult: offer),
                ),
              ),
            ],
            child: const Scaffold(body: CheckForUpdatesTile()),
          ),
        );
        final l10n = AppLocalizations.of(tester.element(tile))!;
        expect(
          find.descendant(
            of: tile,
            matching: find.text(
              matching
                  ? l10n.updateAvailableTitle('1.1.0')
                  : l10n.updateAvailable,
            ),
          ),
          findsOneWidget,
        );
        expect(find.text(l10n.updateAvailableTitle('1.0.0')), findsNothing);
      },
    );
  }

  testWidgets(
    'Android About keeps a fresh manifest-only offer and badge',
    (tester) async {
      PackageInfo.setMockInitialValues(
        appName: 'UnboundChat',
        packageName: 'com.marko.unboundchat',
        version: '1.0.0',
        buildNumber: '1',
        buildSignature: '',
        installerStore: null,
      );
      final manifest = UpdateManifestAdapter();
      final play = FakePlayUpdates();
      final service = AppUpdateService(
        dio: Dio()..httpClientAdapter = manifest,
        playUpdates: play,
        isAndroid: () => true,
        isWindows: () => false,
        isDirectAndroid: () => false,
      );
      const tile = CheckForUpdatesTile();
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            appUpdateServiceProvider.overrideWithValue(service),
            autoUpdateCheckProvider.overrideWith(_delayedUpdateCheck),
          ],
          child: const Scaffold(body: tile),
        ),
      );
      final container = ProviderScope.containerOf(
        tester.element(find.byWidget(tile)),
      );
      final seed = container
          .read(updateNotifierProvider.notifier)
          .checkForUpdates(force: true);
      await tester.pump(Duration.zero);
      await seed;
      await tester.pump();
      final offer = container.read(updateNotifierProvider).lastResult;
      expect(offer?.updateAvailable, isTrue);
      expect(offer?.playAction, isNull);
      expect(find.text('NEW'), findsOneWidget);
      expect(manifest.requests, 1);
      expect(play.checks, 0);

      await tester.pump(const Duration(seconds: 6));

      expect(manifest.requests, 1);
      expect(play.checks, 0);
      expect(
        container.read(updateNotifierProvider).lastResult,
        same(offer),
        reason: 'About must preserve the seeded manifest-only offer',
      );
      expect(find.text('NEW'), findsOneWidget);
    },
    variant: const TargetPlatformVariant({TargetPlatform.android}),
  );

  testWidgets(
    'Windows About subscribes to the automatic update check',
    (tester) async {
      final notifier = _PendingUpdateNotifier(Completer<void>()..complete());
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            updateNotifierProvider.overrideWith(() => notifier),
            autoUpdateCheckProvider.overrideWith(_delayedUpdateCheck),
          ],
          child: const Scaffold(body: CheckForUpdatesTile()),
        ),
      );
      await tester.pump(const Duration(milliseconds: 4999));
      expect(notifier.checks, 0);
      await tester.pump(const Duration(milliseconds: 1));
      expect(notifier.checks, 1);
      await tester.pump(const Duration(seconds: 5));
      expect(notifier.checks, 1);
    },
    variant: const TargetPlatformVariant({TargetPlatform.windows}),
  );

  testWidgets(
    'Microsoft Store About opens the listing and can retry a refused launch',
    (tester) async {
      final previousLauncher = UrlLauncherPlatform.instance;
      final launcher = _StoreLauncher();
      UrlLauncherPlatform.instance = launcher;
      addTearDown(() => UrlLauncherPlatform.instance = previousLauncher);
      PackageInfo.setMockInitialValues(
        appName: 'UnboundChat',
        packageName: 'com.marko.unboundchat',
        version: '1.0.0',
        buildNumber: '1',
        buildSignature: '',
      );
      final (response, verifier) = (await tester.runAsync(
        _retiredWindowsManifest,
      ))!;
      final manifest = UpdateManifestAdapter()
        ..pendingResponse = Future.value(response);
      final service = AppUpdateService(
        dio: Dio()..httpClientAdapter = manifest,
        manifestVerifier: verifier,
        isAndroid: () => false,
        isWindows: () => true,
      );
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            appUpdateServiceProvider.overrideWithValue(service),
            autoUpdateCheckProvider.overrideWith((_) async {}),
          ],
          child: const Scaffold(body: CheckForUpdatesTile()),
        ),
      );
      final l10n = AppLocalizations.of(
        tester.element(find.byType(CheckForUpdatesTile)),
      )!;
      final row = find.text(l10n.checkForUpdates);
      final listing = StoreConfig.storeUri.toString();
      final failure = find.text(l10n.updateFailed(l10n.unknownError));
      expect(find.text(l10n.checkForUpdatesStoreSubtitle), findsOneWidget);

      await tester.tap(row);
      await tester.pumpAndSettle();

      expect(manifest.requests, 0);
      expect(launcher.urls, [listing]);
      expect(find.text(l10n.upToDate), findsNothing);
      expect(failure, findsOneWidget);

      launcher.opened = true;
      await tester.tap(row);
      await tester.pumpAndSettle();

      expect(launcher.urls, [listing, listing]);
      expect(manifest.requests, 0);
      expect(failure, findsNothing);
      expect(find.text(l10n.upToDate), findsNothing);
    },
    skip: !StoreConfig.isStoreVersion,
    variant: const TargetPlatformVariant({TargetPlatform.windows}),
  );

  testWidgets('completed check preserves two newer root routes', (
    tester,
  ) async {
    final done = Completer<void>();
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          updateNotifierProvider.overrideWith(
            () => _PendingUpdateNotifier(done),
          ),
          autoUpdateCheckProvider.overrideWith((_) async {}),
        ],
        child: const Scaffold(body: CheckForUpdatesTile()),
      ),
    );
    await tester.tap(find.text('Check for Updates'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.text('Checking...'), findsOneWidget);

    final navigator = tester.state<NavigatorState>(find.byType(Navigator));
    final middleRoute = MaterialPageRoute<void>(
      builder: (_) => const Scaffold(body: Text('Intervening root route')),
    );
    unawaited(navigator.push(middleRoute));
    await tester.pumpAndSettle();
    final topRoute = MaterialPageRoute<void>(
      builder: (_) => const Scaffold(body: Text('New root route')),
    );
    unawaited(navigator.push(topRoute));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(topRoute.isCurrent, isTrue);

    done.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.text('New root route'), findsOneWidget);
    expect(find.text('Checking...', skipOffstage: false), findsNothing);
    expect(middleRoute.isActive, isTrue);
    expect(topRoute.isCurrent, isTrue);
  });

  testWidgets('unmounting About closes its pending checking dialog', (
    tester,
  ) async {
    final done = Completer<void>();
    final showTile = ValueNotifier(true);
    addTearDown(showTile.dispose);
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          updateNotifierProvider.overrideWith(
            () => _PendingUpdateNotifier(done),
          ),
        ],
        child: Scaffold(
          body: ValueListenableBuilder<bool>(
            valueListenable: showTile,
            builder: (_, visible, _) =>
                visible ? const CheckForUpdatesTile() : const Text('Host page'),
          ),
        ),
      ),
    );
    final tile = find.byType(CheckForUpdatesTile);
    final hostRoute = ModalRoute.of(tester.element(tile))!;
    await tester.tap(find.text('Check for Updates'));
    await tester.pumpAndSettle();
    expect(find.text('Checking...'), findsOneWidget);

    final navigator = tester.state<NavigatorState>(find.byType(Navigator));
    final newerRoute = MaterialPageRoute<void>(
      builder: (_) => const Scaffold(body: Text('New root route')),
    );
    unawaited(navigator.push(newerRoute));
    await tester.pumpAndSettle();
    expect(newerRoute.isCurrent, isTrue);

    showTile.value = false;
    await tester.pumpAndSettle();
    expect(find.byType(CheckForUpdatesTile, skipOffstage: false), findsNothing);
    final checkingDialog = find.text('Checking...', skipOffstage: false);
    final closedBeforeCompletion = checkingDialog.evaluate().isEmpty;
    expect(newerRoute.isCurrent, isTrue);
    expect(hostRoute.isActive, isTrue);

    done.complete();
    await tester.pumpAndSettle();
    expect(checkingDialog, findsNothing);
    expect(newerRoute.isCurrent, isTrue);
    expect(hostRoute.isActive, isTrue);
    expect(tester.takeException(), isNull);
    expect(
      closedBeforeCompletion,
      isTrue,
      reason:
          'Disposing About must close the dialog while the check is pending',
    );
  });

  for (final closeEarly in [false, true]) {
    testWidgets(
      closeEarly
          ? 'closing the check before completion keeps the host page'
          : 'completed check closes only its dialog',
      (tester) async {
        final done = Completer<void>();
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              updateNotifierProvider.overrideWith(
                () => _PendingUpdateNotifier(done),
              ),
              autoUpdateCheckProvider.overrideWith((_) => Future.value()),
            ],
            child: const Scaffold(
              body: Column(
                children: [Text('Host page'), CheckForUpdatesTile()],
              ),
            ),
          ),
        );
        await tester.tap(find.text('Check for Updates'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.text('Checking...'), findsOneWidget);

        if (closeEarly) {
          await tester.tap(find.text('Close'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));
          expect(find.text('Checking...'), findsNothing);
        }

        done.complete();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.text('Host page'), findsOneWidget);
        expect(find.text('Checking...'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  }
}
