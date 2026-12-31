// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:file_picker/file_picker.dart';
import 'package:image/image.dart' as img;
import 'package:file_picker/src/platform/file_picker_platform_interface.dart';
import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/storage/owned_file_lock.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/services/file/file_picker_service.dart';
import 'package:unboundchat/services/hermes/hermes_media_picker.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/file/image_saver_service.dart';
import 'package:unboundchat/services/hermes/hermes_media_vault.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';

final class _BusyAfterAccepted extends Fake implements HermesMediaVaultPort {
  _BusyAfterAccepted(this.delegate);
  final HermesMediaVaultPort delegate;
  var starts = 0;
  @override
  Future<T> withTemporaryFile<T>({
    HermesMediaAssetVersion? version,
    required String extension,
    required void Function() onCancel,
    required Future<T> Function(String path) action,
  }) {
    if (++starts == 2) return Future.error(OwnedFileLockBusy());
    return delegate.withTemporaryFile(
      version: version,
      extension: extension,
      onCancel: onCancel,
      action: action,
    );
  }

  @override
  Future<HermesMediaWriteOperation> beginStore(HermesMediaStoreIntent intent) =>
      delegate.beginStore(intent);
  @override
  Future<HermesMediaReadLease> openVerifiedRead(
    HermesMediaAssetVersion version,
  ) => delegate.openVerifiedRead(version);
  @override
  Future<void> collectUnused() => delegate.collectUnused();
}

final class _FailedSaver extends FileSaverService {
  @override
  Future<String> saveFile(
    String sourcePath, {
    String? customName,
    bool Function()? isCurrent,
    bool promptIfUnconfigured = false,
  }) async {
    throw FileSaveException(
      'private destination detail',
      type: FileSaveFailureType.destinationOutcomeUnknown,
    );
  }
}

final class _ReturnedSave extends FileSaverService {
  _ReturnedSave(this.destination);
  final String destination;
  @override
  Future<String> saveFile(
    String sourcePath, {
    String? customName,
    bool Function()? isCurrent,
    bool promptIfUnconfigured = false,
  }) async => destination;
}

final class _ReturnedFiles extends FilePickerService {
  _ReturnedFiles(this.selection);
  final List<PickedAttachment> selection;

  @override
  Future<List<PickedAttachment>> pickProjectFiles({
    int maxSourceBytes = FilePickerService.maxProjectFileSize,
    bool allowMultiple = true,
    List<String>? rejectedFiles,
  }) async => selection;
}

final class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
  @override
  Future<String?> getTemporaryPath() async => '$path/cache';
  @override
  Future<String?> getDownloadsPath() async => '$path/downloads';
}

final class _Interaction implements TrustedPlatformInteractionRunner {
  int calls = 0;
  @override
  Future<T> runTrustedPlatformInteraction<T>(Future<T> Function() action) {
    calls++;
    return action();
  }
}

final class _NativePicker extends FilePickerPlatform {
  FilePickerResult? result;
  Object? failure;
  String? destination;
  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
    bool cancelUploadOnWindowBlur = true,
  }) async {
    if (failure case final error?) throw error;
    expect(allowMultiple, isTrue);
    return result;
  }

  @override
  Future<String?> saveFile({
    String? dialogTitle,
    String? fileName,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Uint8List? bytes,
    bool lockParentWindow = false,
  }) async => destination;
}

/// Records a `pick` callback so its outcome is checked after `pick` settles.
///
/// `HermesMediaPicker.pick` counts a failed callback as one refused file and
/// completes normally, so an `expect` or `fail` inside the callback cannot
/// fail the test by itself, and a callback that never runs goes unnoticed.
final class _UseRecorder {
  var _calls = 0;
  final _errors = <Object>[];

  Future<void> Function(HermesStoredMedia) wrap(
    Future<void> Function(HermesStoredMedia) use,
  ) => (asset) async {
    _calls++;
    try {
      await use(asset);
    } catch (error) {
      _errors.add(error);
      rethrow;
    }
  };

