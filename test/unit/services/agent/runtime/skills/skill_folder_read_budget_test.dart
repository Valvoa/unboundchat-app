// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/runtime/skills/skill_package_io.dart';

// Understate the opened handle's initial length, as if it grew after preflight.
// The real reader still encounters all bytes in small native reads.
final class _UnderstatedFile implements File {
  _UnderstatedFile(this.file, this.evidence);
  final File file;
  final SendPort evidence;
  @override
  String get path => file.path;
  @override
  Future<String> resolveSymbolicLinks() => file.resolveSymbolicLinks();
  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async {
    evidence.send(('open', path, 0));
    return _UnderstatedHandle(await file.open(mode: mode), evidence, path);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

final class _UnderstatedHandle implements RandomAccessFile {
  _UnderstatedHandle(this.file, this.evidence, this.path);
  final RandomAccessFile file;
  final SendPort evidence;
  @override
  final String path;
  @override
  Future<int> length() async => 0;
  @override
  Future<Uint8List> read(int count) async {
    final bytes = await file.read(count);
    evidence.send(('read', path, bytes.length));
    return bytes;
  }

  @override
  Future<RandomAccessFile> close() async {
    await file.close();
    evidence.send(('close', path, 0));
    return this;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

void _readProbe(Object? message) {
  final (entry, request, root, evidence) =
      message as (void Function(Object?), Object?, String, SendPort);
  final delegates = <String, File>{
    root: File(root),
    '$root/references': File('$root/references'),
    '$root/SKILL.md': File('$root/SKILL.md'),
    for (var i = 0; i < 6; i++)
      '$root/references/$i.md': File('$root/references/$i.md'),
  };
  // Forward the real, stable no-link types. The SDK's default IOOverrides
  // fseGetType does not preserve native path admission in this override zone.
  final types = {
    for (final path in delegates.keys)
      path: FileSystemEntity.typeSync(path, followLinks: false),
  };
  IOOverrides.runZoned(
    () => entry(request),
    fseGetType: (path, followLinks) async => types[path]!,
    createFile: (path) => _UnderstatedFile(delegates[path]!, evidence),
  );
}

void main() {
  for (final cumulative in [false, true]) {
    test(
      'actual ${cumulative ? 'cumulative' : 'per-file'} reads stop at allowance plus one byte and close handles',
      () async {
        final folder = await Directory.systemTemp.createTemp(
          'skill-read-probe-',
        );
        final root = await folder.resolveSymbolicLinks();
        addTearDown(() => folder.delete(recursive: true));
        await File(
          '$root/SKILL.md',
        ).writeAsString('---\nname: demo\ndescription: Demo\n---\nSteps.');
        await Directory('$root/references').create();
        for (var i = 0; i < (cumulative ? 6 : 1); i++) {
          await File(
            '$root/references/$i.md',
          ).writeAsString('a' * (cumulative ? 1048576 : 1048577));
        }
        final evidence = ReceivePort();
        final events = <(String, String, int)>[];
        final subscription = evidence.listen(
          (dynamic event) => events.add(event as (String, String, int)),
        );
        final io = SkillPackageIo(
          workerSpawner: (entry, request, errors, exits) =>
              Isolate.spawn<Object?>(
                _readProbe,
                (entry, request, root, evidence.sendPort),
                paused: true,
                onError: errors,
                onExit: exits,
              ),
        );
        try {
          await expectLater(
            io.importFolder(Directory(root)),
            throwsFormatException,
          );
          final read = events
              .where((event) => event.$1 == 'read')
              .fold<int>(0, (count, event) => count + event.$3);
          final maximum = cumulative
              ? SkillPackageIo.maxTotalTextBytes
              : 1048576 + await File('$root/SKILL.md').length();
          expect(read, lessThanOrEqualTo(maximum + 1));
          expect(
            events
                .where((event) => event.$1 == 'read')
                .map((event) => event.$3),
            everyElement(lessThanOrEqualTo(65536)),
          );
          expect(
            events.where((event) => event.$1 == 'open').length,
            events.where((event) => event.$1 == 'close').length,
          );
          if (cumulative) {
            expect(read, SkillPackageIo.maxTotalTextBytes + 1);
          } else {
            final oversizedReads = events
                .where(
                  (event) =>
                      event.$1 == 'read' &&
                      event.$2.endsWith('/references/0.md'),
                )
                .fold<int>(0, (total, event) => total + event.$3);
            expect(oversizedReads, 1048577);
          }
        } finally {
          await subscription.cancel();
          evidence.close();
        }
      },
    );
  }
}
