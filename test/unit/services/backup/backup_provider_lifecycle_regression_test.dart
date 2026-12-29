// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:aws_common/aws_common.dart';
import 'package:dart_smb2/dart_smb2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/backup/backup_storage_capacity.dart';
import 'package:unboundchat/services/backup/cloud_providers/google_drive_provider.dart';
import 'package:unboundchat/services/backup/cloud_providers/network_share_provider.dart';
import 'package:unboundchat/services/backup/cloud_providers/s3_backup_provider.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';

import '../../../helpers/fake_google_sign_in_port.dart';
import '../../../helpers/service_failure_logs.dart';
import 'provider_transport_stall_test.dart' show StallPool;

class _LoopbackHttpOverrides extends HttpOverrides {}

class _DelayedS3Upload extends S3BackupProvider {
  final entered = Completer<void>();
  final release = Completer<void>();
  File? source;
  bool fail = false;

  @override
  Future<String> uploadBackupFile({
    required String fileName,
    required File file,
    void Function(int uploaded, int total)? onProgress,
  }) async {
    source = file;
    entered.complete();
    await release.future;
    expect(await file.readAsBytes(), [1, 2, 3]);
    if (fail) {
      throw const BackupException(
        'injected',
        BackupErrorType.cloudUploadFailed,
      );
    }
    return 'uploaded';
  }
}

class _MemoryStorage extends SecureStorageService {
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async => values[key] = value;
  @override
  Future<void> delete(String key) async => values.remove(key);
}

class _OwnedTransport extends http.BaseClient {
  int closes = 0;
  final entered = Completer<void>();
  final reply = Completer<http.StreamedResponse>();
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    entered.complete();
    return reply.future;
  }

  @override
  void close() {
    closes++;
    if (entered.isCompleted && !reply.isCompleted) {
      reply.completeError(http.ClientException('transport retired'));
    }
  }
}

