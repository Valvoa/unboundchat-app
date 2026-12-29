// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/core/utils/log_ref.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/update/app_update_service.dart';
import 'package:unboundchat/services/update/play_update_port.dart';
import 'package:unboundchat/services/update/update_info.dart';

import '../../../helpers/fake_play_updates.dart';
import '../../../helpers/update_manifest_adapter.dart';
// ignore: avoid_relative_lib_imports
import '../../../../packages/platform_foss/lib/unbound_platform.dart' as foss;

class _Updates implements UpdatePort {
  final calls = <String>[];
  PlatformStatus transportOutcome = PlatformStatus.ok;
  StoreUpdateOutcome outcome = StoreUpdateOutcome.success;
  @override
  bool get supported => true;
  @override
  Future<PlatformResult<StoreUpdate>> check() async {
    calls.add('check');
    return const PlatformResult.ok(
      StoreUpdate(
        available: true,
        flexibleAllowed: true,
        immediateAllowed: true,
        downloaded: false,
        priority: 4,
        inProgress: true,
        versionCode: 25,
      ),
    );
  }

  @override
  Future<PlatformResult<StoreUpdateOutcome>> start({
    required bool immediate,
  }) async {
    calls.add(immediate ? 'immediate' : 'flexible');
    return transportOutcome == PlatformStatus.ok
        ? PlatformResult.ok(outcome)
        : PlatformResult.withStatus(transportOutcome);
  }

