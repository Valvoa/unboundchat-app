// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dart_smb2/dart_smb2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:googleapis/drive/v3.dart' as drive;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/backup/backup_file_service.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/backup/cloud_providers/google_drive_provider.dart';
import 'package:unboundchat/services/backup/cloud_providers/local_file_provider.dart';
import 'package:unboundchat/services/backup/cloud_providers/network_share_provider.dart';
import 'package:unboundchat/services/backup/cloud_providers/transport_stall.dart';
import 'package:unboundchat/services/sync/google_sign_in_initialization.dart';
import '../../../helpers/service_failure_logs.dart';

const stallWindow = Duration(milliseconds: 80);

class StallPool extends Mock implements Smb2Pool {}

void _configureCompletedUpload(StallPool pool, int size) {
  when(() => pool.listDirectory(any())).thenAnswer((_) async => []);
  when(() => pool.stat(any())).thenAnswer(
    (_) async => Smb2Stat(
      type: Smb2FileType.file,
      size: size,
      modified: DateTime.utc(2026),
      created: DateTime.utc(2026),
    ),
  );
  when(() => pool.rename(any(), any())).thenAnswer((_) async {});
}

class StallFiles extends Mock implements BackupFileService {}

/// Establishes the same persisted binding checked by the production provider.
void configureStallPreferences() {
  FlutterSecureStorage.setMockInitialValues({});
  SharedPreferences.setMockInitialValues({
    'google_drive_backup_account_v1': 'test-account',
    'google_drive_active_authorization_v1': jsonEncode({
      'identity': 'guest',
      'account': 'test-account',
    }),
    NetworkShareBackupConfig.prefsKey: jsonEncode(
      const NetworkShareBackupConfig(
        host: 'test-host',
        share: 'test-share',
        remotePath: '',
      ).toJson(),
    ),
  });
}

/// A Drive wire client that finds the folder, then stalls or consumes the upload.
class StallDriveClient extends http.BaseClient {
  StallDriveClient({this.progressing = false});
  final bool progressing;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final folderQuery =
        request.url.queryParameters['q']?.contains('mimeType') ?? false;
    if (folderQuery) {
      return _json('{"files":[{"id":"folder","name":"Backups"}]}');
    }
    if (progressing) {
      await request.finalize().drain<void>();
      return _json('{"id":"uploaded"}');
    }
    return Completer<http.StreamedResponse>().future;
  }

  http.StreamedResponse _json(String value) => http.StreamedResponse(
    Stream.value(utf8.encode(value)),
    200,
    headers: {'content-type': 'application/json'},
  );
}

class _Authorization implements GoogleAuthorizationClient {
  @override
  Future<void> clearAuthorizationToken({required String accessToken}) async =>
      throw StateError('Drive transport must not revoke tokens');

  _Authorization({this.stalls = false});
  final bool stalls;
  @override
  Future<Map<String, String>?> authorizationHeaders(
    List<String> scopes, {
    required bool promptIfNecessary,
  }) => stalls
      ? Completer<Map<String, String>?>().future
      : Future.value({'authorization': 'Bearer refreshed'});
}

Stream<List<int>> _slowChunks() async* {
  for (var i = 0; i < 6; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 30));
    yield [i];
  }
}

Matcher stallError(BackupErrorType type) =>
    isA<BackupException>().having((e) => e.type, 'type', type);