Matcher _error(BackupErrorType type) =>
    isA<BackupException>().having((e) => e.type, 'type', type);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const smbConfig = NetworkShareBackupConfig(
    host: ' test-host ',
    share: ' test-share ',
    remotePath: '',
  );
  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    Directory('build/test-tmp').createSync(recursive: true);
    SharedPreferences.setMockInitialValues({
      NetworkShareBackupConfig.prefsKey: jsonEncode(smbConfig.toJson()),
      S3BackupConfig.prefsKey: jsonEncode(
        const S3BackupConfig(
          endpoint: 'https://s3.example.test',
          bucket: 'bucket',
          region: 'region',
        ).toJson(),
      ),
    });
  });

  for (final streamed in [false, true]) {
    for (final fail in [false, true]) {
      test(
        'S3 adapter streamed=$streamed fail=$fail owns source until settlement',
        () async {
          final provider = _DelayedS3Upload()..fail = fail;
          final upload = streamed
              ? provider.uploadBackupStream(
                  fileName: 'backup',
                  dataStream: Stream.value([1, 2, 3]),
                  fileSize: 3,
                )
              : provider.uploadBackup(
                  fileName: 'backup',
                  data: Uint8List.fromList([1, 2, 3]),
                );
          final settled = expectLater(
            upload,
            fail
                ? throwsA(_error(BackupErrorType.cloudUploadFailed))
                : completion('uploaded'),
          );
          await provider.entered.future;
          // Give the adapter's asynchronous directory deletion a chance to finish
          // while the upload is deliberately suspended before its first read.
          await Future<void>.delayed(const Duration(milliseconds: 80));
          provider.release.complete();
          await settled;
          expect(await provider.source!.parent.exists(), isFalse);
        },
      );
    }
  }

  for (final password in [' secret ', '   ']) {
    test(
      'SMB preserves exact password through save and credential reuse ${password.length}',
      () async {
        final storage = _MemoryStorage();
        final provider = NetworkShareBackupProvider(secureStorage: storage);
        await provider.saveConfig(
          config: smbConfig,
          credentials: NetworkShareCredentials(
            domain: ' domain ',
            username: ' user ',
            password: password,
          ),
        );
        expect((await provider.getCredentials()).password, password);
        expect((await provider.getCredentials()).domain, 'domain');
        expect((await provider.getCredentials()).username, 'user');
        await provider.saveConfig(
          config: smbConfig,
          credentials: const NetworkShareCredentials(password: ''),
          preserveExistingCredentials: true,
        );
        expect((await provider.getCredentials()).password, password);
        await provider.saveConfig(
          config: smbConfig,
          credentials: const NetworkShareCredentials(password: ' replacement '),
          preserveExistingCredentials: true,
        );
        expect((await provider.getCredentials()).password, ' replacement ');
        await provider.saveConfig(
          config: smbConfig,
          credentials: const NetworkShareCredentials(),
        );
        expect((await provider.getCredentials()).password, isNull);
      },
    );

    test('SMB passes exact password to connector ${password.length}', () async {
      final pool = StallPool();
      when(() => pool.listDirectory(any())).thenAnswer((_) async => []);
      when(() => pool.disconnect()).thenAnswer((_) async {});
      final storage = _MemoryStorage();
      storage.values[NetworkShareBackupConfig.passwordKey] = password;
      storage.values[NetworkShareBackupConfig.domainKey] = ' domain ';
      storage.values[NetworkShareBackupConfig.usernameKey] = ' user ';
      final passwords = <String?>[];
      final provider = NetworkShareBackupProvider(
        secureStorage: storage,
        connect:
            ({
              required host,
              required share,
              required user,
              required password,
              required domain,
              required workers,
              required timeoutSeconds,
              required signing,
              required seal,
              required version,
            }) async {
              expect(host, 'test-host');
              expect(share, 'test-share');
              expect(domain, 'domain');
              expect(user, 'user');
              expect(workers, 2);
              passwords.add(password);
              return pool;
            },
      );
      await provider.testConnection();
      await provider.testConnection(
        config: smbConfig,
        credentials: const NetworkShareCredentials(password: ''),
        preserveExistingCredentials: true,
      );
      await provider.testConnection(
        config: smbConfig,
        credentials: NetworkShareCredentials(password: password),
        preserveExistingCredentials: true,
      );
      expect(passwords, [password, password, password]);
    });
  }

  for (final operation in ['list', 'upload', 'download']) {
    test(
      'SMB disconnects late successful $operation connection after unknown outcome',
      () async {
        final lines = captureServiceFailureLogs();
        final connection = Completer<Smb2Pool>();
        final disconnected = Completer<void>();
        final pool = StallPool();
        when(
          () => pool.disconnect(),
        ).thenAnswer((_) async => disconnected.complete());
        final provider = NetworkShareBackupProvider(
          poolFactory: (_) => connection.future,
          transportStallTimeout: const Duration(milliseconds: 30),
        );
        final outcome = switch (operation) {
          'upload' => BackupErrorType.cloudUploadOutcomeUnknown,
          'download' => BackupErrorType.cloudDownloadOutcomeUnknown,
          _ => BackupErrorType.remoteListOutcomeUnknown,
        };
        await expectLater(switch (operation) {
          'upload' => provider.uploadBackup(
            fileName: 'backup',
            data: Uint8List(1),
          ),
          'download' => provider.downloadBackupStream(fileId: 'backup'),
          _ => provider.listBackups(),
        }, throwsA(_error(outcome)));
        connection.complete(pool);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(disconnected.isCompleted, isTrue);
        verify(() => pool.disconnect()).called(1);
        expect(
          lines.any(
            (line) =>
                line.contains('timedOut=true') && line.contains('errorCode='),
          ),
          isTrue,
        );
      },
    );
  }

  for (final method in ['PUT', 'DELETE']) {
    for (final status in [200, 403, 503]) {
      test(
        'S3 $method status=$status releases a never-ending response',
        () async {
          var cancelled = false;
          var bodyCancelled = false;
          final response = AWSStreamedHttpResponse(
            statusCode: status,
            body: Stream<List<int>>.multi((controller) {
              controller.onCancel = () => bodyCancelled = true;
              controller.add(List<int>.filled(65536, 1));
              // Deliberately never completes after sending its first block.
            }),
          );
          final operation = AWSHttpOperation<AWSBaseHttpResponse>(
            CancelableOperation.fromValue(response),
            requestProgress: const Stream.empty(),
            responseProgress: const Stream.empty(),
            onCancel: () => cancelled = true,
          );
          final provider = S3BackupProvider(signedResponse: (_) => operation);
          final root = await Directory(
            'build/test-tmp',
          ).createTemp('s3-response-');
          addTearDown(() => root.delete(recursive: true));
          final file = File('${root.path}/source')..writeAsBytesSync([1]);
          final result = method == 'PUT'
              ? provider.uploadBackupFile(fileName: 'backup', file: file)
              : provider.deleteBackup('backup');
          if (status == 200) {
            await result;
          } else {
            await expectLater(
              result,
              throwsA(
                _error(
                  method == 'PUT'
                      ? (status == 403
                            ? BackupErrorType.cloudUploadFailed
                            : BackupErrorType.cloudUploadOutcomeUnknown)
                      : (status == 403
                            ? BackupErrorType.remoteDeleteFailed
                            : BackupErrorType.remoteDeleteOutcomeUnknown),
                ),
              ),
            );
          }
          expect(cancelled, isTrue);
          expect(bodyCancelled, isTrue);
        },
      );
    }
  }

  for (final reset in ['signOut', 'signIn', 'binding']) {
    test('Drive closes its owned client on $reset', () async {
      final port = FakeGoogleSignInPort();
      addTearDown(port.events.close);
      final transports = <_OwnedTransport>[];
      await http.runWithClient(
        () async {
          final provider = GoogleDriveProvider(googleSignInPort: port);
          expect((await provider.signIn()).success, isTrue);
          final old = transports.single;
          if (reset == 'signOut') {
            await provider.signOut();
          } else if (reset == 'signIn') {
            expect((await provider.signIn()).success, isTrue);
          } else {
            final prefs = await SharedPreferences.getInstance();
            await prefs.remove('google_drive_active_authorization_v1');
            expect(await provider.isAuthenticated(), isFalse);
          }
          expect(old.closes, 1);
          await provider.signOut();
          expect(
            transports.every((transport) => transport.closes == 1),
            isTrue,
          );
        },
        () {
          final transport = _OwnedTransport();
          transports.add(transport);
          return transport;
        },
      );
    });
  }

  test(
    'Drive reset aborts active transfer with logged unknown outcome',
    () async {
      final lines = captureServiceFailureLogs();
      final port = FakeGoogleSignInPort();
      addTearDown(port.events.close);
      final transport = _OwnedTransport();
      await http.runWithClient(() async {
        final provider = GoogleDriveProvider(
          googleSignInPort: port,
          transportStallTimeout: const Duration(milliseconds: 100),
        );
        expect((await provider.signIn()).success, isTrue);
        final transfer = expectLater(
          provider.downloadBackup(fileId: 'backup'),
          throwsA(_error(BackupErrorType.cloudDownloadOutcomeUnknown)),
        );
        await transport.entered.future;
        await provider.signOut();
        await transfer;
        expect(transport.closes, 1);
        expect(
          lines.any(
            (line) => line.contains(
              'event=${LogEvents.backupProviderDownloadOutcomeUnknownDegraded.id}',
            ),
          ),
          isTrue,
        );
      }, () => transport);
    },
  );

  for (final method in ['PUT', 'DELETE']) {
    test('S3 $method releases the real AWS transport after headers', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final finished = Completer<void>();
      final serving = server.first.then((request) async {
        await request.drain<void>();
        request.response
          ..statusCode = 200
          ..contentLength = 1024 * 1024
          ..add([1]);
        await request.response.flush();
        // Deliberately keep the body incomplete. Cancellation must close it.
        finished.complete();
      });
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        S3BackupConfig.prefsKey,
        jsonEncode(
          S3BackupConfig(
            endpoint: 'http://127.0.0.1:${server.port}',
            bucket: 'bucket',
            region: 'region',
            allowInsecureHttp: true,
          ).toJson(),
        ),
      );
      final provider = S3BackupProvider(
        signedResponse: (request) => HttpOverrides.runWithHttpOverrides(
          () => request.send(),
          _LoopbackHttpOverrides(),
        ),
        transportStallTimeout: const Duration(seconds: 1),
      );
      final root = await Directory('build/test-tmp').createTemp('s3-wire-');
      addTearDown(() => root.delete(recursive: true));
      final file = File('${root.path}/source')..writeAsBytesSync([1]);
      if (method == 'PUT') {
        expect(
          await provider.uploadBackupFile(fileName: 'backup', file: file),
          isNotEmpty,
        );
      } else {
        await provider.deleteBackup('backup');
      }
      await finished.future;
      await serving;
    });
  }

  test('Drive concurrent initialization owns only one new client', () async {
    final port = FakeGoogleSignInPort();
    addTearDown(port.events.close);
    final transports = <_OwnedTransport>[];
    await http.runWithClient(
      () async {
        final provider = GoogleDriveProvider(googleSignInPort: port);
        expect((await provider.signIn()).success, isTrue);
        final headers = Completer<Map<String, String>?>();
        port.headersReply = headers.future;
        final signingIn = provider.signIn();
        while (port.headerRequests.length < 2) {
          await Future<void>.delayed(Duration.zero);
        }
        final checking = provider.isAuthenticated();
        while (port.headerRequests.length < 3) {
          await Future<void>.delayed(Duration.zero);
        }
        headers.complete(port.headers);
        expect((await signingIn).success, isTrue);
        expect(await checking, isTrue);
        await provider.signOut();
        expect(transports, hasLength(2));
        expect(transports.every((client) => client.closes == 1), isTrue);
      },
      () {
        final transport = _OwnedTransport();
        transports.add(transport);
        return transport;
      },
    );
  });

  for (final stalls in [false, true]) {
    for (final status in [200, 403]) {
      test(
        'S3 cleanup stalls=$stalls preserves status=$status and logs debt',
        () async {
          final lines = captureServiceFailureLogs();
          final operation = AWSHttpOperation<AWSBaseHttpResponse>(
            CancelableOperation.fromValue(
              AWSStreamedHttpResponse(
                statusCode: status,
                body: const Stream.empty(),
              ),
            ),
            requestProgress: const Stream.empty(),
            responseProgress: const Stream.empty(),
            onCancel: () => stalls
                ? Completer<void>().future
                : Future<void>.error(StateError('injected cleanup failure')),
          );
          final provider = S3BackupProvider(
            signedResponse: (_) => operation,
            transportStallTimeout: const Duration(milliseconds: 30),
          );
          final result = provider.deleteBackup('backup');
          if (status == 200) {
            await result;
          } else {
            await expectLater(
              result,
              throwsA(_error(BackupErrorType.remoteDeleteFailed)),
            );
          }
          expect(
            lines.any(
              (line) => line.contains(
                'event=${stalls ? LogEvents.backupAsyncOperationTimedOut.id : LogEvents.backupRemoteDisconnectFailed.id}',
              ),
            ),
            isTrue,
          );
          expect(
            lines.any(
              (line) =>
                  line.contains('errorCode=') &&
                  (stalls
                      ? line.contains('timedOut=true')
                      : line.contains(
                          'event=${LogEvents.backupAsyncOperationDegraded.id}',
                        )),
            ),
            isTrue,
          );
        },
      );
    }
  }

  test(
    'Drive sign-out during authorization cannot recreate a retired client',
    () async {
      final lines = captureServiceFailureLogs();
      final port = FakeGoogleSignInPort();
      addTearDown(port.events.close);
      final headers = Completer<Map<String, String>?>();
      port.headersReply = headers.future;
      final transports = <_OwnedTransport>[];
      await http.runWithClient(
        () async {
          final provider = GoogleDriveProvider(googleSignInPort: port);
          final signingIn = provider.signIn();
          while (!port.calls.contains('headers')) {
            await Future<void>.delayed(Duration.zero);
          }
          await provider.signOut();
          headers.complete(port.headers);
          expect((await signingIn).success, isFalse);
          expect(transports, isEmpty);
          expect(
            lines.any(
              (line) => line.contains(
                'event=${LogEvents.backupProviderApiBlocked.id}',
              ),
            ),
            isTrue,
          );
        },
        () {
          final transport = _OwnedTransport();
          transports.add(transport);
          return transport;
        },
      );
    },
  );

  test(
    'typed capacity preflight stays insufficient storage through Save as classifier',
    () async {
      final root = await Directory(
        'build/test-tmp',
      ).createTemp('capacity-typed-');
      addTearDown(() => root.delete(recursive: true));
      Object? admissionError;
      try {
        await BackupStorageCapacity.require(
          root,
          1,
          availableBytes: (_) async => 0,
        );
      } on BackupException catch (error) {
        admissionError = error;
      }
      expect(admissionError, _error(BackupErrorType.insufficientStorage));
      expect(
        BackupStorageCapacity.errorType(
          admissionError!,
          BackupErrorType.fileAccessDenied,
        ),
        BackupErrorType.insufficientStorage,
      );
      expect(
        BackupStorageCapacity.errorType(
          BackupException(
            'nested',
            BackupErrorType.fileAccessDenied,
            admissionError,
          ),
          BackupErrorType.fileAccessDenied,
        ),
        BackupErrorType.insufficientStorage,
      );
    },
  );
}
