// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/features/settings/presentation/providers/backup_provider.dart';
import 'package:unboundchat/services/backup/backup_file_service.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/backup/backup_service.dart';
import 'package:unboundchat/services/backup/cloud_providers/local_file_provider.dart';

class _Files extends Mock implements BackupFileService {}

class _Backup extends Mock implements BackupService {}

class _File extends Mock implements File {}

void main() {
  testWidgets('disposing a local backup list releases its real deadline', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final files = _Files();
    final blocked = Completer<List<LocalBackupInfo>>();
    when(
      () => files.listLocalBackups(
        customPath: any(named: 'customPath'),
        cancellationToken: any(named: 'cancellationToken'),
      ),
    ).thenAnswer((_) => blocked.future);
    final local = LocalFileProvider(fileService: files);
    final backup = _Backup();
    when(() => backup.localFile).thenReturn(local);
    final container = ProviderContainer(
      overrides: [backupServiceProvider.overrideWithValue(backup)],
    );
    container.read(localBackupsProvider.future).ignore();
    await tester.pump();
    verify(
      () => files.listLocalBackups(
        customPath: any(named: 'customPath'),
        cancellationToken: any(named: 'cancellationToken'),
      ),
    ).called(1);
    container.dispose();
    await tester.pump();
    // Flutter's invariant checks must see no pending ten-minute timeout even
    // though the native read has not completed. No clock advance hides it.
  });
  testWidgets('late failed read after disposal remains observed', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final files = _Files();
    final blocked = Completer<List<LocalBackupInfo>>();
    when(
      () => files.listLocalBackups(
        customPath: any(named: 'customPath'),
        cancellationToken: any(named: 'cancellationToken'),
      ),
    ).thenAnswer((_) => blocked.future);
    final backup = _Backup();
    when(
      () => backup.localFile,
    ).thenReturn(LocalFileProvider(fileService: files));
    final container = ProviderContainer(
      overrides: [backupServiceProvider.overrideWithValue(backup)],
    );
    container.read(localBackupsProvider.future).ignore();
    await tester.pump();
    container.dispose();
    await tester.pump();
    blocked.completeError(StateError('late disk read failure'));
    await tester.pump();
  });

  test('cancel before dispatch never starts a directory read', () async {
    final files = _Files();
    final token = BackupCancellationToken()..cancel();
    await expectLater(
      LocalFileProvider(
        fileService: files,
      ).listBackups(cancellationToken: token),
      throwsA(
        isA<BackupException>().having(
          (e) => e.type,
          'type',
          BackupErrorType.cancelled,
        ),
      ),
    );
    verifyNever(
      () => files.listLocalBackups(
        customPath: any(named: 'customPath'),
        cancellationToken: any(named: 'cancellationToken'),
      ),
    );
  });

  for (final blockedStat in [false, true]) {
    test(
      'cancel closes real scan subscription with blockedStat=$blockedStat',
      () async {
        final root = await Directory.systemTemp.createTemp(
          'backup-scan-cancel-',
        );
        addTearDown(() => root.delete(recursive: true));
        final entered = Completer<void>();
        final statEntered = Completer<void>();
        final stat = Completer<FileStat>();
        var cancelled = false;
        var listings = 0;
        final stream = StreamController<FileSystemEntity>(
          onCancel: () {
            cancelled = true;
          },
        );
        addTearDown(stream.close);
        final files = BackupFileService(
          directoryLister: (_) {
            listings++;
            entered.complete();
            return stream.stream;
          },
        );
        final token = BackupCancellationToken();
        final read = files.listLocalBackups(
          customPath: root.path,
          cancellationToken: token,
        );
        final expected = expectLater(
          read,
          throwsA(
            isA<BackupException>().having(
              (e) => e.type,
              'type',
              BackupErrorType.cancelled,
            ),
          ),
        );
        await entered.future;
        if (blockedStat) {
          final file = _File();
          when(
            () => file.path,
          ).thenReturn('${root.path}/test${BackupFileService.backupExtension}');
          when(file.stat).thenAnswer((_) {
            statEntered.complete();
            return stat.future;
          });
          stream.add(file);
          await statEntered.future;
        }
        token.cancel();
        await expected;
        expect(cancelled, isTrue);
        expect(
          listings,
          1,
        ); // Cancellation must not proceed to the default root.
        if (blockedStat) {
          stat.completeError(StateError('late stat failure'));
          await Future<void>.delayed(Duration.zero);
        }
      },
    );
  }
  testWidgets('disposal during preferences read never starts native listing', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final preferences = await SharedPreferences.getInstance();
    final pendingPreferences = Completer<SharedPreferences>();
    final files = _Files();
    final backup = _Backup();
    when(() => backup.localFile).thenReturn(
      LocalFileProvider(
        fileService: files,
        listPreferencesLoader: () => pendingPreferences.future,
      ),
    );
    final container = ProviderContainer(
      overrides: [backupServiceProvider.overrideWithValue(backup)],
    );
    container.read(localBackupsProvider.future).ignore();
    await tester.pump();
    container.dispose();
    await tester.pump();
    pendingPreferences.complete(preferences);
    await tester.pump();
    verifyNever(
      () => files.listLocalBackups(
        customPath: any(named: 'customPath'),
        cancellationToken: any(named: 'cancellationToken'),
      ),
    );
  });
}
