// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:unboundchat/services/file/download_destination_service.dart';
import 'package:unboundchat/services/file/download_location.dart';

import '../../../helpers/service_failure_logs.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  setUp(() async {
    root = await Directory('build').createTemp('download-destination-');
  });
  tearDown(() => root.delete(recursive: true));

  DownloadDestinationService service({
    DownloadLocation location = const DownloadLocation(),
    TargetPlatform platform = TargetPlatform.linux,
    Future<String?> Function(String, Uint8List?)? dialog,
    Future<void> Function(File, Uint8List)? write,
  }) => DownloadDestinationService(
    platform: platform,
    location: () async => location,
    downloadsDirectory: () async => root,
    saveDialog: dialog ?? (_, _) async => throw StateError('unexpected dialog'),
    writeBytes: write,
  );

  test('default creates UnboundChat and keeps an empty file', () async {
    final output = await service().saveBytes(Uint8List(0), name: 'empty.txt');
    expect(output, p.join(root.path, 'UnboundChat', 'empty.txt'));
    expect(await File(output!).length(), 0);
  });

  test(
    'custom destination is used without a dialog or app subfolder',
    () async {
      final output = await service(
        location: DownloadLocation(customPath: root.path),
      ).saveBytes(Uint8List.fromList([5]), name: 'original.pdf');
      expect(output, p.join(root.path, 'original.pdf'));
    },
  );

  for (final configured in [false, true]) {
    test(
      'context Save prompts only without configured authority: $configured',
      () async {
        final source = File(p.join(root.path, 'source'));
        await source.writeAsString('attachment');
        var dialogs = 0;
        final destination = p.join(root.path, 'selected.txt');
        final output = await service(
          location: configured
              ? DownloadLocation(customPath: root.path)
              : const DownloadLocation(),
          dialog: (name, bytes) async {
            dialogs++;
            expect(name, 'attachment.txt');
            expect(bytes, isNull);
            return destination;
          },
        ).saveFile(source, name: 'attachment.txt', promptIfUnconfigured: true);
        expect(dialogs, configured ? 0 : 1);
        expect(await File(output!).readAsString(), 'attachment');
      },
    );
  }

  test('cancel in ask mode performs no write', () async {
    final logs = captureServiceFailureLogs();
    var writes = 0;
    final output = await service(
      location: const DownloadLocation(askEveryTime: true),
      dialog: (_, bytes) async {
        expect(bytes, isNull);
        return null;
      },
      write: (_, _) async => writes++,
    ).saveBytes(Uint8List(0), name: 'empty.txt');
    expect(output, isNull);
    expect(writes, 0);
    expect(await root.list().toList(), isEmpty);
    expect(logs.join(), contains('storage.download.cancelled'));
  });

  test('retired owner cannot write after an open save dialog', () async {
    final logs = captureServiceFailureLogs();
    final selected = Completer<String?>();
    var current = true;
    final source = File(p.join(root.path, 'source.txt'));
    await source.writeAsString('source');
    final saver = DownloadDestinationService(
      platform: TargetPlatform.linux,
      location: () async => const DownloadLocation(askEveryTime: true),
      saveDialog: (_, _) => selected.future,
    );
    final saving = saver.saveFile(source, isCurrent: () => current);
    await Future<void>.delayed(Duration.zero);
    current = false;
    selected.complete(p.join(root.path, 'destination.txt'));
    expect(await saving, isNull);
    expect(await File(p.join(root.path, 'destination.txt')).exists(), false);
    expect(logs.join(), contains('storage.download.cancelled'));
  });

  test('desktop save dialog explicitly writes even zero bytes', () async {
    final output = p.join(root.path, 'selected.txt');
    await service(
      location: const DownloadLocation(askEveryTime: true),
      dialog: (_, bytes) async {
        expect(bytes, isNull);
        return output;
      },
    ).saveBytes(Uint8List(0), name: 'empty.txt');
    expect(await File(output).length(), 0);
  });

  for (final existing in [false, true]) {
    test(
      'interrupted desktop dialog save preserves final file: $existing',
      () async {
        final logs = captureServiceFailureLogs();
        final target = File(p.join(root.path, 'selected-private-sentinel.txt'));
        if (existing) await target.writeAsString('original');
        await expectLater(
          service(
            location: const DownloadLocation(askEveryTime: true),
            dialog: (_, _) async => target.path,
            write: (file, bytes) async {
              await file.writeAsString('partial');
              throw const FileSystemException('private-sentinel');
            },
          ).saveBytes(Uint8List(10)),
          throwsA(
            isA<DownloadDestinationException>().having(
              (error) => error.unknown,
              'unknown',
              true,
            ),
          ),
        );
        expect(await target.exists(), existing);
        if (existing) expect(await target.readAsString(), 'original');
        expect(await root.list().length, existing ? 1 : 0);
        expect(logs.join(), contains('storage.download.degraded'));
        expect(logs.join(), contains('file_save_destination_outcome_unknown'));
        expect(logs.join(), isNot(contains('private-sentinel')));
      },
    );
  }

  test('desktop dialog publishes completed bytes atomically', () async {
    final logs = captureServiceFailureLogs();
    final target = File(p.join(root.path, 'selected.txt'));
    await target.writeAsString('original');
    final output = await service(
      location: const DownloadLocation(askEveryTime: true),
      dialog: (_, _) async => target.path,
      write: (file, bytes) async {
        expect(file.path, isNot(target.path));
        expect(file.parent.path, target.parent.path);
        await file.writeAsString('partial');
        expect(await target.readAsString(), 'original');
        await file.writeAsBytes(bytes, flush: true);
      },
    ).saveBytes(Uint8List.fromList([1, 2, 3]));
    expect(output, target.path);
    expect(await target.readAsBytes(), [1, 2, 3]);
    expect(await root.list().length, 1);
    expect(logs.join(), contains('storage.download.ok'));
  });

  test(
    'failed desktop publication cleans its stage and logs uncertainty',
    () async {
      final logs = captureServiceFailureLogs();
      final target = await Directory(p.join(root.path, 'selected')).create();
      final keep = File(p.join(target.path, 'keep'));
      await keep.writeAsString('original');
      await expectLater(
        service(
          location: const DownloadLocation(askEveryTime: true),
          dialog: (_, _) async => target.path,
        ).saveBytes(Uint8List.fromList([1])),
        throwsA(
          isA<DownloadDestinationException>().having(
            (error) => error.unknown,
            'unknown',
            true,
          ),
        ),
      );
      expect(await keep.readAsString(), 'original');
      expect(await root.list().length, 1);
      expect(logs.join(), contains('storage.download.degraded'));
      expect(logs.join(), contains('file_save_destination_outcome_unknown'));
    },
  );

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    test('$platform non-image bytes go to the system dialog', () async {
      final bytes = Uint8List.fromList([1, 2, 3]);
      var writes = 0;
      final output = await service(
        location: DownloadLocation(customPath: root.path),
        platform: platform,
        dialog: (name, delivered) async {
          expect(name, 'diagram.svg');
          expect(delivered, bytes);
          return 'content:opaque-receipt';
        },
        write: (_, _) async => writes++,
      ).saveBytes(bytes, name: 'diagram.svg');
      expect(output, 'content:opaque-receipt');
      expect(writes, 0);
      expect(await root.list().toList(), isEmpty);
    });
  }

  test('macOS ignores persisted custom authority', () async {
    final output = await service(
      location: const DownloadLocation(customPath: '/private-sentinel'),
      platform: TargetPlatform.macOS,
    ).saveBytes(Uint8List(0), name: 'empty');
    expect(output, p.join(root.path, 'UnboundChat', 'empty'));
  });

  test(
    'missing custom folder fails without recreating or falling back',
    () async {
      final logs = captureServiceFailureLogs();
      final missing = p.join(root.path, 'missing-private-sentinel');
      await expectLater(
        service(
          location: DownloadLocation(customPath: missing),
        ).saveBytes(Uint8List(0), name: 'name-private-sentinel'),
        throwsA(
          isA<DownloadDestinationException>().having(
            (error) => error.unknown,
            'unknown',
            false,
          ),
        ),
      );
      expect(await root.list().toList(), isEmpty);
      expect(logs.join(), contains('storage.download.failed'));
      expect(logs.join(), contains('errorCode=download_location_unavailable'));
      expect(logs.join(), isNot(contains('private-sentinel')));
    },
  );

  test(
    'partial disk-full writes retire only owned files and remain unknown',
    () async {
      final logs = captureServiceFailureLogs();
      final existing = File(p.join(root.path, 'same.txt'));
      await existing.writeAsString('keep');
      await expectLater(
        service(
          location: DownloadLocation(customPath: root.path),
          write: (file, bytes) async {
            await file.writeAsString('partial');
            throw const FileSystemException('disk full', '', OSError('', 28));
          },
        ).saveBytes(Uint8List(10), name: 'same.txt'),
        throwsA(
          isA<DownloadDestinationException>().having(
            (e) => e.unknown,
            'unknown',
            true,
          ),
        ),
      );
      expect(await existing.readAsString(), 'keep');
      expect((await root.list().toList()).map((f) => p.basename(f.path)), [
        'same.txt',
      ]);
      expect(logs.join(), contains('storage.download.degraded'));
      expect(logs.join(), contains('file_save_destination_outcome_unknown'));
    },
  );

  test(
    'partial cleanup failure logs degradation and preserves unknown outcome',
    () async {
      final logs = captureServiceFailureLogs();
      await expectLater(
        service(
          location: DownloadLocation(customPath: root.path),
          write: (file, bytes) async {
            await file.delete();
            await Directory(file.path).create();
            throw StateError('write interrupted');
          },
        ).saveBytes(Uint8List(3), name: 'partial'),
        throwsA(
          isA<DownloadDestinationException>().having(
            (e) => e.unknown,
            'unknown',
            true,
          ),
        ),
      );
      expect(logs.join(), contains('storage.download.degraded'));
      expect(logs.join(), contains('phase=cleanup'));
      expect(logs.join(), contains('file_save_destination_outcome_unknown'));
    },
  );

  for (final code in [13, 28, 30, 112]) {
    test('dispatched write $code remains unknown without a fallback', () async {
      final logs = captureServiceFailureLogs();
      await expectLater(
        service(
          location: DownloadLocation(customPath: root.path),
          write: (_, _) async => throw FileSystemException(
            'private-sentinel',
            'private-sentinel',
            OSError('private-sentinel', code),
          ),
        ).saveBytes(Uint8List(0), name: 'private-sentinel.txt'),
        throwsA(
          isA<DownloadDestinationException>().having(
            (error) => error.unknown,
            'unknown',
            true,
          ),
        ),
      );
      expect(logs.join(), contains('storage.download.degraded'));
      expect(
        logs.join(),
        contains('errorCode=file_save_destination_outcome_unknown'),
      );
      expect(logs.join(), isNot(contains('private-sentinel')));
      expect(await Directory(p.join(root.path, 'UnboundChat')).exists(), false);
    });
  }

  for (final error in [
    StateError('private-sentinel'),
    TimeoutException('private-sentinel'),
  ]) {
    test('interrupted write ${error.runtimeType} is unconfirmed', () async {
      final logs = captureServiceFailureLogs();
      await expectLater(
        service(
          write: (_, _) async => throw error,
        ).saveBytes(Uint8List(0), name: 'private-sentinel.txt'),
        throwsA(
          isA<DownloadDestinationException>().having(
            (error) => error.unknown,
            'unknown',
            true,
          ),
        ),
      );
      expect(
        logs.join(),
        contains(
          error is TimeoutException
              ? 'storage.download.timed_out'
              : 'storage.download.degraded',
        ),
      );
      expect(
        logs.join(),
        contains('errorCode=file_save_destination_outcome_unknown'),
      );
      expect(logs.join(), isNot(contains('private-sentinel')));
    });
  }

  test('filename sanitation keeps names and extensions without authority', () {
    for (final pair in {
      '../../report.pdf': 'report.pdf',
      r'C:\folder\report.pdf': 'report.pdf',
      'a\u0000\u0001b.txt': 'ab.txt',
      'CON.txt': '_CON.txt',
      r'CONIN$.txt': r'_CONIN$.txt',
      r'conout$': r'_conout$',
      r'CLOCK$': r'_CLOCK$',
      'lpt9.SVG': '_lpt9.SVG',
      'nul': '_nul',
      'image.png. ': 'image.png',
    }.entries) {
      expect(sanitizeDownloadName(pair.key), pair.value);
    }
    expect(sanitizeDownloadName(''), startsWith('unboundchat_'));
  });
}