  @override
  Future<PlatformResult<void>> complete() async {
    calls.add('complete');
    return const PlatformResult.ok(null);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(() => AppConfig.debugFossOverride = null);

  test('all Linux package kinds stay outside installer updates', () async {
    final manifest = UpdateManifestAdapter();
    final service = AppUpdateService(
      dio: Dio()..httpClientAdapter = manifest,
      isAndroid: () => false,
      isWindows: () => false,
    );
    // The policy is platform-wide: .deb, .rpm, AppImage and unpacked bundles
    // all stop before package metadata, a manifest request or an offer.
    expect(service.supportsUpdates, isFalse);
    final result = await service.checkForUpdates(force: true);
    expect(result.updateAvailable, isFalse);
    expect(result.updateInfo, isNull);
    expect(manifest.requests, 0);
  });

  test(
    'native seam keeps metadata and routes all flows through the port',
    () async {
      final port = _Updates();
      final adapter = NativePlayUpdatePort(updates: port);
      final info = await adapter.checkForUpdate();
      expect(info.priority, 4);
      expect(info.inProgress, isTrue);
      expect(info.versionCode, 25);
      expect(await adapter.startFlexibleUpdate(), PlayUpdateResult.success);
      expect(await adapter.performImmediateUpdate(), PlayUpdateResult.success);
      await adapter.completeFlexibleUpdate();
      expect(port.calls, ['check', 'flexible', 'immediate', 'complete']);
      port.outcome = StoreUpdateOutcome.declined;
      expect(
        await adapter.startFlexibleUpdate(),
        PlayUpdateResult.userDeniedUpdate,
      );
      port.outcome = StoreUpdateOutcome.failed;
      expect(
        await adapter.performImmediateUpdate(),
        PlayUpdateResult.inAppUpdateFailed,
      );
      port.transportOutcome = PlatformStatus.failed;
      await expectLater(
        adapter.startFlexibleUpdate(),
        throwsA(isA<StateError>()),
      );
      port.transportOutcome = PlatformStatus.timedOut;
      await expectLater(
        adapter.startFlexibleUpdate(),
        throwsA(isA<TimeoutException>()),
      );
    },
  );

  test(
    'Play channel carries leases and reports typed replies with fixed diagnostics',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const channel = MethodChannel('com.marko.unboundchat/play_update');
      final calls = <MethodCall>[];
      final output = <String>[];
      AppLogger.instance.installSessionSink(output.add);
      addTearDown(() {
        AppLogger.instance.clearSessionSink();
        messenger.setMockMethodCallHandler(channel, null);
        debugDefaultTargetPlatformOverride = null;
      });
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return switch (call.method) {
          'check' => {
            'available': true,
            'flexibleAllowed': true,
            'immediateAllowed': false,
            'downloaded': false,
            'versionCode': 2,
            'priority': 0,
            'inProgress': false,
            'availabilityKnown': true,
            'lease': 'selection',
          },
          'launch' => throw PlatformException(
            code: 'unavailable',
            message: 'native-error-sentinel https://private.example/',
            details: {'manifest': 'manifest-sentinel'},
          ),
          'restart' => {
            'id': 'operation',
            'immediate': false,
            'versionCode': 2,
            'phase': 'failed',
          },
          _ => throw StateError('Unexpected Play command'),
        };
      });
      final service = AppUpdateService(
        dio: Dio()..httpClientAdapter = UpdateManifestAdapter(),
        isAndroid: () => true,
        isWindows: () => false,
        isDirectAndroid: () => false,
      );
      final selection = await service.selectPlayUpdate();
      expect(selection?.lease, 'selection');
      final launch = await service.launchPlayUpdate(
        selection!.lease!,
        immediate: false,
      );
      expect(launch.status, PlatformStatus.unavailable);
      expect(calls[1].arguments, {'lease': 'selection', 'immediate': false});
      const operation = '09980033-049e-4f95-af8b-77188dcc0706';
      final restart = await service.restartPlayUpdate(operation);
      expect(restart.value?.phase, StoreUpdatePhase.failed);
      expect(calls[2].arguments, {'operation': operation});
      expect(calls.map((call) => call.method), ['check', 'launch', 'restart']);
      expect(output, contains(contains('result=unavailable')));
      expect(
        output,
        contains(
          allOf(
            contains('result=failed'),
            contains('operationId=${LogRef.uuid(operation).token}'),
          ),
        ),
      );
      for (final sentinel in [
        'native-error-sentinel',
        'private.example',
        'manifest-sentinel',
      ]) {
        expect(output, isNot(contains(contains(sentinel))));
      }
    },
  );

  test(
    'degraded Play status retains work and correlates command events',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const channel = MethodChannel('com.marko.unboundchat/play_update');
      final output = <String>[];
      AppLogger.instance.installSessionSink(output.add);
      addTearDown(() {
        AppLogger.instance.clearSessionSink();
        messenger.setMockMethodCallHandler(channel, null);
        debugDefaultTargetPlatformOverride = null;
      });
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'reconcile');
        return {
          'status': 'unavailable',
          'operation': {
            'id': 'retained',
            'immediate': false,
            'versionCode': 2,
            'phase': 'downloaded',
          },
        };
      });
      final service = AppUpdateService(
        dio: Dio()..httpClientAdapter = UpdateManifestAdapter(),
        isAndroid: () => true,
        isWindows: () => false,
        isDirectAndroid: () => false,
      );

      final cached = await service.reconcilePlayUpdate();
      expect(cached.operation?.id, 'retained');
      expect(cached.status, PlatformStatus.unavailable);
      final lines = output
          .where((line) => line.contains('operation=play_status'))
          .toList();
      expect(lines, hasLength(2));
      final correlation = RegExp(
        r'commandId=([a-f0-9]{10})(?: |$)',
      ).firstMatch(lines.first)?.group(1);
      expect(correlation, isNotNull);
      expect(lines.first, contains('event=ui.update_download.started'));
      expect(lines.last, contains('event=settings.update_check.degraded'));
      expect(lines.last, contains('result=unavailable'));
      expect(lines.last, contains('commandId=$correlation'));
    },
  );

  test(
    'FOSS has no update check, website fallback, Play flow or restart',
    () async {
      AppConfig.debugFossOverride = true;
      final native = FakePlayUpdates();
      final manifest = UpdateManifestAdapter();
      final service = AppUpdateService(
        dio: Dio()..httpClientAdapter = manifest,
        playUpdates: native,
        isAndroid: () => true,
        isWindows: () => false,
        isDirectAndroid: () => false,
      );
      expect(service.supportsUpdates, isFalse);
      expect(
        (await service.checkForUpdates(force: true)).updateAvailable,
        isFalse,
      );
      expect(await service.runPlayUpdate(PlayUpdateAction.flexible), isNull);
      expect(await service.runPlayUpdate(PlayUpdateAction.immediate), isNull);
      expect(await service.completePlayUpdate(), isFalse);
      await service.openPlayStore();
      await service.openDirectDownloadPage();
      expect(manifest.requests, 0);
      expect(
        native.checks +
            native.flexibleStarts +
            native.immediateStarts +
            native.completions,
        0,
      );
      expect(foss.platformUpdates.supported, isFalse);
      expect(
        (await foss.platformUpdates.check()).status,
        PlatformStatus.unsupported,
      );
      expect(
        (await foss.platformUpdates.start(immediate: true)).status,
        PlatformStatus.unsupported,
      );
      expect(
        (await foss.platformUpdates.complete()).status,
        PlatformStatus.unsupported,
      );
    },
  );
}
