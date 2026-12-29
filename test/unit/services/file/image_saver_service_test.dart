// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/file/download_destination_service.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:unboundchat/services/file/image_saver_service.dart';
import '../../../helpers/service_failure_logs.dart';

final class _SavePaths extends PathProviderPlatform {
  _SavePaths({required this.documents, this.downloads});

  final String documents;
  final String? downloads;

  @override
  Future<String?> getDownloadsPath() async => downloads;

  @override
  Future<String?> getApplicationDocumentsPath() async => documents;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
  });
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  for (final hasDownloads in [true, false]) {
    test(
      'desktop saves into one app folder (Downloads: $hasDownloads)',
      () async {
        final root = await Directory('build').createTemp('save-path-');
        final previous = PathProviderPlatform.instance;
        addTearDown(() async {
          PathProviderPlatform.instance = previous;
          await root.delete(recursive: true);
        });
        final downloads = p.join(root.path, 'Downloads');
        final documents = p.join(root.path, 'Documents');
        PathProviderPlatform.instance = _SavePaths(
          downloads: hasDownloads ? downloads : null,
          documents: documents,
        );
        final oldFile = File(
          p.join(downloads, 'UnboundChat', 'UnboundChat', 'old.txt'),
        );
        await oldFile.parent.create(recursive: true);
        await oldFile.writeAsString('keep this saved file');
        final source = File(p.join(root.path, 'source.txt'));
        await source.writeAsString('new file');
        final service = FileSaverService(useGallery: false);

        if (!hasDownloads) {
          await expectLater(
            service.saveFile(source.path, customName: 'saved.txt'),
            throwsA(isA<DownloadDestinationException>()),
          );
          expect(await Directory(documents).exists(), false);
          return;
        }
        final saved = await service.saveFile(
          source.path,
          customName: 'saved.txt',
        );

        expect(
          saved,
          p.join(
            hasDownloads ? downloads : documents,
            'UnboundChat',
            'saved.txt',
          ),
        );
        expect(await File(saved).readAsString(), 'new file');
        expect(await oldFile.readAsString(), 'keep this saved file');
        if (hasDownloads) {
          expect(await service.getSaveLocationName(), 'Downloads/UnboundChat');
        }
      },
    );
  }

  test(
    'gallery-byte staging failure is classified before gallery dispatch',
    () async {
      var galleryCalls = 0;
      final service = FileSaverService(
        useGallery: true,
        galleryHasAccess: () async => true,
        cacheDirectory: () async =>
            throw const FileSystemException('cache unavailable'),
        galleryPutImage: (_) async {
          galleryCalls++;
        },
      );

      await expectLater(
        service.saveImageBytes(
          Uint8List.fromList(const [1, 2, 3]),
          fileName: 'image.png',
        ),
        throwsA(
          isA<FileSaveException>().having(
            (error) => error.type,
            'type',
            FileSaveFailureType.stagingOutcomeUnknown,
          ),
        ),
      );
      expect(galleryCalls, 0);
    },
  );

  test(
    'gallery failure after staging has an unknown gallery outcome',
    () async {
      final tempDirectory = await Directory(
        'build',
      ).createTemp('unboundchat_image_saver_test_');
      addTearDown(() async {
        if (await tempDirectory.exists()) {
          await tempDirectory.delete(recursive: true);
        }
      });
      var galleryCalls = 0;
      final service = FileSaverService(
        useGallery: true,
        galleryHasAccess: () async => true,
        cacheDirectory: () async => tempDirectory,
        galleryPutImage: (_) async {
          galleryCalls++;
          throw const FileSystemException('gallery write interrupted');
        },
      );

      await expectLater(
        service.saveImageBytes(
          Uint8List.fromList(const [1, 2, 3]),
          fileName: 'image.png',
        ),
        throwsA(
          isA<FileSaveException>().having(
            (error) => error.type,
            'type',
            FileSaveFailureType.galleryOutcomeUnknown,
          ),
        ),
      );
      expect(galleryCalls, 1);
      expect(await tempDirectory.list().toList(), isEmpty);
    },
  );
  test(
    'failed staging clears its owned directory before gallery dispatch',
    () async {
      final root = await Directory(
        'build',
      ).createTemp('gallery-stage-failure-');
      addTearDown(() => root.delete(recursive: true));
      final service = FileSaverService(
        useGallery: true,
        galleryHasAccess: () async => true,
        cacheDirectory: () async => root,
        galleryPutImage: (_) async =>
            fail('staging must fail before native work'),
      );
      await expectLater(
        service.saveImageBytes(Uint8List(3), fileName: '.'),
        throwsA(
          isA<FileSaveException>().having(
            (e) => e.type,
            'type',
            FileSaveFailureType.stagingOutcomeUnknown,
          ),
        ),
      );
      expect(await root.list().toList(), isEmpty);
    },
  );

  test(
    'gallery cleanup failure is logged without replacing native failure',
    () async {
      final logs = captureServiceFailureLogs();
      final root = await Directory(
        'build',
      ).createTemp('gallery-cleanup-failure-');
      addTearDown(() => root.delete(recursive: true));
      final service = FileSaverService(
        useGallery: true,
        galleryHasAccess: () async => true,
        cacheDirectory: () async => root,
        galleryPutImage: (path) async {
          final directory = File(path).parent;
          await directory.rename('${directory.path}-moved');
          throw StateError('native failure');
        },
      );
      await expectLater(
        service.saveImageBytes(Uint8List(3), fileName: 'image.png'),
        throwsA(
          isA<FileSaveException>().having(
            (e) => e.type,
            'type',
            FileSaveFailureType.galleryOutcomeUnknown,
          ),
        ),
      );
      expect(logs.join(), contains('storage.image_gallery_cleanup.degraded'));
      expect(
        logs.join(),
        contains('errorCode=file_save_staging_outcome_unknown'),
      );
    },
  );

  test('gallery permission denial does not send image bytes', () async {
    var dispatched = false;
    final service = FileSaverService(
      useGallery: true,
      galleryHasAccess: () async => false,
      galleryRequestAccess: () async => false,
      galleryPutImage: (_) async => dispatched = true,
    );
    await expectLater(
      service.saveImageBytes(
        Uint8List.fromList([1, 2, 3]),
        fileName: 'test.png',
      ),
      throwsA(
        isA<FileSaveException>().having(
          (error) => error.type,
          'type',
          FileSaveFailureType.permissionDenied,
        ),
      ),
    );
    expect(dispatched, isFalse);
  });

  test(
    'granted gallery permission saves the bytes and clears staging',
    () async {
      final root = await Directory('build').createTemp('gallery-permission-');
      addTearDown(() => root.delete(recursive: true));
      var requested = false;
      Uint8List? delivered;
      String? stagedPath;
      final service = FileSaverService(
        useGallery: true,
        galleryHasAccess: () async => false,
        galleryRequestAccess: () async {
          requested = true;
          return true;
        },
        cacheDirectory: () async => root,
        galleryPutImage: (path) async {
          stagedPath = path;
          delivered = await File(path).readAsBytes();
        },
      );
      final bytes = Uint8List.fromList([1, 2, 3]);
      expect(
        await service.saveImageBytes(bytes, fileName: 'test.png'),
        'Gallery/UnboundChat',
      );
      expect(requested, isTrue);
      expect(delivered, bytes);
      expect(await File(stagedPath!).exists(), isFalse);
    },
  );
  test('concurrent gallery saves keep each same-named image intact', () async {
    final root = await Directory('build').createTemp('gallery-concurrent-');
    addTearDown(() => root.delete(recursive: true));
    final firstReady = Completer<void>();
    final bothReady = Completer<void>();
    final release = Completer<void>();
    final bothRead = Completer<void>();
    final received = <List<int>>[];
    var calls = 0;
    final service = FileSaverService(
      useGallery: true,
      galleryHasAccess: () async => true,
      cacheDirectory: () async => root,
      galleryPutImage: (path) async {
        calls++;
        if (calls == 1) firstReady.complete();
        if (calls == 2) bothReady.complete();
        await release.future;
        received.add(await File(path).readAsBytes());
        if (received.length == 2) bothRead.complete();
        await bothRead.future;
      },
    );
    final first = service.saveImageBytes(
      Uint8List.fromList([1, 2, 3]),
      fileName: 'same.png',
    );
    await firstReady.future;
    final second = service.saveImageBytes(
      Uint8List.fromList([4, 5, 6]),
      fileName: 'same.png',
    );
    await bothReady.future;
    release.complete();
    await Future.wait([first, second]);
    expect(
      received,
      unorderedEquals([
        [1, 2, 3],
        [4, 5, 6],
      ]),
    );
    expect(await root.list().toList(), isEmpty);
  });
}
