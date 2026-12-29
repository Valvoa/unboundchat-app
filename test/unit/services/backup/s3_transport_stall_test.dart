// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:aws_common/aws_common.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/backup/backup_blob.dart';
import 'package:unboundchat/services/backup/cloud_providers/s3_backup_provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  const stallTimeout = Duration(milliseconds: 80);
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
    root = await Directory.systemTemp.createTemp('s3_stall_test_');
    uploadFile = File('${root.path}/backup.unboundbackup');
    await uploadFile.writeAsBytes(const [1, 2, 3]);
  });

  tearDown(() async {
    await root.delete(recursive: true);
  });

  test(
    'fully-sent upload with no response is cancelled and outcome-unknown',
    () async {
      final controlled = _ControlledHttpOperation();
      final provider = S3BackupProvider(
        transportStallTimeout: stallTimeout,
        signedResponse: (_) {
          Timer.run(() {
            controlled.requestProgress
              ..add(3)
              ..close();
          });
          return controlled.operation;
        },
      );
      final stopwatch = Stopwatch()..start();

      await expectLater(
        provider.uploadBackupFile(
          fileName: 'backup.unboundbackup',
          file: uploadFile,
        ),
        throwsA(_backupError(BackupErrorType.cloudUploadOutcomeUnknown)),
      );

      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 2)));
      expect(controlled.cancelled, isTrue);
      await controlled.closeProgress();
    },
  );

  test('user cancellation aborts the in-flight upload operation', () async {
    final controlled = _ControlledHttpOperation();
    final uploadDispatched = Completer<void>();
    final cancellationToken = BackupCancellationToken();
    final provider = S3BackupProvider(
      transportStallTimeout: const Duration(seconds: 10),
      signedResponse: (_) {
        uploadDispatched.complete();
        return controlled.operation;
      },
    );

    final result = Future.sync(
      () => provider.uploadBackupFileCancellable(
        fileName: 'backup.unboundbackup',
        file: uploadFile,
        cancellationToken: cancellationToken,
      ),
    );
    await uploadDispatched.future;
    cancellationToken.cancel();

    await expectLater(
      result,
      throwsA(_backupError(BackupErrorType.cloudUploadOutcomeUnknown)),
    );
    expect(controlled.cancelled, isTrue);
    await controlled.closeProgress();
  });

  test('slow transfer stays alive while progress continues', () async {
    final controlled = _ControlledHttpOperation();
    final provider = S3BackupProvider(
      transportStallTimeout: stallTimeout,
      signedResponse: (_) {
        unawaited(
          Future<void>(() async {
            for (var bytes = 1; bytes <= 4; bytes++) {
              await Future<void>.delayed(const Duration(milliseconds: 40));
              controlled.requestProgress.add(bytes);
            }
            controlled.complete(_emptyResponse(200));
            await controlled.closeProgress();
          }),
        );
        return controlled.operation;
      },
    );

    final objectKey = await provider.uploadBackupFile(
      fileName: 'backup.unboundbackup',
      file: uploadFile,
    );

    expect(objectKey, endsWith('/backup.unboundbackup'));
    // Headers confirm success; the unused mutation response is then cancelled.
    expect(controlled.cancelled, isTrue);
  });

  test('download with no response is cancelled and outcome-unknown', () async {
    final controlled = _ControlledHttpOperation();
    final provider = S3BackupProvider(
      transportStallTimeout: stallTimeout,
      downloadResponse: (_) => controlled.operation,
    );

    await expectLater(
      provider.downloadBackup(fileId: 'stalled-backup'),
      throwsA(_backupError(BackupErrorType.cloudDownloadOutcomeUnknown)),
    );

    expect(controlled.cancelled, isTrue);
    await controlled.closeProgress();
  });

  test('stalled download body is outcome-unknown', () async {
    final body = StreamController<List<int>>();
    final controlled = _ControlledHttpOperation()
      ..complete(AWSStreamedHttpResponse(statusCode: 200, body: body.stream));
    final provider = S3BackupProvider(
      transportStallTimeout: stallTimeout,
      downloadResponse: (_) => controlled.operation,
    );

    await expectLater(
      provider.downloadBackup(fileId: 'stalled-backup'),
      throwsA(_backupError(BackupErrorType.cloudDownloadOutcomeUnknown)),
    );

    expect(controlled.cancelled, isTrue);
    await body.close();
    await controlled.closeProgress();
  });

  test('S4 S3 streams 320 MiB without its byte API ceiling', () async {
    const size = 320 * 1024 * 1024;
    final chunk = Uint8List(BackupBuffers.chunkBytes);
    Stream<List<int>> body() async* {
      for (var i = 0; i < 5120; i++) {
        yield chunk;
      }
    }

    final controlled = _ControlledHttpOperation()
      ..complete(
        AWSStreamedHttpResponse(
          statusCode: 200,
          headers: {AWSHeaders.contentLength: '$size'},
          body: body(),
        ),
      );
    final provider = S3BackupProvider(
      downloadResponse: (_) => controlled.operation,
    );
    BackupBuffers.reset();
    final stream = await provider.downloadBackupStream(fileId: 'large');
    final received = await BackupBuffers.track(
      stream,
    ).fold<int>(0, (total, bytes) => total + bytes.length);
    expect(received, size);
    expect(BackupBuffers.peakBufferedBytes, BackupBuffers.chunkBytes);
    expect(BackupBuffers.bufferedBytes, 0);
    await controlled.closeProgress();
  });

  test('S4 streaming body stall remains outcome unknown and cancels', () async {
    final body = StreamController<List<int>>();
    final controlled = _ControlledHttpOperation()
      ..complete(AWSStreamedHttpResponse(statusCode: 200, body: body.stream));
    final provider = S3BackupProvider(
      transportStallTimeout: stallTimeout,
      downloadResponse: (_) => controlled.operation,
    );
    final stream = await provider.downloadBackupStream(fileId: 'stalled');
    await expectLater(
      stream.drain<void>(),
      throwsA(_backupError(BackupErrorType.cloudDownloadOutcomeUnknown)),
    );
    expect(controlled.cancelled, isTrue);
    await body.close();
    await controlled.closeProgress();
  });

  test('stalled list body is outcome-unknown', () async {
    final body = StreamController<List<int>>();
    final controlled = _ControlledHttpOperation()
      ..complete(AWSStreamedHttpResponse(statusCode: 200, body: body.stream));
    final provider = S3BackupProvider(
      transportStallTimeout: stallTimeout,
      signedResponse: (_) => controlled.operation,
    );

    await expectLater(
      provider.listBackups(),
      throwsA(_backupError(BackupErrorType.remoteListOutcomeUnknown)),
    );

    expect(controlled.cancelled, isTrue);
    await body.close();
    await controlled.closeProgress();
  });
}

