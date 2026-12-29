// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:unboundchat/core/storage/owned_file_lock.dart';

// Each controlled refusal and each failing native step has its own exit code.
// A 255 before the first stage is the Dart launcher/compiler, outside main.
enum _Stage {
  slotBusy(73),
  pathRefused(74),
  arguments(75),
  brokerLock(76),
  brokerSpawn(77),
  brokerJoin(78),
  brokerClose(79),
  admission(80),
  slotLock(81),
  authority(82),
  manifestOpen(83),
  manifestQuery(84),
  manifestClose(85),
  plaintextOpen(86),
  plaintextLength(87),
  plaintextRead(88),
  retirement(89),
  plaintextClose(90),
  slotClose(91),
  stdinClose(92),
  admissionRefused(93),
  manifestRefused(94),
  lengthRefused(95),
  brokerBusy(96),
  brokerChildExit(97),
  protocol(98);

  const _Stage(this.code);
  final int code;
}

final class _FixtureFailure implements Exception {
  _FixtureFailure(this.stage, this.cause, this.stack);
  final _Stage stage;
  final Object cause;
  final StackTrace stack;
}

Future<T> _at<T>(_Stage stage, FutureOr<T> Function() action) async {
  stdout.writeln('stage:${stage.name}');
  try {
    return await action();
  } on _FixtureFailure {
    rethrow;
  } catch (error, stack) {
    throw _FixtureFailure(stage, error, stack);
  }
}

Never _refuse(_Stage stage) {
  stdout.writeln('stage:${stage.name}');
  stdout.writeln('refused');
  throw _FixtureFailure(
    stage,
    StateError('Fixture authority refused'),
    StackTrace.current,
  );
}

// Actual read-only native consumer of synthetic fixture files only. Authority
// is re-read from the actual SQLite fixture AFTER acquiring the descriptor lock.
// Production consumers need the corresponding encrypted-manifest native bridge;
// this fixture does not qualify any platform adapter or accept application data.
Future<void> main(List<String> args) async {
  try {
    final values = await _at(
      _Stage.arguments,
      () => jsonDecode(args.single) as Map<String, dynamic>,
    );
    await _at(_Stage.protocol, () => _consume(values));
  } on _FixtureFailure catch (error) {
    stdout.writeln('failure:${error.stage.name}');
    stderr.writeln(
      'fixture-error stage=${error.stage.name} code=${error.stage.code}: '
      '${error.cause}\n${error.stack}',
    );
    exitCode = error.stage.code;
  }
}

