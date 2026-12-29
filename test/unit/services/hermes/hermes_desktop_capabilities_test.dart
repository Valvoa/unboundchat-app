// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/services/hermes/hermes_media_picker.dart';
import 'package:unboundchat/services/hermes/hermes_media_android_export_provider.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/file/file_picker_service.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/features/hermes/hermes_media_android_export_provider.dart';
import 'package:unboundchat/features/hermes/hermes_media_android_export_port.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';

import '../../../helpers/deployment_fixtures.dart';

class _Vault extends Fake implements HermesMediaVaultPort {}

class _AndroidExport extends Fake implements HermesMediaAndroidExportPort {
  _AndroidExport({required this.canSave, required this.canShare});
  @override
  final bool canSave;
  @override
  final bool canShare;
}

class _Unlocked extends AppLockService {
  @override
  AppLockState build() => const AppLockState(isResolved: true, isLocked: false);
}

// Primary plugin evidence in ~/.pub-cache/hosted/pub.dev/:
// file_picker-11.0.2/lib/src/platform/{linux,windows,macos}/file_picker_*.dart
// implements pickFiles (Linux:31, Windows:26, macOS:41).
// FileSaverService uses path_provider's Downloads implementations:
// path_provider_linux-2.2.1/lib/src/path_provider_linux.dart:85,
// path_provider_windows-2.3.0/lib/src/path_provider_windows_real.dart:131,
// path_provider_foundation-2.6.0/lib/src/path_provider_foundation_real.dart:104.
// record_android-1.5.2/android/src/main/kotlin/com/llfbandit/record/
// methodcall/RecorderWrapper.kt:46 starts native recording;
// record_ios-1.2.1/ios/record_ios/Sources/record_ios/RecordIosPlugin.swift:70
// delegates to Recorder.start in the same directory.
// record_linux-1.3.1/lib/record_linux.dart:92 starts parecord/ffmpeg;
// record_windows-1.0.7/windows/record_windows_plugin.cpp:198 starts Recorder;
// record_macos-1.2.2/macos/record_macos/Sources/record_macos/Recorder.swift:22.
// share_plus 12.0.1 AND installed 12.0.2 have the same platform paths:
// lib/src/share_plus_linux.dart:20 rejects files;
// windows/share_plus_plugin.cpp:195-201 returns before file sharing settles;
// lib/src/share_plus_windows.dart:27 rejects files on the old-Windows fallback;
// macos/share_plus/Sources/share_plus/SharePlusMacosPlugin.swift:36-38 shares URLs.
// flutter_inappwebview-6.1.5/pubspec.yaml:45-56 registers five platforms,
// with no Linux or Fuchsia implementation.
void main() {
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    BackendBuildProfile.debugSelectedOverride = null;
  });
  test('startup logs all flags once, then only when a value changes', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final subscription = container.listen(
      hermesMediaCapabilityLoggingProvider,
      (_, _) {},
    );
    addTearDown(subscription.close);
    container.read(hermesMediaCapabilityLoggingProvider);
    expect(logs, hasLength(1));
    expect(logs.single, contains('event=ui.hermes_capabilities.observed'));
    for (final field in [
      'platform=linux',
      'canPick=true',
      'canSave=true',
      'canShare=false',
      'canRecord=true',
      'viewerAvailable=false',
    ]) {
      expect(logs.single, contains(field));
    }
    container.invalidate(hermesMediaCapabilitiesProvider);
    await container.pump();
    expect(logs, hasLength(1));
    debugDefaultTargetPlatformOverride = TargetPlatform.fuchsia;
    container.invalidate(hermesMediaCapabilitiesProvider);
    await container.pump();
    expect(logs, hasLength(2));
    expect(logs.last, contains('platform=fuchsia'));
    expect(logs.last, contains('canRecord=false'));
  });

  for (final platform in [
    TargetPlatform.linux,
    TargetPlatform.windows,
    TargetPlatform.macOS,
  ]) {
    for (final encrypted in [false, true]) {
      test(
        '$platform wires picker, save and recorder in encrypted=$encrypted',
        () async {
          debugDefaultTargetPlatformOverride = platform;
          BackendBuildProfile.debugSelectedOverride =
              DeploymentFixtures.production;
          final container = ProviderContainer(
            overrides: [
              if (encrypted)
                hermesMediaEnabledProvider.overrideWithValue(false),
              hermesE2eGatewaysProvider.overrideWith(
                (ref) async => {'gateway': {}},
              ),
              hermesMediaVaultProvider.overrideWithValue(_Vault()),
              filePickerServiceProvider.overrideWithValue(FilePickerService()),
              hermesAndroidMediaExportProvider.overrideWithValue(
                const AsyncData(null),
              ),
              appLockServiceProvider.overrideWith(_Unlocked.new),
            ],
          );
          addTearDown(container.dispose);
          await container.read(hermesE2eGatewaysProvider.future);
          final picker = container.read(hermesMediaPickerProvider);
          expect(picker, isA<HermesMediaPicker>());
          expect(picker!.canSave, isTrue);
          expect(picker.canExport, isTrue);
          expect(container.read(hermesVoiceRecorderProvider), isNotNull);
        },
      );
    }
  }

  test('native capability failure logs before disabling export', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final container = ProviderContainer(
      overrides: [
        hermesNativeMediaExportProvider.overrideWith(
          (ref) async => throw StateError('private native detail'),
        ),
      ],
    );
    addTearDown(container.dispose);
    await expectLater(
      container.read(hermesNativeMediaExportProvider.future),
      throwsStateError,
    );
    final caps = container.read(hermesMediaCapabilitiesProvider);
    expect(caps.canSave, isFalse);
    expect(caps.canShare, isFalse);
    expect(logs.join(), contains('ui.hermes_chat_action.failed'));
    expect(logs.join(), contains('errorCode=unknown_storage'));
    expect(logs.join(), contains('failureCategory=StateError'));
    expect(logs.join(), isNot(contains('private native detail')));
  });

  test('Android retains each native save/share admission value', () {
    for (final save in [false, true]) {
      for (final share in [false, true]) {
        final caps = hermesMediaCapabilities(
          platform: TargetPlatform.android,
          androidExport: _AndroidExport(canSave: save, canShare: share),
        );
        expect(caps.canPick, isTrue);
        expect(caps.canSave, save);
        expect(caps.canShare, share);
        expect(caps.canRecord, isTrue);
      }
    }
  });

  test(
    'unsupported recording returns no recorder before opening any vault',
    () {
      debugDefaultTargetPlatformOverride = TargetPlatform.fuchsia;
      final container = ProviderContainer(
        overrides: [
          hermesMediaControlsEnabledProvider.overrideWithValue(true),
          hermesMediaVaultProvider.overrideWith(
            (ref) => throw StateError('Opened unsupported recorder vault'),
          ),
        ],
      );
      addTearDown(container.dispose);
      expect(container.read(hermesVoiceRecorderProvider), isNull);
    },
  );

  test('Windows keeps save/export but never shares a vault temporary file', () {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    final caps = hermesMediaCapabilities(platform: TargetPlatform.windows);
    final picker = HermesMediaPicker(
      files: FilePickerService(),
      vault: _Vault(),
      platformInteractions: _Unlocked(),
    );
    expect(caps.canShare, isFalse);
    expect(caps.canSave, isTrue);
    expect(picker.canShare, isFalse);
    expect(picker.canSave, isTrue);
    expect(picker.canExport, isTrue);
  });

  for (final platform in TargetPlatform.values) {
    test('$platform records only with a native recorder implementation', () {
      debugDefaultTargetPlatformOverride = platform;
      final caps = hermesMediaCapabilities(platform: platform);
      expect(caps.canRecord, platform != TargetPlatform.fuchsia);
      expect(
        caps.canPick,
        [
          TargetPlatform.android,
          TargetPlatform.linux,
          TargetPlatform.windows,
          TargetPlatform.macOS,
        ].contains(platform),
      );
      // Only iOS waits for the share to finish before the vault cleans up.
      expect(caps.canShare, platform == TargetPlatform.iOS);
    });
  }

  for (final platform in [
    TargetPlatform.linux,
    TargetPlatform.windows,
    TargetPlatform.macOS,
    TargetPlatform.android,
  ]) {
    test('$platform allows media in Simple mode', () {
      debugDefaultTargetPlatformOverride = platform;
      BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
      final container = ProviderContainer();
      addTearDown(container.dispose);
      expect(container.read(hermesMediaEnabledProvider), isTrue);
      expect(container.read(hermesMediaControlsEnabledProvider), isTrue);
    });
    test(
      '$platform allows paired Encrypted media without Simple mode',
      () async {
        debugDefaultTargetPlatformOverride = platform;
        final container = ProviderContainer(
          overrides: [
            hermesMediaEnabledProvider.overrideWithValue(false),
            hermesE2eGatewaysProvider.overrideWith(
              (ref) async => {'gateway': {}},
            ),
          ],
        );
        addTearDown(container.dispose);
        await container.read(hermesE2eGatewaysProvider.future);
        expect(container.read(hermesMediaControlsEnabledProvider), isTrue);
      },
    );
  }
}
