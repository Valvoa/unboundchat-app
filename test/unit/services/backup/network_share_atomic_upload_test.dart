// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dart_smb2/dart_smb2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/backup/cloud_providers/network_share_provider.dart';

import 'provider_transport_stall_test.dart'
    show StallPool, configureStallPreferences;

/// Models a share that can lose a write after storing its first block.
class _Share {
  final pool = StallPool();
  final files = <String, List<int>>{};
  final modified = <String, DateTime>{};
  bool interrupt = false;
  bool shortWrite = false;
  Future<void> Function()? duringWrite;

  _Share() {
    when(() => pool.disconnect()).thenAnswer((_) async {});
    when(() => pool.mkdir(any())).thenAnswer((_) async {});
    when(() => pool.listDirectory(any())).thenAnswer((call) async {
      final directory = call.positionalArguments[0] as String;
      final prefix = directory.isEmpty ? '' : '$directory/';
      return files.keys
          .where(
            (path) =>
                path.startsWith(prefix) &&
                !path.substring(prefix.length).contains('/'),
          )
          .map(
            (path) => Smb2DirEntry(
              name: path.substring(prefix.length),
              stat: stat(path),
            ),
          )
          .toList();
    });
    when(
      () => pool.stat(any()),
    ).thenAnswer((call) async => stat(call.positionalArguments[0] as String));
    when(() => pool.deleteFile(any())).thenAnswer((call) async {
      files.remove(call.positionalArguments[0]);
    });
    when(() => pool.rename(any(), any())).thenAnswer((call) async {
      final from = call.positionalArguments[0] as String;
      final to = call.positionalArguments[1] as String;
      files[to] = files.remove(from)!;
    });
    when(() => pool.writeFile(any(), any())).thenAnswer((call) async {
      final path = call.positionalArguments[0] as String;
      final bytes = call.positionalArguments[1] as Uint8List;
      files[path] = interrupt || shortWrite
          ? bytes.take(1).toList()
          : bytes.toList();
      await duringWrite?.call();
      if (interrupt) throw StateError('injected lost connection');
    });
    when(() => pool.streamWrite(any(), any())).thenAnswer((call) async {
      final path = call.positionalArguments[0] as String;
      final stream = call.positionalArguments[1] as Stream<Uint8List>;
      files[path] = [];
      await for (final chunk in stream) {
        files[path]!.addAll(chunk);
        await duringWrite?.call();
        if (interrupt) throw StateError('injected lost connection');
      }
    });
  }

  Smb2Stat stat(String path) => Smb2Stat(
    type: Smb2FileType.file,
    size: files[path]!.length,
    modified: modified[path] ?? DateTime.now(),
    created: modified[path] ?? DateTime.now(),
  );

  NetworkShareBackupProvider get provider =>
      NetworkShareBackupProvider(poolFactory: (_) async => pool);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(configureStallPreferences);
  setUpAll(() {
    registerFallbackValue(Uint8List(0));
    registerFallbackValue(const Stream<Uint8List>.empty());
  });

  test('interrupted SMB stream preserves the previous backup', () async {
    final share = _Share()..interrupt = true;
    share.files['saved.unboundbackup'] = [9, 9];
    await expectLater(
      share.provider.uploadBackupStream(
        fileName: 'saved.unboundbackup',
        dataStream: Stream.fromIterable([
          [1],
          [2, 3],
        ]),
        fileSize: 3,
      ),
      throwsA(isA<BackupException>()),
    );
    expect(share.files, {
      'saved.unboundbackup': [9, 9],
    });
  });
  test('SMB upload removes only owned partials older than one hour', () async {
    final share = _Share();
    const stale = 'old.unboundbackup.partial-11111111111141118111111111111111';
    const young =
        'young.unboundbackup.partial-22222222222242228222222222222222';
    const foreign = 'notes.partial-not-ours';
    final now = DateTime.now();
    for (final name in [stale, young, foreign]) {
      share.files[name] = [8];
      share.modified[name] = now.subtract(const Duration(hours: 2));
    }
    share.modified[young] = now.subtract(const Duration(minutes: 30));
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await share.provider.uploadBackup(
      fileName: 'saved.unboundbackup',
      data: Uint8List.fromList([1, 2, 3]),
    );
    expect(
      share.files.keys,
      unorderedEquals([young, foreign, 'saved.unboundbackup']),
    );
    expect(
      logs.any(
        (line) =>
            line.contains('reason=stale_partial') &&
            line.contains('deletedCount=1'),
      ),
      isTrue,
    );
  });
  for (final kind in ['buffered', 'file', 'stream']) {
    for (final interrupted in [false, true]) {
      test('SMB $kind publication interrupted=$interrupted', () async {
        final share = _Share()..interrupt = interrupted;
        SharedPreferences.setMockInitialValues({
          NetworkShareBackupConfig.prefsKey: jsonEncode(
            const NetworkShareBackupConfig(
              host: 'test-host',
              share: 'test-share',
              remotePath: 'backups',
            ).toJson(),
          ),
        });
        share.files['backups/saved.unboundbackup'] = [9, 9];
        final provider = share.provider;
        share.duringWrite = () async {
          expect(share.files['backups/saved.unboundbackup'], [9, 9]);
          final visible = await provider.listBackups();
          expect(visible.map((b) => b.fileName), ['saved.unboundbackup']);
          expect(
            share.files.keys.where((name) => name.contains('.partial-')),
            everyElement(startsWith('backups/')),
          );
        };
        Future<String> upload() async {
          if (kind == 'buffered') {
            return provider.uploadBackup(
              fileName: 'saved.unboundbackup',
              data: Uint8List.fromList([1, 2, 3]),
            );
          }
          if (kind == 'stream') {
            return provider.uploadBackupStream(
              fileName: 'saved.unboundbackup',
              dataStream: Stream.fromIterable([
                [1],
                [2, 3],
              ]),
              fileSize: 3,
            );
          }
          final root = await (Directory(
            'build/test-tmp',
          )..createSync(recursive: true)).createTemp('smb-');
          addTearDown(() => root.delete(recursive: true));
          final file = File('${root.path}/source')..writeAsBytesSync([1, 2, 3]);
          return provider.uploadBackupFile(
            fileName: 'saved.unboundbackup',
            file: file,
          );
        }

        if (interrupted) {
          await expectLater(upload(), throwsA(isA<BackupException>()));
        } else {
          expect(await upload(), 'backups/saved.unboundbackup');
        }
        expect(share.files, {
          'backups/saved.unboundbackup': interrupted ? [9, 9] : [1, 2, 3],
        });
      });
    }
  }