void main() {
  test('transport errors keep their cause and emit a safe event', () async {
    final failureLogs = captureServiceFailureLogs();
    final error = StateError('private-failure-content');
    await expectLater(
      boundedTransportStep(
        Future<void>.error(error),
        within: const Duration(seconds: 1),
      ),
      throwsA(same(error)),
    );
    expectServiceFailureLog(
      failureLogs,
      event: 'backup.async_operation.degraded',
      source: 'transport_stall',
    );
  });

  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(configureStallPreferences);
  setUpAll(() => registerFallbackValue(const Stream<Uint8List>.empty()));

  for (final buffered in [false, true]) {
    testWidgets('Drive resumable slow chunks complete buffered=$buffered', (
      tester,
    ) async {
      final wire = ResumableStallClient();
      final provider = GoogleDriveProvider(driveApi: drive.DriveApi(wire));
      String? result;
      Object? failure;
      final bytes = Uint8List(24 * 1024 * 1024);
      final upload = buffered
          ? provider.uploadBackup(fileName: 'backup', data: bytes)
          : provider.uploadBackupStream(
              fileName: 'backup',
              dataStream: Stream.value(bytes),
              fileSize: bytes.length,
            );
      unawaited(
        upload.then<void>(
          (id) {
            result = id;
          },
          onError: (Object e) {
            failure = e;
          },
        ),
      );
      await tester.pump();
      for (var chunk = 0; chunk < 3; chunk++) {
        await tester.pump(const Duration(seconds: 100));
      }
      expect(failure, isNull);
      expect(result, 'uploaded');
      expect(wire.chunks, 3);
    });
  }

  test('Drive auth client allows slow resumable request bodies', () async {
    final wire = ResumableStallClient(delay: const Duration(milliseconds: 150));
    final client = GoogleDriveRefreshingAuthClient(
      {},
      _Authorization(),
      [],
      1,
      client: wire,
      transportStallTimeout: stallWindow,
    );
    addTearDown(client.close);
    final provider = GoogleDriveProvider(
      driveApi: drive.DriveApi(client),
      transportStallTimeout: stallWindow,
      resumableUploadThresholdBytes: 256 * 1024,
      resumableUploadChunkBytes: 256 * 1024,
    );
    expect(
      await provider.uploadBackupStream(
        fileName: 'backup',
        dataStream: Stream.value(Uint8List(768 * 1024)),
        fileSize: 768 * 1024,
      ),
      'uploaded',
    );
    expect(wire.chunks, 3);
  });

  testWidgets(
    'Drive resumable unanswered chunk stays unknown after its byte budget',
    (tester) async {
      final wire = ResumableStallClient(hangs: true);
      final provider = GoogleDriveProvider(driveApi: drive.DriveApi(wire));
      Object? failure;
      unawaited(
        provider
            .uploadBackupStream(
              fileName: 'backup',
              dataStream: Stream.value(Uint8List(9 * 1024 * 1024)),
              fileSize: 9 * 1024 * 1024,
            )
            .then<void>(
              (_) => fail('Hung chunk must not succeed'),
              onError: (Object e) {
                failure = e;
              },
            ),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 100));
      expect(wire.chunks, 1);
      expect(failure, isNull);
      await tester.pump(const Duration(seconds: 413));
      expect(failure, stallError(BackupErrorType.cloudUploadOutcomeUnknown));
    },
  );

  testWidgets('Drive quota stall is unknown and logs once', (tester) async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final provider = GoogleDriveProvider(
      driveApi: drive.DriveApi(StallDriveClient()),
      transportStallTimeout: stallWindow,
    );
    Object? failure;
    unawaited(
      provider.getStorageQuota().then<void>(
        (_) {},
        onError: (Object error) => failure = error,
      ),
    );
    await tester.pump();
    await tester.pump(stallWindow);
    expect(failure, stallError(BackupErrorType.storageQuotaOutcomeUnknown));
    expect(logs.where((line) => line.contains('timedOut=true')), hasLength(1));
  });

  testWidgets('Drive quota stall cannot approve an upload', (tester) async {
    final provider = GoogleDriveProvider(
      driveApi: drive.DriveApi(StallDriveClient()),
      transportStallTimeout: stallWindow,
    );
    Object? failure;
    bool? enough;
    unawaited(
      provider
          .hasEnoughSpace(1)
          .then<void>(
            (value) => enough = value,
            onError: (Object error) => failure = error,
          ),
    );
    await tester.pump();
    await tester.pump(stallWindow);
    expect(enough, isNull);
    expect(failure, stallError(BackupErrorType.storageQuotaOutcomeUnknown));
  });

  test(
    'Drive ordinary quota error logs failure without unknown outcome',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final provider = GoogleDriveProvider(
        driveApi: drive.DriveApi(
          MockClient((_) async => throw StateError('plain error')),
        ),
      );
      expect(await provider.getStorageQuota(), isNull);
      expect(
        logs.any(
          (line) => line.contains(LogEvents.backupProviderQuotaFailed.id),
        ),
        isTrue,
      );
      expect(
        logs.any(
          (line) => line.contains(
            LogEvents.backupProviderListOutcomeUnknownDegraded.id,
          ),
        ),
        isFalse,
      );
    },
  );

  for (final deleting in [false, true]) {
    test(
      'Drive ordinary mutation error keeps its event deleting=$deleting',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final provider = GoogleDriveProvider(
          driveApi: drive.DriveApi(
            MockClient((request) async {
              if (request.url.queryParameters['q']?.contains('mimeType') ??
                  false) {
                return http.Response(
                  '{"files":[{"id":"folder"}]}',
                  200,
                  headers: {'content-type': 'application/json'},
                );
              }
              throw StateError('plain mutation error');
            }),
          ),
        );
        await expectLater(
          deleting
              ? provider.deleteBackup('backup')
              : provider.uploadBackup(fileName: 'backup', data: Uint8List(1)),
          throwsA(isA<BackupException>()),
        );
        final event = deleting
            ? LogEvents.backupProviderDeleteOutcomeUnknownDegraded
            : LogEvents.backupProviderUploadOutcomeUnknownDegraded;
        expect(logs.where((line) => line.contains(event.id)), hasLength(1));
        expect(
          logs.any(
            (line) => line.contains(
              LogEvents.backupProviderListOutcomeUnknownDegraded.id,
            ),
          ),
          isFalse,
        );
        expect(logs.any((line) => line.contains('timedOut=')), isFalse);
      },
    );
  }

  for (final buffered in [false, true]) {
    testWidgets('SMB slow block completes buffered=$buffered', (tester) async {
      final pool = StallPool();
      final data = Uint8List(2 * 1024 * 1024);
      _configureCompletedUpload(pool, data.length);
      when(
        () => pool.writeFile(any(), data),
      ).thenAnswer((_) => Future<void>.delayed(const Duration(seconds: 100)));
      when(() => pool.streamWrite(any(), any())).thenAnswer((call) async {
        await for (final _
            in call.positionalArguments[1] as Stream<Uint8List>) {
          await Future<void>.delayed(const Duration(seconds: 100));
        }
      });
      when(() => pool.disconnect()).thenAnswer((_) async {});
      final provider = NetworkShareBackupProvider(
        poolFactory: (_) async => pool,
      );
      String? result;
      Object? failure;
      final upload = buffered
          ? provider.uploadBackup(fileName: 'backup', data: data)
          : provider.uploadBackupStream(
              fileName: 'backup',
              dataStream: Stream.value(data),
              fileSize: data.length,
            );
      unawaited(
        upload.then<void>(
          (id) {
            result = id;
          },
          onError: (Object e) {
            failure = e;
          },
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 101));
      expect(failure, isNull);
      expect(result, 'backup');
    });
  }

  testWidgets('Local whole-file write budget allows slow mounted storage', (
    tester,
  ) async {
    final files = StallFiles();
    final data = Uint8List(16 * 1024 * 1024);
    when(() => files.saveBackupFile(data, 'backup')).thenAnswer(
      (_) => Future<File>.delayed(
        const Duration(seconds: 800),
        () => File('backup'),
      ),
    );
    final provider = LocalFileProvider(fileService: files);
    String? result;
    Object? failure;
    unawaited(
      provider
          .uploadBackup(fileName: 'backup', data: data)
          .then<void>(
            (id) {
              result = id;
            },
            onError: (Object e) {
              failure = e;
            },
          ),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 801));
    expect(failure, isNull);
    expect(result, 'backup');
  });

  test('Drive hung upload is bounded and unknown', () async {
    final provider = GoogleDriveProvider(
      driveApi: drive.DriveApi(StallDriveClient()),
      transportStallTimeout: stallWindow,
    );
    final watch = Stopwatch()..start();
    await expectLater(
      provider.uploadBackupStream(
        fileName: 'backup.unboundbackup',
        dataStream: Stream.value([1, 2, 3]),
        fileSize: 3,
      ),
      throwsA(stallError(BackupErrorType.cloudUploadOutcomeUnknown)),
    );
    expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
  });

  test('Drive slow upload stays alive while chunks keep moving', () async {
    final provider = GoogleDriveProvider(
      driveApi: drive.DriveApi(StallDriveClient(progressing: true)),
      transportStallTimeout: stallWindow,
    );
    final watch = Stopwatch()..start();
    final id = await provider.uploadBackupStream(
      fileName: 'backup.unboundbackup',
      dataStream: _slowChunks(),
      fileSize: 6,
    );
    expect(id, 'uploaded');
    expect(watch.elapsed, greaterThan(stallWindow));
  });

  test(
    'Drive replay keeps headers produced when the request is finalized',
    () async {
      final client = GoogleDriveRefreshingAuthClient(
        {},
        _Authorization(),
        [],
        1,
        transportStallTimeout: stallWindow,
        client: MockClient.streaming((request, body) async {
          final contentType = request.headers['content-type'];
          expect(contentType, startsWith('multipart/form-data; boundary='));
          final boundary = contentType!.split('boundary=').last;
          expect(await body.bytesToString(), contains('--$boundary'));
          return http.StreamedResponse(const Stream.empty(), 200);
        }),
      );
      addTearDown(client.close);
      final request = http.MultipartRequest(
        'POST',
        Uri.parse('https://example.test/backup'),
      )..fields['field'] = 'value';
      expect((await client.send(request)).statusCode, 200);
    },
  );

  test('Drive auth client bounds a hung send and a hung retry', () async {
    for (final retry in [false, true]) {
      var sends = 0;
      final client = GoogleDriveRefreshingAuthClient(
        {},
        _Authorization(),
        [],
        1,
        transportStallTimeout: stallWindow,
        client: MockClient.streaming((request, body) async {
          await body.drain<void>();
          if (retry && sends++ == 0) {
            return http.StreamedResponse(const Stream.empty(), 401);
          }
          return Completer<http.StreamedResponse>().future;
        }),
      );
      addTearDown(client.close);
      await expectLater(
        client.send(
          http.Request('GET', Uri.parse('https://example.test/backup')),
        ),
        throwsA(isA<BackupTransportStall>()),
      );
    }
  });

  test('Drive silent refresh stall is auth unknown and retry resets', () async {
    var sends = 0;
    final client = GoogleDriveRefreshingAuthClient(
      {},
      _Authorization(stalls: true),
      [],
      1,
      transportStallTimeout: stallWindow,
      client: MockClient.streaming((request, body) async {
        sends++;
        return http.StreamedResponse(const Stream.empty(), 401);
      }),
    );
    addTearDown(client.close);
    for (var i = 0; i < 2; i++) {
      await expectLater(
        client.send(
          http.Request('GET', Uri.parse('https://example.test/backup')),
        ),
        throwsA(stallError(BackupErrorType.cloudAuthOutcomeUnknown)),
      );
    }
    expect(sends, 2);
  });

  testWidgets('Drive concurrent auth probes are unknown and log a stall once', (
    tester,
  ) async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final provider = GoogleDriveProvider(
      transportStallTimeout: stallWindow,
      googleSignInInitialization: GoogleSignInInitialization.forTesting(
        initialize: ({clientId, serverClientId}) => Completer<void>().future,
      ),
    );
    final failures = <Object>[];
    for (var i = 0; i < 2; i++) {
      unawaited(
        provider.isAuthenticated().then<void>(
          (_) {},
          onError: (Object error) => failures.add(error),
        ),
      );
    }
    await tester.pump();
    await tester.pump(stallWindow);
    expect(failures, hasLength(2));
    for (final failure in failures) {
      expect(failure, stallError(BackupErrorType.cloudAuthOutcomeUnknown));
    }
    expect(logs.where((line) => line.contains('timedOut=true')), hasLength(1));
    expect(
      logs.where((line) => line.contains('event=') && line.contains('.failed')),
      isEmpty,
    );
  });

  testWidgets('Drive passive auth stall is unknown', (tester) async {
    final provider = GoogleDriveProvider(
      transportStallTimeout: stallWindow,
      googleSignInInitialization: GoogleSignInInitialization.forTesting(
        initialize: ({clientId, serverClientId}) => Completer<void>().future,
      ),
    );
    Object? failure;
    bool? authenticated;
    unawaited(
      provider.isAuthenticated().then<void>(
        (value) => authenticated = value,
        onError: (Object error) => failure = error,
      ),
    );
    await tester.pump();
    await tester.pump(stallWindow);
    expect(authenticated, isNull);
    expect(failure, stallError(BackupErrorType.cloudAuthOutcomeUnknown));
  });

  test('Drive auth client bounds a stalled response body', () async {
    final body = StreamController<List<int>>();
    final client = GoogleDriveRefreshingAuthClient(
      {},
      _Authorization(),
      [],
      1,
      transportStallTimeout: stallWindow,
      client: MockClient.streaming(
        (request, stream) async => http.StreamedResponse(body.stream, 200),
      ),
    );
    addTearDown(client.close);
    final response = await client.send(
      http.Request('GET', Uri.parse('https://example.test/backup')),
    );
    await expectLater(
      response.stream.drain<void>(),
      throwsA(isA<BackupTransportStall>()),
    );
    await body.close();
  });

  test('SMB slow stream write stays alive while chunks keep moving', () async {
    final pool = StallPool();
    _configureCompletedUpload(pool, 6);
    when(() => pool.streamWrite(any(), any())).thenAnswer(
      (call) =>
          (call.positionalArguments[1] as Stream<Uint8List>).drain<void>(),
    );
    when(() => pool.disconnect()).thenAnswer((_) async {});
    final provider = NetworkShareBackupProvider(
      poolFactory: (_) async => pool,
      transportStallTimeout: stallWindow,
    );
    final watch = Stopwatch()..start();
    expect(
      await provider.uploadBackupStream(
        fileName: 'backup.unboundbackup',
        dataStream: _slowChunks(),
        fileSize: 6,
      ),
      'backup.unboundbackup',
    );
    expect(watch.elapsed, greaterThan(stallWindow));
  });

  test('SMB hung upload disconnect preserves the confirmed upload', () async {
    final pool = StallPool();
    final data = Uint8List.fromList([1]);
    _configureCompletedUpload(pool, data.length);
    when(() => pool.writeFile(any(), data)).thenAnswer((_) async {});
    when(() => pool.disconnect()).thenAnswer((_) => Completer<void>().future);
    final provider = NetworkShareBackupProvider(
      poolFactory: (_) async => pool,
      transportStallTimeout: stallWindow,
    );
    expect(
      await provider.uploadBackup(fileName: 'backup', data: data),
      'backup',
    );
  });

  test('SMB hung stream write is bounded and unknown', () async {
    final pool = StallPool();
    when(
      () => pool.streamWrite(any(), any()),
    ).thenAnswer((_) => Completer<void>().future);
    when(() => pool.disconnect()).thenAnswer((_) async {});
    final provider = NetworkShareBackupProvider(
      poolFactory: (_) async => pool,
      transportStallTimeout: stallWindow,
    );
    await expectLater(
      provider.uploadBackupStream(
        fileName: 'backup.unboundbackup',
        dataStream: Stream.value([1, 2, 3]),
        fileSize: 3,
      ),
      throwsA(stallError(BackupErrorType.cloudUploadOutcomeUnknown)),
    );
  });

  test('SMB hung listing is bounded and unknown', () async {
    final pool = StallPool();
    when(
      () => pool.listDirectory(any()),
    ).thenAnswer((_) => Completer<List<Smb2DirEntry>>().future);
    when(() => pool.disconnect()).thenAnswer((_) async {});
    final provider = NetworkShareBackupProvider(
      poolFactory: (_) async => pool,
      transportStallTimeout: stallWindow,
    );
    await expectLater(
      provider.listBackups(),
      throwsA(stallError(BackupErrorType.remoteListOutcomeUnknown)),
    );
  });

  testWidgets('SMB connection error during listing is unknown', (tester) async {
    final pool = StallPool();
    when(() => pool.listDirectory(any())).thenThrow(
      const Smb2Exception('connection lost', null, Smb2ErrorType.connection),
    );
    when(() => pool.disconnect()).thenAnswer((_) async {});
    final provider = NetworkShareBackupProvider(poolFactory: (_) async => pool);
    await expectLater(
      provider.listBackups(),
      throwsA(stallError(BackupErrorType.remoteListOutcomeUnknown)),
    );
  });

  testWidgets('SMB connection error during delete is unknown', (tester) async {
    final pool = StallPool();
    when(() => pool.deleteFile(any())).thenThrow(
      const Smb2Exception('connection lost', null, Smb2ErrorType.connection),
    );
    when(() => pool.disconnect()).thenAnswer((_) async {});
    final provider = NetworkShareBackupProvider(poolFactory: (_) async => pool);
    await expectLater(
      provider.deleteBackup('backup'),
      throwsA(stallError(BackupErrorType.remoteDeleteOutcomeUnknown)),
    );
  });

  testWidgets('SMB missing delete target is a known failure', (tester) async {
    final pool = StallPool();
    when(() => pool.deleteFile(any())).thenThrow(
      const Smb2Exception('missing', null, Smb2ErrorType.fileNotFound),
    );
    when(() => pool.disconnect()).thenAnswer((_) async {});
    final provider = NetworkShareBackupProvider(poolFactory: (_) async => pool);
    await expectLater(
      provider.deleteBackup('backup'),
      throwsA(stallError(BackupErrorType.remoteDeleteFailed)),
    );
  });

  testWidgets('SMB lost download is outcome unknown', (tester) async {
    final pool = StallPool();
    when(
      () => pool.streamFile(any(), onProgress: any(named: 'onProgress')),
    ).thenThrow(
      const Smb2Exception('connection lost', null, Smb2ErrorType.connection),
    );
    when(() => pool.disconnect()).thenAnswer((_) async {});
    final provider = NetworkShareBackupProvider(poolFactory: (_) async => pool);
    await expectLater(
      provider.downloadBackup(fileId: 'backup'),
      throwsA(stallError(BackupErrorType.cloudDownloadOutcomeUnknown)),
    );
  });

  testWidgets('SMB quota timeout cannot approve an upload', (tester) async {
    final pool = StallPool();
    when(
      () => pool.statvfs(any()),
    ).thenAnswer((_) => Completer<Never>().future);
    when(() => pool.disconnect()).thenAnswer((_) async {});
    final provider = NetworkShareBackupProvider(
      poolFactory: (_) async => pool,
      transportStallTimeout: stallWindow,
    );
    Object? failure;
    unawaited(
      provider
          .hasEnoughSpace(1)
          .then<void>((_) {}, onError: (Object error) => failure = error),
    );
    await tester.pump();
    await tester.pump(stallWindow);
    expect(failure, stallError(BackupErrorType.storageQuotaOutcomeUnknown));
  });

  test('SMB hung disconnect preserves a successful body', () async {
    final pool = StallPool();
    when(() => pool.listDirectory(any())).thenAnswer((_) async => []);
    when(() => pool.disconnect()).thenAnswer((_) => Completer<void>().future);
    final provider = NetworkShareBackupProvider(
      poolFactory: (_) async => pool,
      transportStallTimeout: stallWindow,
    );
    final watch = Stopwatch()..start();
    expect(await provider.listBackups(), isEmpty);
    expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
  });

  test('Local hung listing is bounded and unknown', () async {
    final files = StallFiles();
    when(
      () => files.listLocalBackups(customPath: any(named: 'customPath')),
    ).thenAnswer((_) => Completer<List<LocalBackupInfo>>().future);
    final provider = LocalFileProvider(
      fileService: files,
      stallTimeout: stallWindow,
    );
    await expectLater(
      provider.listBackups(),
      throwsA(stallError(BackupErrorType.remoteListOutcomeUnknown)),
    );
  });

  test('Local hung write is bounded and unknown', () async {
    final files = StallFiles();
    final data = Uint8List.fromList([1, 2, 3]);
    when(
      () => files.saveBackupFile(data, 'backup.unboundbackup'),
    ).thenAnswer((_) => Completer<Never>().future);
    final provider = LocalFileProvider(
      fileService: files,
      stallTimeout: stallWindow,
    );
    await expectLater(
      provider.uploadBackup(fileName: 'backup.unboundbackup', data: data),
      throwsA(stallError(BackupErrorType.cloudUploadOutcomeUnknown)),
    );
  });
}

