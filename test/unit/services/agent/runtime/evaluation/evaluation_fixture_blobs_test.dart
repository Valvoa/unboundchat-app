// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../../../../helpers/research_evaluation/evaluation_fixture_blobs.dart';
import '../../../../../helpers/research_evaluation/evaluation_task.dart';

void main() {
  late Directory directory;
  late File manifest;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('sealed-fixture-test-');
    manifest = File('${directory.path}/task.json');
    await Directory('${directory.path}/blobs').create();
  });
  tearDown(() => directory.delete(recursive: true));

  Future<Map<String, Object?>> seed(
    List<int> bytes, [
    String name = 'raw',
  ]) async {
    final digest = sha256.convert(bytes).toString();
    await File('${directory.path}/blobs/$digest').writeAsBytes(bytes);
    return {
      'path': '/chat/test/$name',
      'mime_type': 'application/octet-stream',
      'content_blob_sha256': digest,
      'sha256': digest,
    };
  }

  test(
    'expands exact binary bytes into ordinary seeds without mutation',
    () async {
      final bytes = [0, 255, 10, 42];
      final original = await seed(bytes);
      final task = <String, Object?>{
        'seed_files': [
          original,
          {...original, 'path': '/chat/test/bundled'},
        ],
      };
      final resolved = await resolveEvaluationFixtureBlobs(task, manifest);
      expect(original.containsKey('content_blob_sha256'), true);
      final rows = (resolved['seed_files'] as List).cast<Map>();
      for (final row in rows) {
        expect(base64Decode(row['content_base64'] as String), bytes);
        expect(row.containsKey('content_blob_sha256'), false);
      }
      expect(rows.first['path'], isNot(rows.last['path']));
    },
  );

  for (final invalid in [
    'digest',
    'mismatch',
    'inline',
    'base64',
    'alias',
    'host',
  ]) {
    test('rejects contradictory or unsafe $invalid reference', () async {
      final row = await seed([1, 2, 3]);
      switch (invalid) {
        case 'digest':
          row['content_blob_sha256'] = '../host';
        case 'mismatch':
          row['sha256'] = '0' * 64;
        case 'inline':
          row['content'] = 'x';
        case 'base64':
          row['content_base64'] = 'eA==';
        case 'alias':
          row['content_seed_path'] = '/chat/test/raw';
        case 'host':
          row['source_file'] = '/etc/passwd';
      }
      await expectLater(
        resolveEvaluationFixtureBlobs({
          'seed_files': [row],
        }, manifest),
        throwsFormatException,
      );
    });
  }

  test('rejects missing and changed blob bytes', () async {
    final row = await seed([1, 2, 3]);
    final file = File('${directory.path}/blobs/${row['sha256']}');
    await file.delete();
    await expectLater(
      resolveEvaluationFixtureBlobs({
        'seed_files': [row],
      }, manifest),
      throwsFormatException,
    );
    await file.writeAsBytes([4, 5, 6]);
    await expectLater(
      resolveEvaluationFixtureBlobs({
        'seed_files': [row],
      }, manifest),
      throwsFormatException,
    );
  });

  test('rejects symlink file and directory', () async {
    final row = await seed([1, 2, 3]);
    final path = '${directory.path}/blobs/${row['sha256']}';
    final target = await File(
      '${directory.path}/elsewhere',
    ).writeAsBytes([1, 2, 3]);
    await File(path).delete();
    await Link(path).create(target.path);
    await expectLater(
      resolveEvaluationFixtureBlobs({
        'seed_files': [row],
      }, manifest),
      throwsFormatException,
    );
    await Link(path).delete();
    final blobs = Directory('${directory.path}/blobs');
    await blobs.rename('${directory.path}/elsewhere-directory');
    await Link(blobs.path).create('${directory.path}/elsewhere-directory');
    await expectLater(
      resolveEvaluationFixtureBlobs({
        'seed_files': [row],
      }, manifest),
      throwsFormatException,
    );
  });

  test('rejects existing per-blob and seed-count bounds', () async {
    expect(fixtureBlobByteLimit, 8 * 1024 * 1024);
    expect(fixtureUniqueBlobByteLimit, 32 * 1024 * 1024);
    final row = await seed([1]);
    await expectLater(
      resolveEvaluationFixtureBlobs({
        'seed_files': List.filled(129, row),
      }, manifest),
      throwsFormatException,
    );
    final file = await File(
      '${directory.path}/blobs/${row['sha256']}',
    ).open(mode: FileMode.write);
    await file.truncate(fixtureBlobByteLimit + 1);
    await file.close();
    await expectLater(
      resolveEvaluationFixtureBlobs({
        'seed_files': [row],
      }, manifest),
      throwsFormatException,
    );
  });

  test('enforces 32MiB total unique bytes before fifth blob read', () async {
    final rows = <Map<String, Object?>>[];
    for (var index = 0; index < 5; index++) {
      rows.add(
        await seed(List.filled(fixtureBlobByteLimit, index), 'raw-$index'),
      );
    }
    await expectLater(
      resolveEvaluationFixtureBlobs({'seed_files': rows}, manifest),
      throwsFormatException,
    );
  });

  test(
    'actual task admission expands large seed without rewriting compact file',
    () async {
      final row = await seed(List.filled(fixtureBlobByteLimit, 42));
      final compact = utf8.encode(
        jsonEncode({
          'version': 1,
          'id': 'sealed-test',
          'question': 'Fixture admission only.',
          'seed_files': [row],
        }),
      );
      await manifest.writeAsBytes(compact);
      final task = await EvaluationTask.load(manifest);
      final normalized = task.maps('seed_files').single;
      expect(
        base64Decode(normalized['content_base64'] as String).length,
        fixtureBlobByteLimit,
      );
      expect(await manifest.readAsBytes(), compact);
      expect(normalized.containsKey('content_blob_sha256'), false);
      final file = await manifest.open(mode: FileMode.write);
      await file.truncate(4 * 1024 * 1024 + 1);
      await file.close();
      await expectLater(EvaluationTask.load(manifest), throwsFormatException);
    },
  );

  test(
    'canonical trusted anchor permits OS prefix links but not fixture links',
    () async {
      final row = await seed([1, 2, 3]);
      final alias = Link('${directory.path}/trusted-anchor');
      await alias.create(directory.path);
      final resolved = await resolveEvaluationFixtureBlobs({
        'seed_files': [row],
      }, File('${alias.path}/task.json'));
      expect(
        base64Decode(
          ((resolved['seed_files'] as List).single as Map)['content_base64']
              as String,
        ),
        [1, 2, 3],
      );
    },
  );

  test('ordinary seeds require no blob directory or file IO', () async {
    await Directory('${directory.path}/blobs').delete();
    final task = <String, Object?>{
      'seed_files': [
        {'path': '/chat/test/raw', 'content': 'ordinary'},
      ],
    };
    expect(await resolveEvaluationFixtureBlobs(task, manifest), task);
  });
}