  test('interrupted first SMB upload leaves no visible backup', () async {
    final share = _Share()..interrupt = true;
    await expectLater(
      share.provider.uploadBackupStream(
        fileName: 'new.unboundbackup',
        dataStream: Stream.fromIterable([
          [1],
          [2, 3],
        ]),
        fileSize: 3,
      ),
      throwsA(isA<BackupException>()),
    );
    expect(share.files, isEmpty);
    expect(await share.provider.listBackups(), isEmpty);
  });

  test('SMB checks remote size before replacing the previous backup', () async {
    final share = _Share()..shortWrite = true;
    share.files['saved.unboundbackup'] = [9, 9];
    await expectLater(
      share.provider.uploadBackup(
        fileName: 'saved.unboundbackup',
        data: Uint8List.fromList([1, 2, 3]),
      ),
      throwsA(isA<BackupException>()),
    );
    expect(share.files, {
      'saved.unboundbackup': [9, 9],
    });
  });

  test('SMB source cancellation preserves the previous backup', () async {
    final share = _Share();
    share.files['saved.unboundbackup'] = [9, 9];
    Stream<List<int>> cancelled() async* {
      yield [1];
      throw const BackupException('Cancelled', BackupErrorType.cancelled);
    }

    await expectLater(
      share.provider.uploadBackupStream(
        fileName: 'saved.unboundbackup',
        dataStream: cancelled(),
        fileSize: 3,
      ),
      throwsA(
        isA<BackupException>().having(
          (error) => error.type,
          'type',
          BackupErrorType.cancelled,
        ),
      ),
    );
    expect(share.files, {
      'saved.unboundbackup': [9, 9],
    });
  });

  test('SMB rename rejection never deletes the previous backup', () async {
    final share = _Share();
    share.files['saved.unboundbackup'] = [9, 9];
    when(() => share.pool.rename(any(), any())).thenThrow(
      const Smb2Exception(
        'replacement refused',
        null,
        Smb2ErrorType.alreadyExists,
      ),
    );
    await expectLater(
      share.provider.uploadBackup(
        fileName: 'saved.unboundbackup',
        data: Uint8List.fromList([1, 2, 3]),
      ),
      throwsA(isA<BackupException>()),
    );
    expect(share.files, {
      'saved.unboundbackup': [9, 9],
    });
  });

  test('SMB listing hides partials and directories', () async {
    final share = _Share();
    share.files.addAll({
      'saved.unboundbackup': [9],
      'saved.unboundbackup.partial-11111111111141118111111111111111': [1],
      'foreign.partial': [2],
    });
    when(() => share.pool.listDirectory(any())).thenAnswer(
      (_) async => [
        for (final name in share.files.keys)
          Smb2DirEntry(name: name, stat: share.stat(name)),
        Smb2DirEntry(
          name: 'directory.unboundbackup',
          stat: Smb2Stat(
            type: Smb2FileType.directory,
            size: 0,
            modified: DateTime.now(),
            created: DateTime.now(),
          ),
        ),
      ],
    );
    final backups = await share.provider.listBackups();
    expect(backups.map((backup) => backup.fileName), ['saved.unboundbackup']);
  });
}