Matcher _backupError(BackupErrorType type) {
  return isA<BackupException>().having((error) => error.type, 'type', type);
}

AWSStreamedHttpResponse _emptyResponse(int statusCode) {
  return AWSStreamedHttpResponse(
    statusCode: statusCode,
    body: const Stream.empty(),
  );
}

final class _ControlledHttpOperation {
  _ControlledHttpOperation() {
    _completer = CancelableCompleter<AWSBaseHttpResponse>(
      onCancel: _markCancelled,
    );
    operation = AWSHttpOperation(
      _completer.operation,
      requestProgress: requestProgress.stream,
      responseProgress: responseProgress.stream,
      onCancel: _markCancelled,
    );
  }

  final requestProgress = StreamController<int>.broadcast(sync: true);
  final responseProgress = StreamController<int>.broadcast(sync: true);
  late final CancelableCompleter<AWSBaseHttpResponse> _completer;
  late final AWSHttpOperation<AWSBaseHttpResponse> operation;
  bool cancelled = false;

  void complete(AWSBaseHttpResponse response) {
    _completer.complete(response);
  }

  void _markCancelled() {
    cancelled = true;
  }

  Future<void> closeProgress() async {
    if (!requestProgress.isClosed) await requestProgress.close();
    if (!responseProgress.isClosed) await responseProgress.close();
  }
}
