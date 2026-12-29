// SPDX-License-Identifier: MIT
// Device proof (1.5.157, N10): a held streaming lease keeps this isolate, and
// so its Flutter engine, alive while Android destroys the Activity.
//
// Emulator only, in the separate diagnostic package. With Don't keep
// activities on, the host driver (integration_test/engine_survival_host.sh)
// launches an APK built with this file as its entrypoint on one of the initial
// routes below, presses Home or Back while the lease is held, waits,
// relaunches, and checks the foreground service the whole time. Any other
// route runs the idle variant: no lease, so the engine must be retired through
// the prepareDestroy handshake and the relaunch cold-starts. The save route
// exports a synthetic file through the real Hermes Save path while
// DocumentsUI destroys the Activity.
//
// Logcat markers are key=value tokens only ("P157_ENGINE ...").
import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/features/hermes/hermes_media_android_export_port.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/app_lifecycle_service.dart';
import 'package:unboundchat/services/background/background_streaming_service.dart';
import 'package:unboundchat/services/hermes/hermes_media_android_export.dart';
import 'package:unboundchat/services/logging/performance_monitor_service.dart';
import 'package:uuid/uuid.dart';

import 'diagnostic_package_guard.dart';

const leaseRoute = '/p157/lease';
const saveRoute = '/p157/save';
const _beat = Duration(milliseconds: 500);
const _hostBudget = Duration(minutes: 3);

class _Sentry extends Mock implements SentryService {}

class _Performance extends Mock implements PerformanceMonitorService {}

void _marker(String fields) {
  // ignore: avoid_print
  print('P157_ENGINE $fields');
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await requireDiagnosticPackage();
    expect(Platform.isAndroid, isTrue);
    final device = await DeviceInfoPlugin().androidInfo;
    expect(
      device.isPhysicalDevice,
      isFalse,
      reason: 'The host driver destroys activities; emulator only.',
    );
  });

  testWidgets(
    'the engine outlives its destroyed Activity only while work holds it',
    (tester) async {
      await tester.pumpWidget(
        const Directionality(
          textDirection: TextDirection.ltr,
          child: Center(child: Text('p157 engine proof')),
        ),
      );
      // flutter_test pins the binding's route to '/'; read the engine's own.
      final route = ui.PlatformDispatcher.instance.defaultRouteName;
      final leased = route == leaseRoute;
      final run = Random.secure().nextInt(1 << 32).toRadixString(16);
      final isolate = developer.Service.getIsolateId(Isolate.current) ?? 'none';
      final clock = Stopwatch()..start();

      final lifecycle = AppLifecycleService(
        sentry: _Sentry(),
        performanceMonitor: _Performance(),
        // As the production provider wires it on Android.
        retainEngineOnActivityDetach: () => Platform.isAndroid,
      )..initialize();
      addTearDown(lifecycle.dispose);
      final service = BackgroundStreamingService(
        lifecycle: lifecycle,
        notificationPermissionResolver: () async => true,
      );

      var beats = 0;
      var detachedAt = -1;
      var resumedAt = -1;
      var beatsWhileDetached = 0;
      var lastBeatMs = 0;
      var maxGapMs = 0;
      final returned = Completer<void>();
      final states = AppLifecycleListener(
        onStateChange: (state) {
          final now = clock.elapsedMilliseconds;
          _marker('run=$run lifecycle=${state.name} atMs=$now');
          if (state == AppLifecycleState.detached && detachedAt < 0) {
            detachedAt = now;
          } else if (state == AppLifecycleState.resumed &&
              detachedAt >= 0 &&
              !returned.isCompleted) {
            resumedAt = now;
            returned.complete();
          }
        },
      );
      addTearDown(states.dispose);
      final heartbeat = Timer.periodic(_beat, (_) {
        final now = clock.elapsedMilliseconds;
        beats++;
        maxGapMs = max(maxGapMs, now - lastBeatMs);
        lastBeatMs = now;
        if (detachedAt >= 0 && resumedAt < 0) beatsWhileDetached++;
        if (beats.isEven) _marker('run=$run beat=$beats atMs=$now');
      });
      addTearDown(heartbeat.cancel);

      if (route == saveRoute) {
        await tester.runAsync(
          () => _saveThroughPicker(run, hostDestroyed: () => detachedAt >= 0),
        );
        return;
      }

      await tester.runAsync(() async {
        await service.initialize();
        BackgroundStreamingLease? lease;
        if (leased) {
          lease = await service.acquireStreamingLease(
            key: 'p157:engine_proof',
            notificationText: 'p157 engine proof',
          );
        }
        _marker(
          'phase=${leased ? 'lease_held' : 'idle_ready'} run=$run '
          'isolate=$isolate route=$route',
        );
        await returned.future.timeout(_hostBudget);
        // A few beats after return prove the timer, not just the callback.
        await Future<void>.delayed(_beat * 4);
        await lease?.release();
        await service.dispose();
      });

      final awayMs = resumedAt - detachedAt;
      final stillIsolate =
          developer.Service.getIsolateId(Isolate.current) ?? 'none';
      binding.reportData = {
        'run': run,
        'beats': beats,
        'away_ms': awayMs,
        'beats_while_detached': beatsWhileDetached,
        'max_gap_ms': maxGapMs,
      };
      _marker(
        'phase=returned run=$run isolate=$stillIsolate beats=$beats '
        'awayMs=$awayMs beatsWhileDetached=$beatsWhileDetached '
        'maxGapMs=$maxGapMs',
      );
      expect(leased, isTrue, reason: 'idle runs end with their engine');
      expect(stillIsolate, isolate);
      // The heartbeat kept running in this isolate while no Activity existed.
      expect(awayMs, greaterThan(10000));
      expect(
        beatsWhileDetached,
        greaterThan(awayMs ~/ _beat.inMilliseconds ~/ 2),
      );
      expect(maxGapMs, lessThan(5000));
      _marker('result=pass run=$run');
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );
}