Future<void> _consume(Map<String, dynamic> values) async {
  if (values['broker'] == true) {
    // The child stops on its marker; broker death cannot substitute for exit.
    final namespaceLock = await _at(
      _Stage.brokerLock,
      () => OwnedFileLock.tryAcquire(File(values['namespaceLock'] as String)),
    );
    if (namespaceLock == null) _refuse(_Stage.brokerBusy);
    try {
      stdout.writeln('broker:$pid');
      final child = await _at(
        _Stage.brokerSpawn,
        () => Process.start(Platform.resolvedExecutable, [
          'run',
          p.absolute('test/fixtures/private_file_native_consumer_child.dart'),
          jsonEncode({...values, 'broker': false}),
        ]),
      );
      final diagnostics = <int>[];
      final errors = child.stderr.forEach((bytes) {
        diagnostics.addAll(bytes.take(8192 - diagnostics.length));
      });
      final output = child.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .forEach((line) {
            if (line.startsWith('native:')) {
              stdout.writeln('child:${line.substring(7)}');
            }
            stdout.writeln(line);
          });
      await _at(_Stage.brokerJoin, () async {
        var code = 0;
        await Future.wait([
          child.exitCode.then<void>((value) => code = value),
          errors,
          output,
        ]);
        if (code != 0) {
          stderr.write(utf8.decode(diagnostics, allowMalformed: true));
          throw _FixtureFailure(
            _Stage.brokerChildExit,
            StateError('Native fixture child exited ($code)'),
            StackTrace.current,
          );
        }
      });
    } finally {
      await _at(_Stage.brokerClose, namespaceLock.close);
    }
    return;
  }
  final commands = StreamIterator<String>(
    stdin.transform(utf8.decoder).transform(const LineSplitter()),
  );
  try {
    if (values['waitBeforeAcquire'] == true) {
      await _at(_Stage.admission, () async {
        stdout.writeln('ready');
        if (!await commands.moveNext() || commands.current != 'admit') {
          _refuse(_Stage.admissionRefused);
        }
      });
    }
    final lock = await _at(
      _Stage.slotLock,
      () => OwnedFileLock.tryAcquire(File(values['lock'] as String)),
    );
    if (lock == null) _refuse(_Stage.slotBusy);
    RandomAccessFile? handle;
    try {
      await _at(_Stage.authority, () {
        final root = p.dirname(values['manifest'] as String);
        final namespace = values['namespace'] as String;
        final operation = values['operation'] as String;
        final lease = values['lease'] as String;
        final slot = RegExp(r'^consumer_([0-7])_').firstMatch(lease)?.group(1);
        if (slot == null ||
            lease != 'consumer_${slot}_$operation' ||
            p.normalize(p.absolute(values['lock'] as String)) !=
                p.join(root, '.private-$namespace-consumer-$slot.lock') ||
            p.normalize(p.absolute(values['plain'] as String)) !=
                p.join(root, '.private-$namespace-$operation.plain')) {
          _refuse(_Stage.pathRefused);
        }
      });
      final db = await _at(
        _Stage.manifestOpen,
        () =>
            sqlite3.open(values['manifest'] as String, mode: OpenMode.readOnly),
      );
      try {
        await _at(_Stage.manifestQuery, () async {
          final rows = db.select(
            "SELECT b.logical_length FROM private_file_leases l JOIN private_file_operations o ON o.owner_namespace = l.owner_namespace AND o.operation_id = l.operation_id AND o.target_object_id = l.object_id AND o.target_revision = l.revision JOIN private_file_objects b ON b.owner_namespace = l.owner_namespace AND b.object_id = l.object_id AND b.revision = l.revision WHERE l.owner_namespace = ? AND l.lease_id = ? AND l.operation_id = ? AND l.process_nonce = ? AND l.graph_generation = ? AND o.process_nonce = l.process_nonce AND o.graph_generation = l.graph_generation AND o.kind = 'readPath' AND o.phase = 'committed' AND l.kind = 'consumer' AND l.state = 'active' AND b.object_id = ? AND b.revision = ? AND b.logical_length = ? AND b.state = 'live' AND b.logical_sha256 IS NOT NULL AND b.ciphertext_sha256 IS NOT NULL",
            [
              values['namespace'],
              values['lease'],
              values['operation'],
              values['nonce'],
              values['generation'],
              values['object'],
              values['revision'],
              values['length'],
            ],
          );
          if (rows.length != 1 ||
              await FileSystemEntity.type(
                    values['plain'] as String,
                    followLinks: false,
                  ) !=
                  FileSystemEntityType.file) {
            _refuse(_Stage.manifestRefused);
          }
        });
      } finally {
        await _at(_Stage.manifestClose, db.close);
      }
      final reader = await _at(
        _Stage.plaintextOpen,
        () => File(values['plain'] as String).open(mode: FileMode.read),
      );
      handle = reader;
      await _at(_Stage.plaintextLength, () async {
        if (await reader.length() != values['length']) {
          _refuse(_Stage.lengthRefused);
        }
      });
      // Real native read, not a held unused method. Content never leaves fixture.
      await _at(_Stage.plaintextRead, () => reader.read(1));
      stdout.writeln('native:$pid');
      stdout.writeln('owned');
      await _at(_Stage.retirement, () async {
        if (values['releaseMarker'] case final String marker) {
          while (!await File(marker).exists()) {
            await Future<void>.delayed(const Duration(milliseconds: 25));
          }
        } else {
          await commands.moveNext();
        }
      });
    } finally {
      try {
        await _at(_Stage.plaintextClose, () async {
          await handle?.close();
        });
      } finally {
        await _at(_Stage.slotClose, lock.close);
      }
    }
    stdout.writeln('closed');
  } finally {
    // Cancel the owned stdin reader to join its actual process lifetime.
    await _at(_Stage.stdinClose, commands.cancel);
  }
}