  /// Fails on an error thrown inside the callback, then on a wrong call count.
  void expectSettled({required int calls}) {
    expect(_errors, isEmpty, reason: 'a check inside the pick callback failed');
    expect(_calls, calls, reason: 'pick callback calls');
  }
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late AppDatabase db;
  late HermesMediaVaultPort vault;
  late HermesMediaPicker picker;
  late _NativePicker native;
  late _Interaction interactions;
  final identity = LocalDataIdentity.authenticated('synthetic-picker-account');
  const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  setUp(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    root = await Directory.systemTemp.createTemp('hermes-media-picker-');
    // Saves read the download location from preferences; without them the
    // save fails before it starts.
    SharedPreferences.setMockInitialValues({});
    final original = FilePickerPlatform.instance;
    final oldPaths = PathProviderPlatform.instance;
    addTearDown(() {
      FilePickerPlatform.instance = original;
      PathProviderPlatform.instance = oldPaths;
    });
    native = _NativePicker();
    FilePickerPlatform.instance = native;
    AppDirectories.clearCache();
    PathProviderPlatform.instance = _Paths(root.path);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          channel,
          (call) async => call.method == 'read' ? '12' * 32 : null,
        );
    db = AppDatabase.forTesting(
      NativeDatabase.memory(),
      localDataIdentity: identity,
    );
    final repository = DriftHermesMessengerRepository(db);
    vault = repository.createMediaVault(
      identity: identity,
      admission: LocalDataWorkAdmissionBarrier(identity),
      exports: LocalDataExportOperationBarrier(),
      isCurrent: () => true,
    );
    interactions = _Interaction();
    picker = HermesMediaPicker(
      vault: vault,
      platformInteractions: interactions,
      files: FilePickerService(
        identity: identity,
        platformInteractions: interactions,
      ),
    );
  });
  tearDown(() async {
    await db.close();
    await HermesMediaVault.releaseClosedPartition(identity);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    AppDirectories.clearCache();
    await root.delete(recursive: true);
  });
  Future<File> select(String extension, {int size = 3}) async {
    final file = File('${root.path}/synthetic.$extension');
    final handle = await file.open(mode: FileMode.writeOnly);
    await handle.writeFrom([1, 2, 3]);
    await handle.truncate(size);
    await handle.close();
    native.result = FilePickerResult([
      PlatformFile(path: file.path, name: 'synthetic.$extension', size: size),
    ]);
    return file;
  }

  for (final (format, header, stem) in [
    ('TIFF', [0x49, 0x49, 0x2a, 0], 'scan'),
    ('HEIC', [0, 0, 0, 24, ...'ftypheic'.codeUnits], 'scan'),
    ('WebP over the name limit', [...'RIFF0000WEBP'.codeUnits], 'a' * 251),
  ]) {
    test('keeps the original draft metadata for $format', () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final name = '$stem.png';
      final bytes = Uint8List.fromList(header);
      final file = await File('${root.path}/$name').writeAsBytes(bytes);
      native.result = FilePickerResult([
        PlatformFile(path: file.path, name: name, size: bytes.length),
      ]);
      final used = _UseRecorder();
      final verify = used.wrap((asset) async {
        expect(asset.mimeType, 'image/png');
        expect(asset.displayName, name);
        expect(await vault.readVerifiedBytes(asset.version), bytes);
      });
      await picker.pick(isCurrent: () => true, onCancel: () {}, use: verify);
      await picker.drop(
        paths: [file.path],
        isCurrent: () => true,
        onCancel: () {},
        use: verify,
      );
      used.expectSettled(calls: 2);
      final reason = stem == 'scan'
          ? 'unsupported_image_type'
          : 'image_name_too_long';
      final events = logs.where(
        (line) => line.contains('event=storage.file_picker.degraded'),
      );
      expect(events, hasLength(2));
      for (final event in events) {
        expect(event, contains('reason=$reason'));
        expect(event, isNot(contains(name)));
        expect(event, isNot(contains(root.path)));
      }
    });
  }

  test('any-file selection refuses only the corrupt bitmap', () async {
    final bad = await File('${root.path}/bad.bmp').writeAsBytes(
      img.encodeBmp(img.Image(width: 2, height: 2)).sublist(0, 20),
    );
    final good = await File(
      '${root.path}/valid.png',
    ).writeAsBytes(img.encodePng(img.Image(width: 2, height: 2)));
    native.result = FilePickerResult([
      for (final file in [good, bad])
        PlatformFile(
          path: file.path,
          name: file.uri.pathSegments.last,
          size: await file.length(),
        ),
    ]);
    final rejected = <String>[];
    final accepted = await FilePickerService().pickAnyFiles(
      rejectedFiles: rejected,
    );
    expect(accepted.single.path, good.path);
    expect(rejected, [bad.path]);
  });

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    test('Hermes refuses oversized bitmap sources on $platform', () async {
      debugDefaultTargetPlatformOverride = platform;
      final bytes = Uint8List(hermesMediaMaximumBytes + 1)
        ..setAll(0, img.encodeBmp(img.Image(width: 2, height: 2)));
      final file = await File('${root.path}/padded.png').writeAsBytes(bytes);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final used = _UseRecorder();
      final use = used.wrap((_) async {});
      await picker.drop(
        paths: [file.path],
        isCurrent: () => true,
        onCancel: () {},
        use: use,
      );
      used.expectSettled(calls: 0);
      expect(
        logs.where((line) => line.contains('reason=size_limit')),
        hasLength(1),
      );
    });
  }

  test('Hermes applies its limit to PNG after bitmap conversion', () async {
    // Pad a tiny generated BMP so the test exercises encoded size without a large pixel allocation.
    final small = img.encodeBmp(img.Image(width: 3, height: 2));
    final file = await File('${root.path}/padded.bmp').writeAsBytes(small);
    final handle = await file.open(mode: FileMode.append);
    await handle.truncate(FilePickerService.maxProjectFileSize + 1);
    await handle.close();
    native.result = FilePickerResult([
      PlatformFile(
        path: file.path,
        name: 'padded.bmp',
        size: await file.length(),
      ),
    ]);
    final used = _UseRecorder();
    final verify = used.wrap((asset) async {
      expect(asset.mimeType, 'image/png');
      expect(asset.size, lessThan(hermesMediaMaximumBytes));
      expect(
        img.decodePng(await vault.readVerifiedBytes(asset.version))?.width,
        3,
      );
    });
    await picker.pick(isCurrent: () => true, onCancel: () {}, use: verify);
    await picker.drop(
      paths: [file.path],
      isCurrent: () => true,
      onCancel: () {},
      use: verify,
    );
    used.expectSettled(calls: 2);
  });

  test(
    'extensionless bitmap becomes PNG in the vault for picker and drop',
    () async {
      final bytes = img.encodeBmp(img.Image(width: 3, height: 2));
      final file = await File('${root.path}/picture').writeAsBytes(bytes);
      native.result = FilePickerResult([
        PlatformFile(path: file.path, name: 'picture', size: bytes.length),
      ]);
      final used = _UseRecorder();
      final verify = used.wrap((asset) async {
        expect(asset.kind, HermesMediaKind.image);
        expect(asset.mimeType, 'image/png');
        expect(asset.displayName, 'picture.png');
        expect(
          img.decodePng(await vault.readVerifiedBytes(asset.version))?.width,
          3,
        );
      });
      await picker.pick(isCurrent: () => true, onCancel: () {}, use: verify);
      await picker.drop(
        paths: [file.path],
        isCurrent: () => true,
        onCancel: () {},
        use: verify,
      );
      used.expectSettled(calls: 2);
    },
  );

  test('files and drop use the encoded image format in the draft', () async {
    final photo = await select('png');
    final bytes = Uint8List.fromList([0xff, 0xd8, 0xff, 0xe0]);
    await photo.writeAsBytes(bytes);
    final used = _UseRecorder();
    final verify = used.wrap((asset) async {
      expect(asset.mimeType, 'image/jpeg');
      expect(asset.displayName, 'synthetic.jpg');
      expect(await vault.readVerifiedBytes(asset.version), bytes);
    });
    final files = await FilePickerService().pickAnyFiles();
    expect(files.single.name, 'synthetic.jpg');
    expect(files.single.mimeType, 'image/jpeg');
    await picker.drop(
      paths: [photo.path],
      isCurrent: () => true,
      onCancel: () {},
      use: verify,
    );
    await picker.pick(isCurrent: () => true, onCancel: () {}, use: verify);
    used.expectSettled(calls: 2);
  });

  for (final platform in [
    TargetPlatform.linux,
    TargetPlatform.windows,
    TargetPlatform.macOS,
  ]) {
    for (final extension in ['pdf', 'png']) {
      test(
        '$platform picks and saves $extension through ordinary chat paths',
        () async {
          debugDefaultTargetPlatformOverride = platform;
          await select(extension);
          final used = _UseRecorder();
          await picker.pick(
            isCurrent: () => true,
            onCancel: () {},
            use: used.wrap((asset) async {
              expect(picker.canSave, isTrue);
              String? verifiedPath;
              expect(
                await picker.export(
                  asset: asset,
                  mode: HermesMediaExportMode.save,
                  isCurrent: () => true,
                  onSaved: (path) => verifiedPath = path,
                ),
                HermesMediaExportResult.saved,
              );
              expect(
                verifiedPath,
                '${root.path}/downloads/UnboundChat/synthetic.$extension',
              );
              expect(
                await File(
                  '${root.path}/downloads/UnboundChat/synthetic.$extension',
                ).readAsBytes(),
                [1, 2, 3],
              );
            }),
          );
          used.expectSettled(calls: 1);
        },
      );
    }
  }

  test(
    'desktop context Save returns a verified system-dialog receipt',
    () async {
      await select('pdf');
      native.destination = '${root.path}/selected.pdf';
      final used = _UseRecorder();
      await picker.pick(
        isCurrent: () => true,
        onCancel: () {},
        use: used.wrap((asset) async {
          String? receipt;
          expect(
            await picker.export(
              asset: asset,
              mode: HermesMediaExportMode.save,
              isCurrent: () => true,
              promptIfUnconfigured: true,
              onSaved: (path) => receipt = path,
            ),
            HermesMediaExportResult.saved,
          );
          expect(receipt, native.destination);
          expect(await File(receipt!).readAsBytes(), [1, 2, 3]);
        }),
      );
      used.expectSettled(calls: 1);
    },
  );

  for (final platform in [
    TargetPlatform.linux,
    TargetPlatform.windows,
    TargetPlatform.macOS,
  ]) {
    test('$platform picker failure logs a stable code without paths', () async {
      debugDefaultTargetPlatformOverride = platform;
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      native.failure = StateError('private picker detail');
      final used = _UseRecorder();
      await expectLater(
        picker.pick(
          isCurrent: () => true,
          onCancel: () {},
          use: used.wrap((_) async {}),
        ),
        throwsStateError,
      );
      used.expectSettled(calls: 0);
      expect(logs.join(), contains('ui.hermes_chat_action.failed'));
      expect(logs.join(), contains('operation=pick'));
      expect(logs.join(), contains('errorCode=unknown_storage'));
      expect(logs.join(), contains('failureCategory=StateError'));
      expect(logs.join(), isNot(contains('private picker detail')));
    });
    test('$platform save failure logs a stable code', () async {
      debugDefaultTargetPlatformOverride = platform;
      await select('pdf');
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final failed = HermesMediaPicker(
        files: picker.files,
        vault: vault,
        platformInteractions: interactions,
        fileSaver: _FailedSaver(),
      );
      final used = _UseRecorder();
      await picker.pick(
        isCurrent: () => true,
        onCancel: () {},
        use: used.wrap((asset) async {
          await expectLater(
            failed.export(
              asset: asset,
              mode: HermesMediaExportMode.save,
              isCurrent: () => true,
            ),
            throwsA(isA<FileSaveException>()),
          );
        }),
      );
      used.expectSettled(calls: 1);
      expect(logs.join(), contains('ui.hermes_chat_action.failed'));
      expect(logs.join(), contains('operation=export_save'));
      expect(
        logs.join(),
        contains('errorCode=file_save_destination_outcome_unknown'),
      );
      expect(logs.join(), isNot(contains('private destination detail')));
    });
  }

  test(
    'an unknown save outcome logs its code without claiming success',
    () async {
      await select('pdf');
      final output = File('${root.path}/incomplete.pdf');
      await output.writeAsBytes([9]);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      String? verifiedPath;
      final uncertain = HermesMediaPicker(
        files: picker.files,
        vault: vault,
        platformInteractions: interactions,
        fileSaver: _ReturnedSave(output.path),
      );
      final used = _UseRecorder();
      await picker.pick(
        isCurrent: () => true,
        onCancel: () {},
        use: used.wrap((asset) async {
          expect(
            await uncertain.export(
              asset: asset,
              mode: HermesMediaExportMode.save,
              isCurrent: () => true,
              onSaved: (path) => verifiedPath = path,
            ),
            HermesMediaExportResult.unconfirmed,
          );
        }),
      );
      used.expectSettled(calls: 1);
      expect(verifiedPath, isNull);
      final events = logs
          .where((line) => line.contains('operation=export_save'))
          .join();
      expect(events, contains('ui.hermes_chat_action.degraded'));
      expect(
        events,
        contains('errorCode=file_save_destination_outcome_unknown'),
      );
      expect(events, isNot(contains('ui.hermes_chat_action.ok')));
    },
  );

  test('a picker timeout stays an unknown outcome in the log', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    native.failure = TimeoutException('private picker detail');
    final used = _UseRecorder();
    await expectLater(
      picker.pick(
        isCurrent: () => true,
        onCancel: () {},
        use: used.wrap((_) async {}),
      ),
      throwsA(isA<TimeoutException>()),
    );
    used.expectSettled(calls: 0);
    expect(logs.join(), contains('ui.hermes_chat_action.timed_out'));
    expect(logs.join(), contains('errorCode=timeout'));
    expect(logs.join(), isNot(contains('ui.hermes_chat_action.failed')));
    expect(logs.join(), isNot(contains('private picker detail')));
  });

  test('Linux exports by save without claiming file sharing', () {
    expect(picker.canShare, isFalse);
    expect(picker.canSave, isTrue);
    expect(picker.canExport, isTrue);
  });

  test(
    'picker reports selection counts before passing typed lock contention through',
    () async {
      final original = await select('pdf');
      final lockFile = await AppDirectories.getHermesMediaLockFile(
        identity: identity,
      );
      await lockFile.parent.create(recursive: true);
      final owner = (await OwnedFileLock.tryAcquire(lockFile))!;
      addTearDown(owner.close);
      final reports = <HermesMediaPickReport>[];
      final used = _UseRecorder();
      await expectLater(
        picker.pick(
          isCurrent: () => true,
          onCancel: () {},
          use: used.wrap((_) async => fail('Contended lock admitted a draft')),
          onReport: reports.add,
        ),
        throwsA(isA<OwnedFileLockBusy>()),
      );
      used.expectSettled(calls: 0);
      expect(reports, hasLength(1));
      expect(reports.single.accepted, 0);
      expect(reports.single.rejected, 0);
      expect(await original.exists(), isTrue);
    },
  );

  for (final pair in {
    'png': HermesMediaKind.image,
    'mp4': HermesMediaKind.video,
    'pdf': HermesMediaKind.document,
    'wav': HermesMediaKind.audio,
  }.entries) {
    test(
      'picked ${pair.key} keeps type and verified encrypted draft ownership',
      () async {
        final original = await select(pair.key);
        final used = _UseRecorder();
        await picker.pick(
          isCurrent: () => true,
          onCancel: () {},
          use: used.wrap((asset) async {
            expect(asset.kind, pair.value);
            expect(asset.state, HermesMediaAssetState.ready);
            final read = await vault.openVerifiedRead(asset.version);
            try {
              expect(await read.plaintext.expand((bytes) => bytes).toList(), [
                1,
                2,
                3,
              ]);
            } finally {
              await read.close();
            }
            await vault.collectUnused();
            expect(
              await db.select(db.hermesMediaAssets).get(),
              hasLength(1),
              reason: 'Draft still pins the asset',
            );
            expect(await db.select(db.attachments).get(), isEmpty);
            expect(await db.select(db.hermesMessageMedia).get(), isEmpty);
          }),
        );
        used.expectSettled(calls: 1);
        expect(interactions.calls, 1);
        expect(await original.exists(), isTrue);
        expect(await db.select(db.hermesMediaAssets).get(), isEmpty);
      },
    );
  }
  test(
    'cancel creates no asset; over 25 MiB rejects before encrypted staging',
    () async {
      final reports = <HermesMediaPickReport>[];
      final used = _UseRecorder();
      await picker.pick(
        isCurrent: () => true,
        onCancel: () {},
        use: used.wrap((_) async => fail('Cancelled selection')),
        onReport: reports.add,
      );
      used.expectSettled(calls: 0);
      expect(reports.single.accepted, 0);
      expect(reports.single.rejected, 0);
      await select('pdf', size: hermesMediaMaximumBytes + 1);
      // A refused file is reported, never thrown: the rest of a batch must
      // survive one bad selection.
      await picker.pick(
        isCurrent: () => true,
        onCancel: () {},
        use: used.wrap((_) async => fail('Oversize import')),
        onReport: reports.add,
      );
      used.expectSettled(calls: 0);
      expect(reports.last.accepted, 0);
      expect(reports.last.rejected, 1);
      expect(await db.select(db.hermesMediaAssets).get(), isEmpty);
    },
  );

  test(
    'busy after an accepted file reports before its live draft is released',
    () async {
      final selection = <PickedAttachment>[];
      for (final name in ['first.txt', 'second.txt']) {
        final file = File('${root.path}/$name');
        await file.writeAsBytes([1, 2, 3]);
        selection.add(
          PickedAttachment(
            path: file.path,
            name: name,
            size: 3,
            mimeType: 'text/plain',
            type: AttachmentType.document,
          ),
        );
      }
      final batched = HermesMediaPicker(
        files: _ReturnedFiles(selection),
        vault: _BusyAfterAccepted(vault),
        platformInteractions: interactions,
      );
      final hold = Completer<void>();
      final reports = <HermesMediaPickReport>[];
      final reported = Completer<void>();
      final used = _UseRecorder();
      final work = batched.pick(
        isCurrent: () => true,
        onCancel: () {},
        use: used.wrap((_) => hold.future),
        onReport: (report) {
          reports.add(report);
          reported.complete();
        },
      );
      final outcome = expectLater(work, throwsA(isA<OwnedFileLockBusy>()));
      await reported.future;
      try {
        expect(hold.isCompleted, isFalse);
        expect(reports, hasLength(1));
        expect(reports.single.accepted, 1);
        expect(reports.single.rejected, 0);
      } finally {
        hold.complete();
        await outcome;
      }
      used.expectSettled(calls: 1);
      expect(await db.select(db.hermesMediaAssets).get(), isEmpty);
    },
  );

  test('a batch keeps pick order and counts only the refused file', () async {
    final selection = <PickedAttachment>[];
    for (final name in ['first.txt', 'second.png', 'third.pdf']) {
      final file = File('${root.path}/$name');
      await file.writeAsBytes([1, 2, 3]);
      selection.add(
        PickedAttachment(
          path: file.path,
          name: name,
          size: 3,
          mimeType: name.endsWith('.png')
              ? 'image/png'
              : name.endsWith('.pdf')
              ? 'application/pdf'
              : 'text/plain',
          type: AttachmentType.document,
        ),
      );
    }
    final oversize = File('${root.path}/huge.pdf');
    final writer = await oversize.open(mode: FileMode.write);
    await writer.truncate(hermesMediaMaximumBytes + 1);
    await writer.close();
    selection.insert(
      2,
      PickedAttachment(
        path: oversize.path,
        name: 'huge.pdf',
        size: hermesMediaMaximumBytes + 1,
        mimeType: 'application/pdf',
        type: AttachmentType.document,
      ),
    );
    final batched = HermesMediaPicker(
      files: _ReturnedFiles(selection),
      vault: vault,
      platformInteractions: interactions,
    );
    final staged = <HermesStoredMedia>[];
    final holds = <Completer<void>>[];
    final reported = Completer<HermesMediaPickReport>();
    final used = _UseRecorder();
    final work = batched.pick(
      isCurrent: () => true,
      onCancel: () {},
      use: used.wrap((asset) async {
        staged.add(asset);
        final hold = Completer<void>();
        holds.add(hold);
        await hold.future;
      }),
      onReport: reported.complete,
    );
    final report = await reported.future;
    expect(
      staged.map((asset) => asset.displayName),
      ['first.txt', 'second.png', 'third.pdf'],
      reason: 'drafts must arrive in pick order',
    );
    expect(report.accepted, 3);
    expect(report.rejected, 1, reason: 'only the oversize file is refused');
    expect(
      await db.select(db.hermesMediaAssets).get(),
      hasLength(3),
      reason: 'every live draft pins its own asset',
    );
    for (final hold in holds) {
      hold.complete();
    }
    await work;
    used.expectSettled(calls: 3);
    expect(await db.select(db.hermesMediaAssets).get(), isEmpty);
  });
  test(
    'Android removes only its returned cache copy before exposing a draft',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final source = await select('wav');
      final cache = Directory('${root.path}/cache/file_picker/1789310000000');
      await cache.create(recursive: true);
      final copy = await source.copy('${cache.path}/synthetic.wav');
      final unrelated = await source.copy('${cache.path}/unrelated.wav');
      native.result = FilePickerResult([
        PlatformFile(path: copy.path, name: 'synthetic.wav', size: 3),
      ]);
      final used = _UseRecorder();
      await picker.pick(
        isCurrent: () => true,
        onCancel: () {},
        use: used.wrap((asset) async {
          expect(await copy.exists(), isFalse);
          expect(await source.exists(), isTrue);
          expect(await unrelated.exists(), isTrue);
          final read = await vault.openVerifiedRead(asset.version);
          try {
            expect(await read.plaintext.expand((bytes) => bytes).toList(), [
              1,
              2,
              3,
            ]);
          } finally {
            await read.close();
          }
          // A new owner may reuse the old pathname after its copy is gone.
          await copy.writeAsBytes([9]);
        }),
      );
      used.expectSettled(calls: 1);
      expect(await copy.readAsBytes(), [9]);
    },
  );
  for (final stale in [false, true]) {
    test(
      'Android joins picker resume before checking draft owner ($stale)',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        final source = await select('txt');
        final cache = Directory('${root.path}/cache/file_picker/1789310000002');
        await cache.create(recursive: true);
        final copy = await source.copy('${cache.path}/synthetic.txt');
        final resumedPicker = HermesMediaPicker(
          files: _ReturnedFiles([
            PickedAttachment(
              path: copy.path,
              name: 'synthetic.txt',
              size: 3,
              mimeType: 'text/plain',
              type: AttachmentType.document,
            ),
          ]),
          vault: vault,
          platformInteractions: interactions,
        );
        binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        var ownsAccountAndRoute = true;
        var currentChecks = 0;
        var drafts = 0;
        final used = _UseRecorder();
        final work = resumedPicker.pick(
          isCurrent: () {
            currentChecks++;
            return ownsAccountAndRoute &&
                binding.lifecycleState == AppLifecycleState.resumed;
          },
          onCancel: () {},
          use: used.wrap((asset) async {
            drafts++;
            expect(await copy.exists(), isFalse);
            final read = await vault.openVerifiedRead(asset.version);
            try {
              expect(await read.plaintext.expand((bytes) => bytes).toList(), [
                1,
                2,
                3,
              ]);
            } finally {
              await read.close();
            }
          }),
        );
        try {
          await pumpEventQueue();
          expect(
            currentChecks,
            0,
            reason: 'A native result can precede resume',
          );
          expect(drafts, 0);
          expect(await copy.exists(), isTrue);
          ownsAccountAndRoute = !stale;
        } finally {
          binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
          await work;
        }
        used.expectSettled(calls: stale ? 0 : 1);
        expect(drafts, stale ? 0 : 1);
        expect(currentChecks, greaterThan(0));
        expect(await copy.exists(), isFalse);
        expect(await source.exists(), isTrue);
        expect(await db.select(db.hermesMediaAssets).get(), isEmpty);
      },
    );
  }
  test(
    'Android picker resume timeout releases copy and cannot revive a draft',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final cache = Directory('${root.path}/cache/file_picker/1789310000003');
      await cache.create(recursive: true);
      final copy = await File(
        '${cache.path}/synthetic.txt',
      ).writeAsBytes([1, 2, 3]);
      final resumedPicker = HermesMediaPicker(
        files: _ReturnedFiles([
          PickedAttachment(
            path: copy.path,
            name: 'synthetic.txt',
            size: 3,
            mimeType: 'text/plain',
            type: AttachmentType.document,
          ),
        ]),
        vault: vault,
        platformInteractions: interactions,
      );
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      var drafts = 0;
      final used = _UseRecorder();
      try {
        await expectLater(
          resumedPicker.pick(
            isCurrent: () =>
                binding.lifecycleState == AppLifecycleState.resumed,
            onCancel: () {},
            use: used.wrap((_) async {
              drafts++;
            }),
          ),
          throwsA(isA<TimeoutException>()),
        );
        expect(await copy.exists(), isFalse);
      } finally {
        binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      }
      await pumpEventQueue();
      used.expectSettled(calls: 0);
      expect(drafts, 0);
      expect(await db.select(db.hermesMediaAssets).get(), isEmpty);
    },
  );
  for (final stale in [false, true]) {
    test(
      'Android cleans a returned cache copy on rejected or stale import ($stale)',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        final cache = Directory('${root.path}/cache/file_picker/1789310000001');
        await cache.create(recursive: true);
        final copy = File('${cache.path}/synthetic.pdf');
        final writer = await copy.open(mode: FileMode.write);
        await writer.truncate(hermesMediaMaximumBytes + 1);
        await writer.close();
        native.result = FilePickerResult([
          PlatformFile(
            path: copy.path,
            name: 'synthetic.pdf',
            size: hermesMediaMaximumBytes + 1,
          ),
        ]);
        var rejected = 0;
        final used = _UseRecorder();
        await picker.pick(
          isCurrent: () => !stale,
          onCancel: () {},
          use: used.wrap(
            (_) async => fail('Rejected selection must not expose a draft'),
          ),
          onReport: (report) => rejected = report.rejected,
        );
        used.expectSettled(calls: 0);
        expect(rejected, stale ? 0 : 1);
        expect(await copy.exists(), isFalse);
        expect(await db.select(db.hermesMediaAssets).get(), isEmpty);
      },
    );
  }
  test(
    'Android preserves direct originals and refuses cache symlink cleanup',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final original = await select('wav');
      final used = _UseRecorder();
      await picker.pick(
        isCurrent: () => false,
        onCancel: () {},
        use: used.wrap((_) async => fail('Stale')),
      );
      used.expectSettled(calls: 0);
      expect(await original.exists(), isTrue);
      final cache = Directory('${root.path}/cache/file_picker');
      await cache.create(recursive: true);
      final link = Link('${cache.path}/1789310000002');
      await link.create(root.path);
      native.result = FilePickerResult([
        PlatformFile(
          path: '${link.path}/synthetic.wav',
          name: 'synthetic.wav',
          size: 3,
        ),
      ]);
      await picker.pick(
        isCurrent: () => false,
        onCancel: () {},
        use: used.wrap((_) async => fail('Stale')),
      );
      used.expectSettled(calls: 0);
      expect(await original.exists(), isTrue);
      expect(await link.exists(), isTrue);
    },
  );
  test(
    'iOS save verifies output, while cancellation and opaque URI stay unconfirmed',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      await select('pdf');
      final used = _UseRecorder();
      await picker.pick(
        isCurrent: () => true,
        onCancel: () {},
        use: used.wrap((asset) async {
          expect(
            await picker.export(
              asset: asset,
              mode: HermesMediaExportMode.save,
              isCurrent: () => true,
            ),
            HermesMediaExportResult.cancelled,
          );
          native.destination = 'content://synthetic/file';
          expect(
            await picker.export(
              asset: asset,
              mode: HermesMediaExportMode.save,
              isCurrent: () => true,
            ),
            HermesMediaExportResult.unconfirmed,
          );
          native.destination = '${root.path}/export.pdf';
          expect(
            await picker.export(
              asset: asset,
              mode: HermesMediaExportMode.save,
              isCurrent: () => true,
            ),
            HermesMediaExportResult.saved,
          );
          expect(await File(native.destination!).readAsBytes(), [1, 2, 3]);
        }),
      );
      used.expectSettled(calls: 1);
    },
  );
  test(
    'Android exports stay closed before any plaintext or native picker work',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      expect(picker.canExport, isFalse);
      const asset = HermesStoredMedia(
        version: HermesMediaAssetVersion(
          '11111111-1111-4111-8111-111111111111',
          1,
        ),
        direction: HermesMessageDirection.inbound,
        kind: HermesMediaKind.document,
        mimeType: 'text/plain',
        displayName: 'Synthetic.txt',
        state: HermesMediaAssetState.ready,
        size: 3,
        sha256: null,
        ciphertextSize: null,
        ciphertextSha256: null,
      );
      for (final mode in [
        HermesMediaExportMode.save,
        HermesMediaExportMode.share,
      ]) {
        await expectLater(
          picker.export(asset: asset, mode: mode, isCurrent: () => true),
          throwsA(isA<HermesMediaUnavailableException>()),
        );
      }
      // An absent capability is not a failure: the caller is told there is no
      // handler so it can offer the ordinary menu instead.
      expect(
        await picker.export(
          asset: asset,
          mode: HermesMediaExportMode.view,
          isCurrent: () => true,
        ),
        HermesMediaExportResult.noHandler,
      );
      // Off Android there is no read-only hand-off at all, and still no throw.
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      expect(
        await picker.export(
          asset: asset,
          mode: HermesMediaExportMode.view,
          isCurrent: () => true,
        ),
        HermesMediaExportResult.noHandler,
      );
      expect(interactions.calls, 0);
      expect(await root.list().toList(), isEmpty);
    },
  );
}
