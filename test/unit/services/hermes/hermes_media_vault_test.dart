// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:record/record.dart';
import 'package:unboundchat/core/storage/owned_file_lock.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/services/hermes/hermes_media_picker.dart';
import 'package:unboundchat/services/hermes/hermes_voice_recorder.dart';
import 'package:unboundchat/services/file/file_picker_service.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';
import 'package:unboundchat/services/voice/audio_recorder_service.dart';
import 'package:cryptography/cryptography.dart' as cg;
import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/services/app_lifecycle_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/logging/performance_monitor_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:path/path.dart' as p;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/services/backup/backup_encryption_service.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/sync/crypto_isolate.dart'
    as crypto_isolate;
import 'package:unboundchat/services/hermes/hermes_media_vault.dart';

class _RecorderClient extends Mock implements AudioRecorderClient {}

class _Platform implements TrustedPlatformInteractionRunner {
  @override
  Future<T> runTrustedPlatformInteraction<T>(Future<T> Function() action) =>
      action();
}

class _Sentry extends Mock implements SentryService {}

class _Performance extends Mock implements PerformanceMonitorService {}

class _HeldPaths extends _Paths {
  _HeldPaths(super.root, this.entered, this.release);
  final Completer<void> entered;
  final Future<void> release;
  @override
  Future<String?> getApplicationSupportPath() async {
    if (!entered.isCompleted) entered.complete();
    await release;
    return root;
  }
}

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory probeDirectory;
  late String compiledProbe;
  late Directory root;
  late AppDatabase db;
  late DriftHermesMessengerRepository repository;
  late HermesMediaVaultPort vault;
  late LocalDataIdentity identity;
  late LocalDataExportOperationBarrier exports;
  late LocalDataWorkAdmissionBarrier admission;
  const version = HermesMediaAssetVersion(
    '11111111-1111-4111-8111-111111111111',
    1,
  );
  const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  HermesMediaStoreIntent intent(
    int size, {
    String? digest,
    HermesMediaAssetVersion target = version,
  }) => HermesMediaStoreIntent(
    version: target,
    direction: HermesMessageDirection.outbound,
    kind: HermesMediaKind.document,
    mimeType: 'text/plain',
    displayName: 'Synthetic',
    size: size,
    expectedSha256: digest,
  );
  Stream<List<int>> chunks(List<int> bytes) async* {
    for (var i = 0; i < bytes.length; i += 65536) {
      yield bytes.sublist(
        i,
        i + 65536 < bytes.length ? i + 65536 : bytes.length,
      );
    }
  }

  // The lock probe runs in its own process up to three times per case. Compile
  // it once, so a case waits for the process and its lock, not for a compiler.
  setUpAll(() async {
    probeDirectory = await Directory.systemTemp.createTemp('hermes-probe-');
    compiledProbe = p.join(probeDirectory.path, 'lock_probe.dill');
    final compile = await Process.run('dart', [
      'compile',
      'kernel',
      'test/fixtures/hermes_media_lock_probe.dart',
      '-o',
      compiledProbe,
    ]);
    expect(compile.exitCode, 0, reason: '${compile.stdout}\n${compile.stderr}');
  });
  tearDownAll(() => probeDirectory.delete(recursive: true));

  setUp(() async {
    OwnedFileLock.reattachEngine();
    HermesMediaVault.reattachEngine();
    root = await Directory.systemTemp.createTemp('hermes-vault-');
    AppDirectories.clearCache();
    PathProviderPlatform.instance = _Paths(root.path);
    identity = LocalDataIdentity.authenticated('synthetic-media-account');
    db = AppDatabase.forTesting(
      NativeDatabase.memory(),
      localDataIdentity: identity,
    );
    repository = DriftHermesMessengerRepository(db);
    admission = LocalDataWorkAdmissionBarrier(identity);
    exports = LocalDataExportOperationBarrier();
    vault = repository.createMediaVault(
      identity: identity,
      admission: admission,
      exports: exports,
      isCurrent: () => true,
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          channel,
          (call) async => call.method == 'read' ? '12' * 32 : null,
        );
  });
  tearDown(() async {
    OwnedFileLock.reattachEngine();
    HermesMediaVault.reattachEngine();
    await db.close();
    await HermesMediaVault.releaseClosedPartition(identity);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    AppDirectories.clearCache();
    await root.delete(recursive: true);
  });

  Future<(Process, StreamIterator<String>)> probe({
    Duration readinessDelay = Duration.zero,
  }) async {
    final lock = await AppDirectories.getHermesMediaLockFile(
      identity: identity,
    );
    await lock.parent.create(recursive: true);
    final child = await Process.start('dart', [compiledProbe, lock.path]);
    final stderrText = StringBuffer();
    final stderrDone = child.stderr
        .transform(utf8.decoder)
        .forEach(stderrText.write);
    final lines = StreamIterator(
      child.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .asyncMap((line) async {
            await Future<void>.delayed(readinessDelay);
            return line;
          }),
    );
    addTearDown(() async {
      child.kill();
      await child.exitCode;
      await lines.cancel();
    });
    // Dart startup includes OS scheduling. Await ownership,
    // bounded by the enclosing test deadline, rather than racing a second clock.
    if (!await lines.moveNext()) {
      final exit = await child.exitCode.timeout(
        const Duration(seconds: 5),
        onTimeout: () => -1,
      );
      await stderrDone.timeout(const Duration(seconds: 2), onTimeout: () {});
      final text = '$stderrText';
      final tail = text.length <= 4000
          ? text
          : text.substring(text.length - 4000);
      fail(
        'lock probe never printed its ready line; '
        'exit ${exit == -1 ? 'still running' : exit}\nstderr: $tail',
      );
    }
    return (child, lines);
  }

  testWidgets(
    'binding detach closes idle locks synchronously despite a throwing vault callback',
    (tester) async {
      await tester.runAsync(() async {
        final entered = Completer<void>();
        final release = Completer<void>();
        addTearDown(() {
          if (!release.isCompleted) release.complete();
        });
        final work = vault.withTemporaryFile<void>(
          extension: 'wav',
          onCancel: () => throw StateError('Synthetic widget callback failure'),
          action: (_) async {
            entered.complete();
            await release.future;
          },
        );
        final outcome = expectLater(work, throwsStateError);
        await entered.future;
        final idle = (await OwnedFileLock.tryAcquire(
          File('${root.path}/idle-workspace.lock'),
          canCloseOnDetach: () => true,
        ))!;
        addTearDown(idle.close);
        final lifecycle = AppLifecycleService(
          sentry: _Sentry(),
          performanceMonitor: _Performance(),
        )..initialize();
        addTearDown(lifecycle.dispose);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.detached,
        );
        // No await: close must happen before the engine can destroy its isolate.
        try {
          expect(idle.isClosed, isTrue);
          expect(tester.takeException(), isNull);
        } finally {
          release.complete();
          await outcome;
        }
      });
    },
  );

  testWidgets(
    'binding detach then resume restores recording and workspace publication',
    (tester) async {
      await tester.runAsync(() async {
        final lifecycle = AppLifecycleService(
          sentry: _Sentry(),
          performanceMonitor: _Performance(),
        )..initialize();
        addTearDown(lifecycle.dispose);
        final storage = await WorkspaceStoragePaths.forIdentity(
          identity,
          admission: admission,
        );
        storage.bindPublicationDatabase(db);
        Future<void> publish(WorkspaceStoragePaths paths) async {
          final locator = await paths.writeOwnedUnique(
            version.assetId,
            Uint8List.fromList([1, 2, 3]),
          );
          await paths.rejectPublication(locator);
        }

        await publish(storage);
        await vault.withTemporaryFile<void>(
          extension: 'wav',
          onCancel: () {},
          action: (_) async {},
        );
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.detached,
        );
        final fresh = await WorkspaceStoragePaths.forIdentity(
          identity,
          admission: admission,
        );
        fresh.bindPublicationDatabase(db);
        await expectLater(
          publish(fresh),
          throwsA(isA<WorkspacePublicationBusy>()),
        );
        final newVault = repository.createMediaVault(
          identity: identity,
          admission: admission,
          exports: exports,
          isCurrent: () => true,
        );
        await expectLater(
          newVault.withTemporaryFile<void>(
            extension: 'wav',
            onCancel: () {},
            action: (_) async => fail('Detached vault admitted work'),
          ),
          throwsStateError,
        );
        await expectLater(
          HermesMediaVault.discardPreparedRestore(
            identity,
            '22222222-2222-4222-8222-222222222222',
          ),
          throwsA(isA<OwnedFileLockCancelled>()),
        );
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await publish(storage);
        await publish(fresh);
        registerFallbackValue(const RecordConfig());
        registerFallbackValue(Duration.zero);
        final native = _RecorderClient();
        when(native.hasPermission).thenAnswer((_) async => true);
        when(
          native.onStateChanged,
        ).thenAnswer((_) => const Stream<RecordState>.empty());
        when(
          () => native.onAmplitudeChanged(any()),
        ).thenAnswer((_) => const Stream<Amplitude>.empty());
        when(() => native.isRecording()).thenAnswer((_) async => true);
        when(native.cancel).thenAnswer((_) async {});
        when(native.dispose).thenAnswer((_) async {});
        when(() => native.start(any(), path: any(named: 'path'))).thenAnswer((
          call,
        ) async {
          await File(
            call.namedArguments[#path] as String,
          ).writeAsBytes(List.filled(48, 1));
        });
        final platform = _Platform();
        late HermesVoiceRecorder recorder;
        recorder = HermesVoiceRecorder(
          vault: vault,
          picker: HermesMediaPicker(
            files: FilePickerService(),
            vault: vault,
            platformInteractions: platform,
          ),
          platformInteractions: platform,
          createClient: () => native,
        );
        final states = <HermesVoiceState>[];
        await recorder.record(
          isCurrent: () => true,
          onCancel: () {},
          onState: (state) {
            states.add(state);
            if (state == HermesVoiceState.recording) recorder.cancel();
          },
          use: (_) async => fail('Cancelled recording imported'),
        );
        expect(states, contains(HermesVoiceState.recording));
        verify(() => native.start(any(), path: any(named: 'path'))).called(1);
        newVault.requestStop();
        lifecycle.didChangeAppLifecycleState(AppLifecycleState.detached);
        lifecycle.didChangeAppLifecycleState(AppLifecycleState.resumed);
        await expectLater(
          newVault.withTemporaryFile<void>(
            extension: 'wav',
            onCancel: () {},
            action: (_) async => fail('Retired vault reopened'),
          ),
          throwsStateError,
        );
      });
    },
  );

  test(
    'detach keeps a lock with only pending admission until setup settles',
    () async {
      await vault.withTemporaryFile<void>(
        extension: 'wav',
        onCancel: () {},
        action: (_) async {},
      );
      final lock = await AppDirectories.getHermesMediaLockFile(
        identity: identity,
      );
      final entered = Completer<void>();
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      AppDirectories.clearCache();
      PathProviderPlatform.instance = _HeldPaths(
        root.path,
        entered,
        release.future,
      );
      final pending = vault.withTemporaryFile<void>(
        extension: 'wav',
        onCancel: () {},
        action: (_) async => fail('Detached admission reached native work'),
      );
      final outcome = expectLater(
        pending,
        throwsA(isA<OwnedFileLockCancelled>()),
      );
      await entered.future;
      final lifecycle = AppLifecycleService(
        sentry: _Sentry(),
        performanceMonitor: _Performance(),
      );
      lifecycle.didChangeAppLifecycleState(AppLifecycleState.detached);
      final blocked = await Process.run('dart', [
        'test/fixtures/owned_file_lock_child.dart',
        'probe',
        lock.path,
      ]);
      release.complete();
      await outcome;
      expect(blocked.exitCode, 73);
      expect(
        (await Process.run('dart', [
          'test/fixtures/owned_file_lock_child.dart',
          'probe',
          lock.path,
        ])).exitCode,
        0,
      );
    },
  );

  test(
    'detach retains active and queued static work until serialization settles',
    () async {
      await vault.withTemporaryFile<void>(
        extension: 'wav',
        onCancel: () {},
        action: (_) async {},
      );
      const token = '22222222-2222-4222-8222-222222222222';
      final inventory = await HermesMediaVault.captureRestoreSet(
        identity,
        token,
        {},
      );
      final entered = Completer<void>();
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      final active = HermesMediaVault.activateRestoreSet(
        identity,
        inventory,
        HermesMediaRestorePhase.prepared,
        (phase) async {
          if (phase == HermesMediaRestorePhase.oldPreserving) {
            entered.complete();
            await release.future;
          }
        },
      );
      await entered.future;
      final queued = HermesMediaVault.discardPreparedRestore(
        identity,
        '33333333-3333-4333-8333-333333333333',
      );
      final queuedOutcome = expectLater(
        queued,
        throwsA(isA<OwnedFileLockCancelled>()),
      );
      final lifecycle = AppLifecycleService(
        sentry: _Sentry(),
        performanceMonitor: _Performance(),
      );
      lifecycle.didChangeAppLifecycleState(AppLifecycleState.detached);
      // No vault work or native consumer holds exist. Serialization alone must
      // protect this admitted restore and refuse the pending static operation.
      final (blocked, lines) = await probe();
      expect(lines.current, 'BLOCKED');
      expect(await blocked.exitCode, 2);
      release.complete();
      await Future.wait([active, queuedOutcome]);
      final (next, nextLines) = await probe();
      expect(nextLines.current, 'OWNED');
      next.stdin.writeln('release');
      expect(await next.exitCode, 0);
    },
    // Two processes must start and report here, 3.5 seconds on a quiet host. A
    // merge-gate host was measured standing almost still for 33 seconds.
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test(
    'engine detach releases idle media lock before the isolate dies',
    () async {
      await vault.withTemporaryFile<void>(
        extension: 'wav',
        onCancel: () {},
        action: (path) async {
          await File(path).writeAsBytes([1, 2, 3]);
        },
      );
      final lifecycle = AppLifecycleService(
        sentry: _Sentry(),
        performanceMonitor: _Performance(),
      );
      lifecycle.didChangeAppLifecycleState(AppLifecycleState.detached);
      final (successor, lines) = await probe();
      expect(lines.current, 'OWNED');
      successor.stdin.writeln('release');
      expect(await successor.exitCode, 0);
      // A new engine starts attached; in this isolate model that transition.
      lifecycle.didChangeAppLifecycleState(AppLifecycleState.resumed);
      // A fresh vault must do real media work, not just acquire the native lock.
      vault = repository.createMediaVault(
        identity: identity,
        admission: admission,
        exports: exports,
        isCurrent: () => true,
      );
      final writer = await vault.beginStore(intent(3));
      await writer.write(Stream.value([1, 2, 3]));
      await writer.close();
      await vault.withTemporaryFile<void>(
        version: version,
        extension: 'wav',
        onCancel: () {},
        action: (path) async =>
            expect(await File(path).readAsBytes(), [1, 2, 3]),
      );
      expect(
        await (await AppDirectories.getHermesMediaLockFile(
          identity: identity,
        )).exists(),
        isTrue,
      );
    },
  );

  test(
    'engine detach keeps the recorder lock and plaintext until native release',
    () async {
      final entered = Completer<String>();
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      var stopped = false;
      final work = vault.withTemporaryFile<void>(
        extension: 'wav',
        onCancel: () => stopped = true,
        action: (path) async {
          await File(path).writeAsBytes([1, 2, 3]);
          entered.complete(path);
          await release.future;
        },
      );
      final outcome = expectLater(work, throwsStateError);
      final path = await entered.future;
      final lifecycle = AppLifecycleService(
        sentry: _Sentry(),
        performanceMonitor: _Performance(),
      );
      lifecycle.didChangeAppLifecycleState(AppLifecycleState.detached);
      expect(stopped, isTrue);
      expect(await File(path).exists(), isTrue);
      final (busy, busyLines) = await probe();
      expect(busyLines.current, 'BLOCKED');
      expect(await busy.exitCode, 2);
      release.complete();
      await outcome;
      expect(await File(path).exists(), isFalse);
      final (successor, successorLines) = await probe();
      expect(successorLines.current, 'OWNED');
      successor.stdin.writeln('release');
      expect(await successor.exitCode, 0);
    },
  );

  test(
    'engine detach during import retains ownership until source settles',
    () async {
      final writer = await vault.beginStore(intent(3));
      final entered = Completer<void>();
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      Stream<List<int>> input() async* {
        entered.complete();
        await release.future;
        yield [1, 2, 3];
      }

      final writing = writer.write(input());
      final outcome = expectLater(
        writing,
        throwsA(anyOf(isA<StateError>(), isA<FormatException>())),
      );
      await entered.future;
      final lifecycle = AppLifecycleService(
        sentry: _Sentry(),
        performanceMonitor: _Performance(),
      );
      lifecycle.didChangeAppLifecycleState(AppLifecycleState.detached);
      final (busy, busyLines) = await probe();
      expect(busyLines.current, 'BLOCKED');
      expect(await busy.exitCode, 2);
      release.complete();
      await outcome;
      await writer.close();
      final (successor, successorLines) = await probe();
      expect(successorLines.current, 'OWNED');
      successor.stdin.writeln('release');
      expect(await successor.exitCode, 0);
    },
  );

  test(
    'temporary playback keeps its file and hold until consumer release',
    () async {
      final writer = await vault.beginStore(intent(3));
      await writer.write(Stream.value([1, 2, 3]));
      await writer.close();
      final started = Completer<String>();
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      var cancelled = false;
      final playback = vault.withTemporaryFile<void>(
        version: version,
        extension: 'wav',
        onCancel: () {
          cancelled = true;
        },
        action: (path) async {
          expect(await File(path).readAsBytes(), [1, 2, 3]);
          started.complete(path);
          await release.future;
        },
      );
      final expectation = expectLater(playback, throwsStateError);
      final path = await started.future;
      var drained = false;
      final drain = vault.quiesce().then((_) {
        drained = true;
      });
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(cancelled, isTrue);
      expect(drained, isFalse);
      expect(await File(path).exists(), isTrue);
      release.complete();
      await expectation;
      await drain;
      expect(await File(path).exists(), isFalse);
    },
  );

  test(
    'temporary recorder file is removed after actual import failure',
    () async {
      String? path;
      await expectLater(
        vault.withTemporaryFile<void>(
          extension: 'wav',
          onCancel: () {},
          action: (target) async {
            path = target;
            await File(target).writeAsBytes([1, 2, 3], flush: true);
            throw const FormatException('Synthetic import failure');
          },
        ),
        throwsFormatException,
      );
      expect(await File(path!).exists(), isFalse);
    },
  );

  test(
    'each receipt and an actual read independently retain shared bytes',
    () async {
      final write = await vault.beginStore(intent(3));
      await write.write(Stream.value([1, 2, 3]));
      await write.close();
      final bound = await repository.bindChannel(
        gatewayId: 'gateway',
        localDeviceId: 'device',
        channelId: 'channel',
        displayName: 'Synthetic',
      );
      await repository.queueMedia(
        conversationId: bound.conversationId,
        asset: version,
      );
      await db.customStatement(
        '''INSERT INTO hermes_message_media(role,message_binding_id,asset_id,asset_generation,
      channel_binding_id,direction,receipt_message_id,relay_media_id,event_id,event_sequence,
      relay_account_generation,relay_gateway_generation,app_device_id,app_device_generation,
      capability_revision_at_event,responsibility,inbound_attempt_count,transfer_state,cancel_state,created_at,updated_at)
      SELECT 'receipt',message_binding_id,asset_id,asset_generation,channel_binding_id,direction,'synthetic-message',
        '22222222-2222-4222-8222-222222222222','echo',1,
        '11111111-1111-4111-8111-111111111111','11111111-1111-4111-8111-111111111111',
        '11111111-1111-4111-8111-111111111111','11111111-1111-4111-8111-111111111111',
        1,'mediaRequired',0,'pending','none',1,1 FROM hermes_message_media WHERE role='upload'
      ''',
      );
      await db.customStatement(
        "DELETE FROM hermes_message_media WHERE role='upload'",
      );
      await vault.collectUnused();
      final reader = await vault.openVerifiedRead(version);
      expect(await reader.plaintext.expand((chunk) => chunk).toList(), [
        1,
        2,
        3,
      ]);
      await db.customStatement(
        "DELETE FROM hermes_message_media WHERE role='receipt'",
      );
      await vault.collectUnused();
      expect(await repository.readMediaAsset(version), isNotNull);
      await reader.close();
      await vault.collectUnused();
      expect(await repository.readMediaAsset(version), isNull);
    },
  );

  test(
    'exact inbound retry waits for old holds and replaces only failed ciphertext',
    () async {
      final incoming = HermesMediaStoreIntent(
        version: version,
        direction: HermesMessageDirection.inbound,
        kind: HermesMediaKind.document,
        mimeType: 'text/plain',
        displayName: 'Synthetic',
        size: 3,
        expectedSha256: sha256.convert([1, 2, 3]).toString(),
      );
      final failed = await vault.beginStore(incoming);
      await expectLater(
        failed.write(Stream.value([9, 9, 9])),
        throwsA(isA<FormatException>()),
      );
      await expectLater(vault.beginStore(incoming), throwsStateError);
      await failed.close();
      final retry = await vault.beginStore(incoming);
      final ready = await retry.write(Stream.value([1, 2, 3]));
      expect(ready.state, HermesMediaAssetState.ready);
      expect(ready.version, version);
      await retry.close();
      final read = await vault.openVerifiedRead(version);
      expect(await read.plaintext.expand((bytes) => bytes).toList(), [1, 2, 3]);
      await read.close();
      await expectLater(vault.beginStore(incoming), throwsStateError);
      expect(
        (await repository.readMediaAsset(version))!.state,
        HermesMediaAssetState.ready,
      );
    },
  );

  test(
    'a real child is excluded through same-identity rebuild until true release',
    () async {
      final writing = await vault.beginStore(intent(3));
      await writing.write(Stream.value([1, 2, 3]));
      await writing.close();
      final (first, firstLines) = await probe();
      expect(firstLines.current, 'BLOCKED');
      expect(await first.exitCode, 2);
      await vault.quiesce();
      await db.close();
      db = AppDatabase.forTesting(
        NativeDatabase.memory(),
        localDataIdentity: identity,
      );
      repository = DriftHermesMessengerRepository(db);
      vault = repository.createMediaVault(
        identity: identity,
        admission: admission,
        exports: exports,
        isCurrent: () => true,
      );
      final (rebuilt, rebuiltLines) = await probe();
      expect(rebuiltLines.current, 'BLOCKED');
      expect(await rebuilt.exitCode, 2);
      await db.close();
      await HermesMediaVault.releaseClosedPartition(identity);
      final (released, releasedLines) = await probe();
      expect(releasedLines.current, 'OWNED');
      released.stdin.writeln('release');
      expect(await released.exitCode, 0);
    },
  );

  test(
    'foreign process lock blocks every media mutation; process death permits recovery',
    () async {
      final (foreign, lines) = await probe(
        readinessDelay: const Duration(milliseconds: 5100),
      );
      expect(lines.current, 'OWNED');
      await expectLater(vault.beginStore(intent(3)), throwsStateError);
      expect(await db.select(db.hermesMediaAssets).get(), isEmpty);
      final directory = await AppDirectories.getHermesMediaDirectory(
        identity: identity,
      );
      expect(await directory.exists(), isFalse);
      foreign.kill(ProcessSignal.sigkill);
      await foreign.exitCode;
      final writing = await vault.beginStore(intent(3));
      await writing.write(Stream.value([1, 2, 3]));
      await writing.close();
      expect(
        (await repository.readMediaAsset(version))!.state,
        HermesMediaAssetState.ready,
      );
    },
  );

  test(
    'SQL precedes source subscription; encrypted publication and independent holds',
    () async {
      final bytes = Uint8List.fromList(List.generate(262161, (i) => i % 251));
      final operation = await vault.beginStore(intent(bytes.length));
      var subscribed = false;
      Stream<List<int>> source() async* {
        subscribed = true;
        expect(
          (await repository.readMediaAsset(version))!.state,
          HermesMediaAssetState.staging,
        );
        yield* chunks(bytes);
      }

      expect(subscribed, isFalse);
      final saved = await operation.write(source());
      expect(saved.sha256, sha256.convert(bytes).toString());
      expect(saved.state, HermesMediaAssetState.ready);
      final directory = await AppDirectories.getHermesMediaDirectory(
        identity: identity,
      );
      final encrypted = await File(
        '${directory.path}/${version.assetId}.uhm',
      ).readAsBytes();
      expect(encrypted.length, bytes.length + 64 + 128);
      expect(encrypted.sublist(0, 4), [85, 72, 77, 76]);
      await vault.collectUnused();
      expect(await repository.readMediaAsset(version), isNotNull);
      final first = await vault.openVerifiedRead(version);
      final second = await vault.openVerifiedRead(version);
      await operation.close();
      final read = await first.plaintext.expand((chunk) => chunk).toList();
      expect(read, bytes);
      await first.close();
      await vault.collectUnused();
      expect(await repository.readMediaAsset(version), isNotNull);
      await second.close();
      await vault.collectUnused();
      expect(await repository.readMediaAsset(version), isNull);
      expect(await directory.list().toList(), isEmpty);
      await exports.waitForIdle().timeout(const Duration(seconds: 1));
    },
  );

  test(
    'portable media uses the outer key and rejects corrupt or incomplete records',
    () async {
      const parameters = crypto_isolate.Argon2idParameters(
        memoryKiB: 64,
        iterations: 1,
        parallelism: 1,
      );
      final encryption = BackupEncryptionService(
        argon2idParameters: parameters,
      );
      final salt = encryption.generateSalt();
      final wrapping = await crypto_isolate.deriveArgon2idKeyInBackground(
        secret: Uint8List.fromList(utf8.encode('synthetic-passphrase')),
        salt: salt,
        parameters: parameters,
      );
      final material = BackupEncryptionKeyMaterial(
        passphraseKdfSalt: base64Encode(salt),
        passphraseWrappingKey: base64Encode(wrapping),
        deviceWrappingKey: base64Encode(List.filled(32, 17)),
        passphraseKdf: BackupPassphraseKdf.argon2id,
        argon2idParameters: parameters,
        argon2idProfileVersion: encryption.currentArgon2idProfileVersion,
      );
      final bytes = Uint8List.fromList(List.generate(262161, (i) => i % 251));
      final writing = await vault.beginStore(intent(bytes.length));
      final asset = await writing.write(chunks(bytes));
      const codec = HermesMediaBackupCodec();
      Future<Uint8List> capture() =>
          encryption.createWrappedEncryptedBackupScoped(
            keyMaterial: material,
            buildArchive: (keys) async {
              final lease = await vault.openVerifiedRead(version);
              try {
                return await codec.encode(
                  keys: keys,
                  asset: asset,
                  lease: lease,
                  maximumBytes: 300000,
                );
              } finally {
                await lease.close();
              }
            },
          );
      final backup = await capture();
      final second = await capture();
      expect(backup, isNot(second));
      // Portable decoding must not read the source SQLCipher key.
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            channel,
            (call) async => throw StateError('Device key unavailable'),
          );
      for (final useDevice in [false, true]) {
        await encryption.consumeBackupDataScoped<void>(
          fileData: backup,
          securityKey: useDevice ? null : 'synthetic-passphrase',
          keyMaterial: useDevice ? material : null,
          consume: (payload, keys) async {
            final decoded = <int>[];
            await codec.decodeInto(
              keys: keys!,
              asset: asset,
              ciphertext: payload,
              consume: (stream) async {
                await for (final chunk in stream) {
                  decoded.addAll(chunk);
                }
              },
            );
            expect(decoded, bytes);
            for (final position in [0, 70, 90, payload.length - 1]) {
              final corrupt = Uint8List.fromList(payload)..[position] ^= 1;
              await expectLater(
                codec.decodeInto(
                  keys: keys,
                  asset: asset,
                  ciphertext: corrupt,
                  consume: (stream) async {
                    await stream.drain<void>();
                  },
                ),
                throwsA(isA<FormatException>()),
              );
            }
            await expectLater(
              codec.decodeInto(
                keys: keys,
                asset: asset,
                ciphertext: payload,
                consume: (_) async {},
              ),
              throwsA(isA<FormatException>()),
            );
          },
        );
      }
      await writing.close();
    },
  );

  test(
    'cancel before subscription persists the outcome and drains its hold',
    () async {
      final operation = await vault.beginStore(intent(3));
      operation.requestCancel();
      await operation.close();
      expect(
        (await repository.readMediaAsset(version))!.reasonCode,
        HermesMediaReasonCode.cancelled,
      );
      await exports.waitForIdle().timeout(const Duration(seconds: 1));
      final directory = await AppDirectories.getHermesMediaDirectory(
        identity: identity,
      );
      expect(await directory.list().toList(), isEmpty);
    },
  );

  test(
    'cancel before subscription reports cleanup failure before recovery collects the unowned row',
    () async {
      final operation = await vault.beginStore(intent(3));
      await db.customStatement(
        "CREATE TRIGGER synthetic_cleanup_failure BEFORE UPDATE ON hermes_media_assets "
        "BEGIN SELECT RAISE(ABORT,'synthetic_cleanup_failure'); END",
      );
      operation.requestCancel();
      await expectLater(operation.close(), throwsA(anything));
      expect(
        (await repository.readMediaAsset(version))!.state,
        HermesMediaAssetState.staging,
      );
      await exports.waitForIdle().timeout(const Duration(seconds: 1));
      await db.customStatement('DROP TRIGGER synthetic_cleanup_failure');
      await vault.recover();
      expect(await repository.readMediaAsset(version), isNull);
    },
  );

  test(
    'an erasure timeout retains a finished reader until its consumer closes',
    () async {
      final writing = await vault.beginStore(intent(3));
      await writing.write(Stream.value([1, 2, 3]));
      await writing.close();
      final reader = await vault.openVerifiedRead(version);
      await reader.plaintext.drain<void>();
      final directory = await AppDirectories.getHermesMediaDirectory(
        identity: identity,
      );
      final erasing = HermesMediaVault.erasePartition(identity);
      expect(
        await erasing
            .then((_) => true)
            .timeout(const Duration(milliseconds: 50), onTimeout: () => false),
        isFalse,
      );
      expect(
        await File(p.join(directory.path, '${version.assetId}.uhm')).exists(),
        isTrue,
      );
      await reader.close();
      await erasing.timeout(const Duration(seconds: 2));
      expect(await directory.exists(), isFalse);
      await exports.waitForIdle().timeout(const Duration(seconds: 1));
    },
  );

  for (final crash in [
    HermesMediaRestorePhase.oldPreserving,
    HermesMediaRestorePhase.oldPreserved,
    HermesMediaRestorePhase.candidateActivating,
    HermesMediaRestorePhase.candidateActive,
  ]) {
    test(
      'media rename recovery retains the old same-UUID bytes at ${crash.name}',
      () async {
        const token = '55555555-5555-4555-8555-555555555555';
        final write = await vault.beginStore(intent(3));
        final old = await write.write(Stream.value([1, 2, 3]));
        await write.close();
        final active = await AppDirectories.getHermesMediaDirectory(
          identity: identity,
        );
        final oldBytes = await File(
          p.join(active.path, '${version.assetId}.uhm'),
        ).readAsBytes();
        final target = HermesStoredMedia(
          version: old.version,
          direction: old.direction,
          kind: old.kind,
          mimeType: old.mimeType,
          displayName: old.displayName,
          state: HermesMediaAssetState.ready,
          size: 3,
          sha256: sha256.convert([4, 5, 6]).toString(),
          ciphertextSize: null,
          ciphertextSha256: null,
        );
        final staged = await vault.stageRestoredFile(
          operationToken: token,
          asset: target,
          plaintext: Stream.value([4, 5, 6]),
        );
        expect(staged.sha256, target.sha256);
        final set = await HermesMediaVault.captureRestoreSet(identity, token, {
          version.assetId: 1,
        });
        expect(set.candidateFiles.single.sha256, staged.ciphertextSha256);
        var phase = HermesMediaRestorePhase.prepared;
        await expectLater(
          HermesMediaVault.activateRestoreSet(identity, set, phase, (
            next,
          ) async {
            phase = next;
            if (next == crash) throw StateError('Synthetic crash');
          }),
          throwsStateError,
        );
        // Close the database and actual owner, then recover using a fresh lock handle.
        await db.close();
        await HermesMediaVault.releaseClosedPartition(identity);
        await HermesMediaVault.activateRestoreSet(identity, set, phase, (
          next,
        ) async {
          phase = next;
        });
        expect(phase, HermesMediaRestorePhase.candidateActive);
        final candidateBytes = await File(
          p.join(active.path, '${version.assetId}.uhm'),
        ).readAsBytes();
        expect(candidateBytes, isNot(oldBytes));
        expect(
          await File(
            '${active.path}.rollback.$token/${version.assetId}.uhm',
          ).readAsBytes(),
          oldBytes,
        );
        await HermesMediaVault.rollbackRestoreSet(identity, set, (next) async {
          phase = next;
        });
        expect(phase, HermesMediaRestorePhase.rollbackComplete);
        expect(
          await File(
            p.join(active.path, '${version.assetId}.uhm'),
          ).readAsBytes(),
          oldBytes,
        );
        await HermesMediaVault.rollbackRestoreSet(identity, set, (next) async {
          phase = next;
        });
        expect(
          await Directory('${active.path}.stage.$token').exists(),
          isFalse,
        );
        expect(
          await Directory('${active.path}.rollback.$token').exists(),
          isFalse,
        );
      },
    );
  }

  for (final failure in ['short', 'long', 'digest', 'unbounded']) {
    test('rejects $failure without READY publication', () async {
      final operation = await vault.beginStore(
        intent(3, digest: failure == 'digest' ? '0' * 64 : null),
      );
      try {
        final bytes = failure == 'short'
            ? [1, 2]
            : failure == 'long'
            ? [1, 2, 3, 4]
            : failure == 'unbounded'
            ? List.filled(262145, 1)
            : [1, 2, 3];
        await expectLater(
          operation.write(Stream.value(bytes)),
          throwsA(isA<FormatException>()),
        );
        expect(
          (await repository.readMediaAsset(version))!.state,
          HermesMediaAssetState.unavailable,
        );
      } finally {
        await operation.close();
      }
      await vault.collectUnused();
      expect(await repository.readMediaAsset(version), isNull);
    });
  }

  test(
    'cancellation waits for actual source cancellation before releasing ownership',
    () async {
      final reading = Completer<void>();
      final cancelled = Completer<void>();
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      final source = StreamController<List<int>>(
        onListen: reading.complete,
        onCancel: () async {
          cancelled.complete();
          await release.future;
        },
      );
      final operation = await vault.beginStore(intent(3));
      final writing = operation.write(source.stream);
      final failed = expectLater(writing, throwsA(anything));
      // Cancel a source that is being read: before that nobody would cancel it.
      await reading.future;
      operation.requestCancel();
      await cancelled.future;
      final closing = operation.close();
      expect(
        await exports
            .waitForIdle()
            .then((_) => true)
            .timeout(const Duration(milliseconds: 50), onTimeout: () => false),
        isFalse,
      );
      release.complete();
      await failed;
      await closing;
      await exports.waitForIdle().timeout(const Duration(seconds: 1));
      expect(
        (await repository.readMediaAsset(version))!.state,
        HermesMediaAssetState.unavailable,
      );
    },
  );

  test(
    'cross-asset ciphertext and symlink substitutions cannot be read',
    () async {
      final first = await vault.beginStore(intent(3));
      await first.write(Stream.value([1, 2, 3]));
      const other = HermesMediaAssetVersion(
        '22222222-2222-4222-8222-222222222222',
        1,
      );
      final second = await vault.beginStore(intent(3, target: other));
      await second.write(Stream.value([1, 2, 3]));
      try {
        final directory = await AppDirectories.getHermesMediaDirectory(
          identity: identity,
        );
        final source = File('${directory.path}/${version.assetId}.uhm');
        final target = File('${directory.path}/${other.assetId}.uhm');
        await source.copy(target.path);
        await expectLater(
          vault.openVerifiedRead(other),
          throwsA(isA<FormatException>()),
        );
        await target.delete();
        await Link(target.path).create(source.path);
        await expectLater(
          vault.openVerifiedRead(other),
          throwsA(isA<StateError>()),
        );
        await Link(target.path).delete();
      } finally {
        await first.close();
        await second.close();
      }
    },
  );

  group('scoped media keys', () {
    late List<Uint8List> observed;
    late List<Uint8List> snapshots;
    setUp(() {
      observed = [];
      snapshots = [];
      hermesMediaScopedKeyObserverForTesting = (key) {
        observed.add(key);
        snapshots.add(Uint8List.fromList(key));
      };
    });
    tearDown(() => hermesMediaScopedKeyObserverForTesting = null);

    void expectAllZeroed() {
      expect(observed, isNotEmpty);
      for (final key in observed) {
        expect(key, hasLength(32));
        expect(key.every((b) => b == 0), isTrue, reason: 'key not zeroed');
      }
      for (final snapshot in snapshots) {
        expect(snapshot.any((b) => b != 0), isTrue);
      }
    }

    Uint8List lengthPrefix(List<int> bytes) {
      final result = Uint8List(4 + bytes.length);
      ByteData.sublistView(result).setUint32(0, bytes.length);
      result.setRange(4, result.length, bytes);
      return result;
    }

    test(
      'are zeroed after store and read, and match the v1 derivation',
      () async {
        final writer = await vault.beginStore(intent(3));
        await writer.write(Stream.value([1, 2, 3]));
        await writer.close();
        final reader = await vault.openVerifiedRead(version);
        expect(await reader.plaintext.expand((chunk) => chunk).toList(), [
          1,
          2,
          3,
        ]);
        await reader.close();
        // encode, write-verify, read-verify and the plaintext read.
        expect(observed, hasLength(4));
        expectAllZeroed();

        // Independent v1 reference: the stored bytes must still decrypt with
        // the HKDF key the format has always used.
        final directory = await AppDirectories.getHermesMediaDirectory(
          identity: identity,
        );
        final stored = await File(
          '${directory.path}/${version.assetId}.uhm',
        ).readAsBytes();
        final header = stored.sublist(0, 64);
        expect(ascii.decode(header.sublist(0, 4)), 'UHML');
        final context = Uint8List.fromList([
          ...lengthPrefix(utf8.encode('unboundchat-hermes-local-media:v1')),
          ...lengthPrefix(utf8.encode(identity.namespace!)),
          ...lengthPrefix(utf8.encode(version.assetId)),
          ...lengthPrefix(utf8.encode('${version.generation}')),
          ...lengthPrefix(utf8.encode('outbound')),
          ...header.sublist(28, 44),
        ]);
        final reference =
            await cg.Hkdf(hmac: cg.Hmac.sha256(), outputLength: 32).deriveKey(
              secretKey: cg.SecretKey(List.filled(32, 0x12)),
              nonce: sha256.convert(context).bytes,
              info: utf8.encode('unboundchat-hermes-local-asset-key:v1'),
            );
        final referenceBytes = await reference.extractBytes();
        for (final snapshot in snapshots) {
          expect(snapshot, referenceBytes);
        }
        final prefix = stored.sublist(64, 80);
        final nonce = Uint8List(12)..setRange(0, 8, header, 44);
        final plain = await cg.AesGcm.with256bits().decrypt(
          cg.SecretBox(
            stored.sublist(80, 83),
            nonce: nonce,
            mac: cg.Mac(stored.sublist(83, 99)),
          ),
          secretKey: reference,
          aad: [
            ...lengthPrefix(utf8.encode('unboundchat-hermes-local-record:v1')),
            ...lengthPrefix(context),
            ...lengthPrefix(header),
            ...prefix,
          ],
        );
        expect(plain, [1, 2, 3]);
      },
    );

    test('are zeroed when the store fails', () async {
      final operation = await vault.beginStore(intent(3, digest: '0' * 64));
      try {
        await expectLater(
          operation.write(Stream.value([1, 2, 3])),
          throwsA(isA<FormatException>()),
        );
      } finally {
        await operation.close();
      }
      expect(observed, hasLength(1));
      expectAllZeroed();
    });

    test('are zeroed when an authenticated read fails', () async {
      final writer = await vault.beginStore(intent(3));
      await writer.write(Stream.value([1, 2, 3]));
      await writer.close();
      final directory = await AppDirectories.getHermesMediaDirectory(
        identity: identity,
      );
      final file = File('${directory.path}/${version.assetId}.uhm');
      final bytes = await file.readAsBytes();
      bytes[80] ^= 0xff;
      await file.writeAsBytes(bytes, flush: true);
      observed.clear();
      snapshots.clear();
      await expectLater(
        vault.openVerifiedRead(version),
        throwsA(isA<FormatException>()),
      );
      expect(observed, hasLength(1));
      expectAllZeroed();
    });
  });
}
