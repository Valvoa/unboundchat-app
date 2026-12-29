// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:archive/archive.dart';
import 'package:unboundchat/services/agent/runtime/skills/skill_package_io.dart';

Uint8List _bytes() => Uint8List.fromList(
  utf8.encode('---\nname: demo\ndescription: A demo skill.\n---\nDo it.'),
);

void _probeWorker(Object? message) {
  final (entry, payload, marker) =
      message as (void Function(Object?), Object?, SendPort);
  marker.send(true);
  entry(payload);
}

final class _HeldSpawner {
  final release = Completer<Isolate>();
  final started = Completer<Isolate>();
  final marker = ReceivePort();
  final exited = ReceivePort();
  Isolate? handle;
  final resumes = <Object?>[];
  late final StreamSubscription<dynamic> _markers = marker.listen(resumes.add);

  Future<Isolate> spawn(
    void Function(Object?) entry,
    Object? message,
    SendPort errors,
    SendPort exitPort,
  ) async {
    // Install the marker listener without resuming the real worker.
    _markers;
    handle = await Isolate.spawn<Object?>(
      _probeWorker,
      (entry, message, marker.sendPort),
      paused: true,
      onError: errors,
      onExit: exitPort,
    );
    handle!.addOnExitListener(exited.sendPort);
    started.complete(handle!);
    return release.future;
  }

  Future<void> close() async {
    handle?.kill(priority: Isolate.immediate);
    await _markers.cancel();
    marker.close();
    exited.close();
  }
}

void main() {
  test(
    'deadline returns before held startup then kills its late paused worker',
    () async {
      final held = _HeldSpawner();
      addTearDown(held.close);
      final ended = held.exited.first;
      final pending = SkillPackageIo(
        workerSpawner: held.spawn,
      ).importBytes(_bytes(), deadline: const Duration(milliseconds: 20));
      await expectLater(
        pending.timeout(const Duration(milliseconds: 400)),
        throwsA(
          isA<TimeoutException>().having(
            (error) => error.message,
            'owned deadline',
            'Skill import deadline exceeded.',
          ),
        ),
      );
      final handle = await held.started.future.timeout(
        const Duration(seconds: 2),
      );
      expect(held.resumes, isEmpty);
      expect((await const SkillPackageIo().importBytes(_bytes())).name, 'demo');
      held.release.complete(handle);
      await ended.timeout(const Duration(seconds: 2));
      expect(held.resumes, isEmpty);
    },
  );

  test(
    'cancellation returns before held startup then kills its late paused worker',
    () async {
      final held = _HeldSpawner();
      addTearDown(held.close);
      final ended = held.exited.first;
      final cancellation = SkillImportCancellation();
      final pending = SkillPackageIo(
        workerSpawner: held.spawn,
      ).importBytes(_bytes(), cancellation: cancellation);
      cancellation.cancel();
      await expectLater(
        pending.timeout(const Duration(milliseconds: 400)),
        throwsA(isA<SkillImportCancelledException>()),
      );
      final handle = await held.started.future.timeout(
        const Duration(seconds: 2),
      );
      held.release.complete(handle);
      await ended.timeout(const Duration(seconds: 2));
      expect(held.resumes, isEmpty);
    },
  );

  test(
    'held startup succeeds when released and resumes exactly once',
    () async {
      final held = _HeldSpawner();
      addTearDown(held.close);
      final pending = SkillPackageIo(
        workerSpawner: held.spawn,
      ).importBytes(_bytes());
      final handle = await held.started.future;
      expect(held.resumes, isEmpty);
      held.release.complete(handle);
      expect((await pending).name, 'demo');
      expect(held.resumes, [true]);
    },
  );

  test(
    'late startup failure after deadline is observed without unhandled errors',
    () async {
      final released = Completer<Isolate>();
      final io = SkillPackageIo(workerSpawner: (_, _, _, _) => released.future);
      await expectLater(
        io.importBytes(_bytes(), deadline: const Duration(milliseconds: 5)),
        throwsA(isA<TimeoutException>()),
      );
      released.completeError(StateError('Simulated late spawn error'));
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect((await const SkillPackageIo().importBytes(_bytes())).name, 'demo');
    },
  );

  test(
    'startup errors are sanitized and do not retain operation ports',
    () async {
      final io = SkillPackageIo(
        workerSpawner: (_, _, _, _) =>
            Future<Isolate>.error(StateError('private startup details')),
      );
      await expectLater(
        io.importBytes(_bytes()),
        throwsA(
          isA<FormatException>().having(
            (error) => error.toString(),
            'sanitized',
            isNot(contains('private startup details')),
          ),
        ),
      );
      expect((await const SkillPackageIo().importBytes(_bytes())).name, 'demo');
    },
  );

  test(
    'preflight and transfer count against deadline before spawning',
    () async {
      var starts = 0;
      final io = SkillPackageIo(
        workerSpawner: (_, _, _, _) {
          starts++;
          return Future<Isolate>.error(StateError('Must not start'));
        },
      );
      await expectLater(
        io.importBytes(
          Uint8List.fromList(
            ZipEncoder().encode(
              Archive()
                ..addFile(
                  ArchiveFile.string(
                    'SKILL.md',
                    String.fromCharCodes(_bytes()),
                  ),
                )
                ..addFile(
                  ArchiveFile.string('references/${'a' * 10000}.md', 'A'),
                ),
            ),
          ),
          deadline: const Duration(microseconds: 1),
        ),
        throwsA(isA<TimeoutException>()),
      );
      expect(starts, 0);
    },
  );
}