class ResumableStallClient extends http.BaseClient {
  ResumableStallClient({
    this.hangs = false,
    this.delay = const Duration(seconds: 100),
  });
  final Duration delay;
  final bool hangs;
  int chunks = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.queryParameters['q']?.contains('mimeType') ?? false) {
      return http.StreamedResponse(
        Stream.value(utf8.encode('{"files":[{"id":"folder"}]}')),
        200,
        headers: {'content-type': 'application/json'},
      );
    }
    await request.finalize().drain<void>();
    if (request.url.queryParameters['uploadType'] == 'resumable') {
      return http.StreamedResponse(
        const Stream.empty(),
        200,
        headers: {'location': 'https://example.test/session'},
      );
    }
    expectSync(request.method, 'PUT');
    expectSync(request.headers['content-range'], startsWith('bytes '));
    chunks++;
    if (hangs) return Completer<http.StreamedResponse>().future;
    // 8 MiB per 100 seconds is ~82 KiB/s: below the old false-stall floor.
    await Future<void>.delayed(delay);
    final range = request.headers['content-range']!;
    final parts = RegExp(r'bytes (\d+)-(\d+)/(\d+)').firstMatch(range)!;
    final last = int.parse(parts[2]!) + 1 == int.parse(parts[3]!);
    return http.StreamedResponse(
      last
          ? Stream.value(utf8.encode('{"id":"uploaded"}'))
          : const Stream.empty(),
      last ? 200 : 308,
      headers: {'content-type': 'application/json'},
    );
  }
}