/// The real Save path (Dart exporter, native channel, DocumentsUI) for a
/// synthetic file in the exact private source directory the vault uses.
Future<void> _saveThroughPicker(
  String run, {
  required bool Function() hostDestroyed,
}) async {
  final namespace = 'e' * 64;
  // The native source check compares canonical paths, as the vault's own
  // temporary files are (/data/user/0 is an alias on Android).
  final documents = await (await getApplicationDocumentsDirectory())
      .resolveSymbolicLinks();
  final directory = Directory(
    p.join(documents, 'hermes_media', 'accounts', '$namespace.temporary'),
  );
  await directory.create(recursive: true);
  final bytes = utf8.encode('p157 save proof $run\n');
  final source = File(p.join(directory.path, '${const Uuid().v4()}.txt'));
  await source.writeAsBytes(bytes, flush: true);
  final name = 'p157_save_$run.txt';
  final exporter = HermesMediaAndroidExport(namespace: namespace);
  await exporter.ready;
  final operation = exporter.start(
    asset: HermesStoredMedia(
      version: HermesMediaAssetVersion(const Uuid().v4(), 1),
      direction: HermesMessageDirection.inbound,
      kind: HermesMediaKind.document,
      mimeType: 'text/plain',
      displayName: name,
      state: HermesMediaAssetState.ready,
      size: bytes.length,
      sha256: sha256.convert(bytes).toString(),
      ciphertextSize: bytes.length,
      ciphertextSha256: null,
    ),
    source: source.path,
    mode: HermesMediaExportMode.save,
    scope: HermesMediaExportScope(),
  );
  _marker('phase=save_picker_open run=$run name=$name');
  final result = await operation.result;
  await operation.settled;
  final destroyed = hostDestroyed();
  _marker(
    'phase=save_done run=$run result=${result.name} hostDestroyed=$destroyed',
  );
  await exporter.quiesce();
  await source.delete();
  expect(destroyed, isTrue, reason: 'DocumentsUI must destroy the host');
  expect(result, HermesMediaExportResult.saved);
  _marker('result=pass run=$run');
}
