// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:aws_common/aws_common.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:googleapis/drive/v3.dart' as drive;
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/services/backup/cloud_providers/cloud_provider.dart';
import 'package:unboundchat/services/backup/cloud_providers/google_drive_provider.dart';
import 'package:unboundchat/services/backup/cloud_providers/local_file_provider.dart';
import 'provider_transport_stall_test.dart'
    show
        StallPool,
        StallFiles,
        StallDriveClient,
        configureStallPreferences,
        stallWindow;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/backup/cloud_providers/network_share_provider.dart';
import 'package:unboundchat/services/backup/cloud_providers/s3_backup_provider.dart';
import 'package:unboundchat/services/analytics/crash_report_classifier.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  test('auth unknown does not trigger backup mutation reconciliation', () {
    expect(BackupErrorType.cloudAuthOutcomeUnknown.isOutcomeUnknown, isFalse);
    expect(
      BackupErrorType.storageQuotaOutcomeUnknown.isOutcomeUnknown,
      isFalse,
    );
  });

  test('auth and quota uncertainty are not crash-suppressed by code', () {
    for (final type in [
      BackupErrorType.cloudAuthOutcomeUnknown,
      BackupErrorType.storageQuotaOutcomeUnknown,
    ]) {
      expect(
        CrashReportClassifier.shouldSuppress(
          BackupException('Backup outcome is unknown', type),
        ),
        isFalse,
      );
    }
  });

  group('transport stalls are unknown, never confirmed failures', () {
    setUp(configureStallPreferences);
    setUpAll(() => registerFallbackValue(Uint8List(0)));

    for (final transport in ['Drive', 'SMB', 'local']) {
      for (final operation in ['upload', 'download', 'delete', 'list']) {
        test('$transport $operation stall is outcome unknown', () async {
          final data = Uint8List.fromList([1, 2, 3]);
          late final CloudProvider provider;
          StreamController<Uint8List>? stalledBody;
          if (transport == 'Drive') {
            provider = GoogleDriveProvider(
              driveApi: drive.DriveApi(StallDriveClient()),
              transportStallTimeout: stallWindow,
            );
          } else if (transport == 'SMB') {
            final pool = StallPool();
            when(() => pool.disconnect()).thenAnswer((_) async {});
            when(
              () => pool.writeFile(any(), any()),
            ).thenAnswer((_) => Completer<void>().future);
            when(
              () => pool.listDirectory(any()),
            ).thenAnswer((_) => Completer<Never>().future);
            when(
              () => pool.deleteFile(any()),
            ).thenAnswer((_) => Completer<void>().future);
            if (operation == 'download') {
              stalledBody = StreamController<Uint8List>();
              when(
                () => pool.streamFile(
                  any(),
                  onProgress: any(named: 'onProgress'),
                ),
              ).thenAnswer((_) => stalledBody!.stream);
            }
            provider = NetworkShareBackupProvider(
              poolFactory: (_) async => pool,
              transportStallTimeout: stallWindow,
            );
          } else {
            final files = StallFiles();
            when(
              () => files.saveBackupFile(any(), any()),
            ).thenAnswer((_) => Completer<File>().future);
            when(
              () =>
                  files.listLocalBackups(customPath: any(named: 'customPath')),
            ).thenAnswer((_) => Completer<List<LocalBackupInfo>>().future);
            when(
              () => files.loadBackupFile(any()),
            ).thenAnswer((_) => Completer<Uint8List>().future);
            when(
              () => files.deleteLocalBackup(any()),
            ).thenAnswer((_) => Completer<void>().future);
            provider = LocalFileProvider(
              fileService: files,
              stallTimeout: stallWindow,
            );
          }
          final Future<Object?> result = switch (operation) {
            'upload' => provider.uploadBackup(fileName: 'backup', data: data),
            'download' => provider.downloadBackup(fileId: 'backup'),
            'delete' => provider.deleteBackup('backup'),
            _ => provider.listBackups(),
          };
          final expected = switch (operation) {
            'upload' => BackupErrorType.cloudUploadOutcomeUnknown,
            'download' => BackupErrorType.cloudDownloadOutcomeUnknown,
            'delete' => BackupErrorType.remoteDeleteOutcomeUnknown,
            _ => BackupErrorType.remoteListOutcomeUnknown,
          };
          await expectLater(
            result,
            throwsA(
              isA<BackupException>()
                  .having((e) => e.type, 'type', expected)
                  .having(
                    (e) => e.type.isOutcomeUnknown,
                    'isOutcomeUnknown',
                    isTrue,
                  ),
            ),
          );
          await stalledBody?.close();
        });
      }
    }
  });

  group('S3 remote outcome certainty', () {
    late Directory root;
    late File uploadFile;

    setUp(() async {
      const config = S3BackupConfig(
        endpoint: 'https://s3.example.test',
        region: 'test-region',
        bucket: 'test-bucket',
      );
      SharedPreferences.setMockInitialValues({
        S3BackupConfig.prefsKey: jsonEncode(config.toJson()),
      });
      root = await Directory.systemTemp.createTemp('s3_certainty_test_');
      uploadFile = File('${root.path}/backup.unboundbackup');
      await uploadFile.writeAsBytes(const [1, 2, 3]);
    });

    tearDown(() async {
      await root.delete(recursive: true);
    });

    S3BackupProvider providerReturning(int statusCode) {
      return S3BackupProvider(
        signedResponse: (_) async => AWSStreamedHttpResponse(
          statusCode: statusCode,
          body: const Stream<List<int>>.empty(),
        ),
      );
    }

    AWSStreamedHttpResponse listResponse({
      required String key,
      required bool isTruncated,
      String? nextToken,
    }) {
      final body = utf8.encode('''
<ListBucketResult>
  <IsTruncated>$isTruncated</IsTruncated>
  <Contents>
    <Key>$key</Key>
    <LastModified>2026-07-30T12:00:00.000Z</LastModified>
    <Size>3</Size>
  </Contents>
  ${nextToken == null ? '' : '<NextContinuationToken>$nextToken</NextContinuationToken>'}
</ListBucketResult>
''');
      return AWSStreamedHttpResponse(statusCode: 200, body: Stream.value(body));
    }

    for (final statusCode in [408, 503]) {
      test('PUT $statusCode has an unknown upload outcome', () async {
        await expectLater(
          providerReturning(statusCode).uploadBackupFile(
            fileName: 'backup.unboundbackup',
            file: uploadFile,
          ),
          throwsA(
            isA<BackupException>().having(
              (error) => error.type,
              'type',
              BackupErrorType.cloudUploadOutcomeUnknown,
            ),
          ),
        );
      });
    }

    test('PUT 400 is a confirmed upload rejection', () async {
      await expectLater(
        providerReturning(
          400,
        ).uploadBackupFile(fileName: 'backup.unboundbackup', file: uploadFile),
        throwsA(
          isA<BackupException>().having(
            (error) => error.type,
            'type',
            BackupErrorType.cloudUploadFailed,
          ),
        ),
      );
    });

    for (final statusCode in [408, 503]) {
      test('DELETE $statusCode has an unknown delete outcome', () async {
        await expectLater(
          providerReturning(statusCode).deleteBackup('backup-id'),
          throwsA(
            isA<BackupException>().having(
              (error) => error.type,
              'type',
              BackupErrorType.remoteDeleteOutcomeUnknown,
            ),
          ),
        );
      });
    }

    test('DELETE 404 remains a confirmed failure', () async {
      await expectLater(
        providerReturning(404).deleteBackup('backup-id'),
        throwsA(
          isA<BackupException>().having(
            (error) => error.type,
            'type',
            BackupErrorType.remoteDeleteFailed,
          ),
        ),
      );
    });

    test('list-objects-v2 traverses continuation-token pages', () async {
      final continuationTokens = <String?>[];
      final provider = S3BackupProvider(
        signedResponse: (request) async {
          final token = request.uri.queryParameters['continuation-token'];
          continuationTokens.add(token);
          return token == null
              ? listResponse(
                  key: 'UnboundChat Backups/first.unboundbackup',
                  isTruncated: true,
                  nextToken: 'next-page',
                )
              : listResponse(
                  key: 'UnboundChat Backups/second.unboundbackup',
                  isTruncated: false,
                );
        },
      );

      final backups = await provider.listBackups();

      expect(backups.map((backup) => backup.id), [
        'UnboundChat Backups/first.unboundbackup',
        'UnboundChat Backups/second.unboundbackup',
      ]);
      expect(backups.map((backup) => backup.providerType), [
        CloudProviderType.s3,
        CloudProviderType.s3,
      ]);
      expect(continuationTokens, [null, 'next-page']);
    });

    test('list-objects-v2 page bound is outcome-unknown', () async {
      var requests = 0;
      final provider = S3BackupProvider(
        maximumListPages: 2,
        signedResponse: (_) async {
          requests++;
          return listResponse(
            key: 'UnboundChat Backups/page-$requests.unboundbackup',
            isTruncated: true,
            nextToken: 'next-$requests',
          );
        },
      );

      await expectLater(
        provider.listBackups(),
        throwsA(
          isA<BackupException>()
              .having(
                (error) => error.type,
                'type',
                BackupErrorType.remoteListOutcomeUnknown,
              )
              .having(
                (error) => error.message,
                'message',
                contains('page bound'),
              ),
        ),
      );
      expect(requests, 2);
    });
  });

  test(
    'SMB failure after an issued write has unknown upload outcome',
    () async {
      var writeIssued = false;

      await expectLater(
        NetworkShareBackupProvider.classifyIssuedWriteForTesting<void>(
          () async {
            writeIssued = true;
            throw StateError('simulated transport interruption');
          },
        ),
        throwsA(
          isA<BackupException>()
              .having(
                (error) => error.type,
                'type',
                BackupErrorType.cloudUploadOutcomeUnknown,
              )
              .having(
                (error) => error.message,
                'message',
                isNot(contains('simulated transport interruption')),
              ),
        ),
      );

      expect(writeIssued, isTrue);
    },
  );
}
