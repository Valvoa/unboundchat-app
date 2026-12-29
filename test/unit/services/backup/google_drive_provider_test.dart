// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:unbound_platform/unbound_platform.dart';
// ignore: depend_on_referenced_packages
import 'package:google_sign_in_platform_interface/google_sign_in_platform_interface.dart';
import 'package:googleapis/drive/v3.dart' as drive;
import 'package:http/http.dart' as http;
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/backup/backup_file_service.dart';
import 'package:unboundchat/services/backup/backup_blob.dart';
import 'package:unboundchat/services/backup/cloud_providers/google_drive_provider.dart';

class _FakeGoogleSignInPlatform extends GoogleSignInPlatform
    with MockPlatformInterfaceMixin {
  GoogleSignInUserData user = const GoogleSignInUserData(
    email: 'user@example.test',
    id: 'google-user-1',
    displayName: 'Test User',
    photoUrl: 'https://example.test/avatar.png',
  );

  int attemptLightweightCalls = 0;
  int authenticateCalls = 0;
  int disconnectCalls = 0;

  ClientAuthorizationTokenData? silentAuthorization;
  ClientAuthorizationTokenData? promptedAuthorization;
  final authenticateParams = <AuthenticateParameters>[];
  Completer<AuthenticationResults>? authenticateCompleter;
  Completer<void>? disconnectCompleter;
  Completer<ClientAuthorizationTokenData?>? authorizationCompleter;
  final authorizationRequests = <AuthorizationRequestDetails>[];

  @override
  Future<void> init(InitParameters params) async {}

  @override
  Future<AuthenticationResults?> attemptLightweightAuthentication(
    AttemptLightweightAuthenticationParameters params,
  ) async {
    attemptLightweightCalls++;
    return null;
  }

  @override
  bool supportsAuthenticate() => true;

  @override
  Future<AuthenticationResults> authenticate(
    AuthenticateParameters params,
  ) async {
    authenticateCalls++;
    authenticateParams.add(params);
    final result = AuthenticationResults(
      user: user,
      authenticationTokens: const AuthenticationTokenData(idToken: 'id-token'),
    );
    return authenticateCompleter?.future ?? result;
  }

  @override
  bool authorizationRequiresUserInteraction() => true;

  @override
  Future<ClientAuthorizationTokenData?> clientAuthorizationTokensForScopes(
    ClientAuthorizationTokensForScopesParameters params,
  ) async {
    authorizationRequests.add(params.request);
    if (authorizationCompleter != null) {
      return authorizationCompleter!.future;
    }
    if (params.request.promptIfUnauthorized) {
      return promptedAuthorization ?? silentAuthorization;
    }
    return silentAuthorization;
  }

  @override
  Future<ServerAuthorizationTokenData?> serverAuthorizationTokensForScopes(
    ServerAuthorizationTokensForScopesParameters params,
  ) async {
    return null;
  }

  @override
  Future<void> clearAuthorizationToken(
    ClearAuthorizationTokenParams params,
  ) async {}

  @override
  Future<void> signOut(SignOutParams params) async {}

  @override
  Future<void> disconnect(DisconnectParams params) async {
    disconnectCalls++;
    await disconnectCompleter?.future;
  }
}

class _DriveDownloadClient extends http.BaseClient {
  _DriveDownloadClient({
    required this.metadataSize,
    required this.chunks,
    this.mediaLength,
  });

  final String? metadataSize;
  final List<List<int>> chunks;
  final int? mediaLength;
  var mediaRequests = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.queryParameters['alt'] == 'media') {
      mediaRequests++;
      return http.StreamedResponse(
        Stream<List<int>>.fromIterable(chunks),
        200,
        headers: {
          'content-type': 'application/octet-stream',
          if (mediaLength != null) 'content-length': '$mediaLength',
        },
      );
    }
    final body = utf8.encode(
      jsonEncode({if (metadataSize != null) 'size': metadataSize}),
    );
    return http.StreamedResponse(
      Stream<List<int>>.value(body),
      200,
      contentLength: body.length,
      headers: {'content-type': 'application/json; charset=utf-8'},
    );
  }
}

class _ResumableDriveClient extends http.BaseClient {
  final requests = <Uri>[];
  final requestBodies = <List<int>>[];

  http.StreamedResponse _json(Object body) {
    final bytes = utf8.encode(jsonEncode(body));
    return http.StreamedResponse(
      Stream.value(bytes),
      200,
      contentLength: bytes.length,
      headers: {'content-type': 'application/json; charset=utf-8'},
    );
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests.add(request.url);
    requestBodies.add(await request.finalize().toBytes());

    if (request.method == 'GET' &&
        request.url.path.endsWith('/drive/v3/files')) {
      return _json({
        'files': [
          {'id': 'backup-folder', 'name': 'UnboundChat Backups'},
        ],
      });
    }
    if (request.method == 'POST' &&
        request.url.queryParameters['uploadType'] == 'resumable') {
      return http.StreamedResponse(
        const Stream.empty(),
        200,
        headers: {'location': 'https://upload.example.test/resumable-session'},
      );
    }
    if (request.method == 'PUT' && request.url.host == 'upload.example.test') {
      return _json({'id': 'uploaded-backup'});
    }
    throw StateError(
      'Unexpected Drive request: ${request.method} ${request.url}',
    );
  }
}

class _RetryingBodyClient extends http.BaseClient {
  final bodies = <List<int>>[];
  final authorizations = <String?>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    authorizations.add(request.headers['authorization']);
    bodies.add(await request.finalize().toBytes());
    return http.StreamedResponse(
      const Stream.empty(),
      bodies.length == 1 ? 401 : 200,
    );
  }
}

class _DriveMutationFailureClient extends http.BaseClient {
  _DriveMutationFailureClient({required this.failUpload});

  final bool failUpload;
  var issuedMutationRequests = 0;

  http.StreamedResponse _json(Object body) {
    final bytes = utf8.encode(jsonEncode(body));
    return http.StreamedResponse(
      Stream.value(bytes),
      200,
      contentLength: bytes.length,
      headers: {'content-type': 'application/json; charset=utf-8'},
    );
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.method == 'GET' &&
        request.url.path.endsWith('/drive/v3/files')) {
      return _json({
        'files': [
          {'id': 'backup-folder', 'name': 'UnboundChat Backups'},
        ],
      });
    }
    if ((failUpload && request.method == 'POST') ||
        (!failUpload && request.method == 'DELETE')) {
      issuedMutationRequests++;
      throw http.ClientException('simulated lost mutation response');
    }
    throw StateError(
      'Unexpected Drive request: ${request.method} ${request.url}',
    );
  }
}

class _DriveListingClient extends http.BaseClient {
  _DriveListingClient({this.alwaysTruncated = false});

  final bool alwaysTruncated;
  final pageTokens = <String?>[];

  http.StreamedResponse _json(Object body) {
    final bytes = utf8.encode(jsonEncode(body));
    return http.StreamedResponse(
      Stream.value(bytes),
      200,
      contentLength: bytes.length,
      headers: {'content-type': 'application/json; charset=utf-8'},
    );
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final query = request.url.queryParameters['q'] ?? '';
    if (query.contains("mimeType = 'application/vnd.google-apps.folder'")) {
      return _json({
        'files': [
          {'id': 'backup-folder', 'name': 'UnboundChat Backups'},
        ],
      });
    }

    final pageToken = request.url.queryParameters['pageToken'];
    pageTokens.add(pageToken);
    final pageNumber = pageTokens.length;
    return _json({
      'files': [
        {
          'id': 'backup-$pageNumber',
          'name': 'backup-$pageNumber.unboundbackup',
          'createdTime': '2026-07-${30 - pageNumber}T12:00:00.000Z',
          'size': '$pageNumber',
        },
      ],
      if (alwaysTruncated || pageToken == null)
        'nextPageToken': 'page-${pageNumber + 1}',
    });
  }
}

class _RefreshingAuthorization implements GoogleAuthorizationClient {
  @override
  Future<void> clearAuthorizationToken({required String accessToken}) async =>
      throw StateError('Drive transport must not revoke tokens');

  @override
  Future<Map<String, String>?> authorizationHeaders(
    List<String> scopes, {
    required bool promptIfNecessary,
  }) async {
    return const {'authorization': 'Bearer refreshed'};
  }
}

void main() {
  late _FakeGoogleSignInPlatform fakePlatform;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    fakePlatform = _FakeGoogleSignInPlatform();
    GoogleSignInPlatform.instance = fakePlatform;
  });

  test(
    'passive auth uses a silent token only for its active binding',
    () async {
      fakePlatform.promptedAuthorization = const ClientAuthorizationTokenData(
        accessToken: 'prompted-token',
      );
      fakePlatform.silentAuthorization = const ClientAuthorizationTokenData(
        accessToken: 'silent-token',
      );
      await GoogleDriveProvider().signIn();
      fakePlatform.authorizationRequests.clear();
      fakePlatform.authenticateCalls = 0;
      final provider = GoogleDriveProvider();

      final result = await provider.isAuthenticated();

      expect(result, isTrue);
      expect(fakePlatform.attemptLightweightCalls, 0);
      expect(fakePlatform.authenticateCalls, 0);
      expect(fakePlatform.authorizationRequests, hasLength(1));
      expect(
        fakePlatform.authorizationRequests.single.promptIfUnauthorized,
        isFalse,
      );
    },
  );

  test(
    'passive auth returns false when a bound silent token is unavailable',
    () async {
      fakePlatform.promptedAuthorization = const ClientAuthorizationTokenData(
        accessToken: 'prompted-token',
      );
      await GoogleDriveProvider().signIn();
      fakePlatform.promptedAuthorization = null;
      fakePlatform.authorizationRequests.clear();
      final provider = GoogleDriveProvider();

      final result = await provider.isAuthenticated();

      expect(result, isFalse);
      expect(fakePlatform.attemptLightweightCalls, 0);
      expect(fakePlatform.authenticateCalls, 1);
      expect(fakePlatform.authorizationRequests, hasLength(1));
      expect(
        fakePlatform.authorizationRequests.single.promptIfUnauthorized,
        isFalse,
      );
    },
  );

  test('interactive sign in passes Drive scope hint and caches user', () async {
    fakePlatform.promptedAuthorization = const ClientAuthorizationTokenData(
      accessToken: 'prompted-token',
    );
    final provider = GoogleDriveProvider();

    final result = await provider.signIn();

    expect(result.success, isTrue);
    expect(fakePlatform.authenticateCalls, 1);
    expect(
      fakePlatform.authenticateParams.single.scopeHint,
      contains(drive.DriveApi.driveFileScope),
    );
    expect(
      fakePlatform.authorizationRequests.map((r) => r.promptIfUnauthorized),
      [false, false, true],
    );

    final cachedUser = await provider.getCachedUserInfo();
    expect(cachedUser?.email, 'user@example.test');
    expect(cachedUser?.displayName, 'Test User');
  });

  test('A to B blocks singleton reuse until B explicitly authorizes', () async {
    final identityA = LocalDataIdentity.authenticated('supabase-user-a');
    final identityB = LocalDataIdentity.authenticated('supabase-user-b');
    fakePlatform.promptedAuthorization = const ClientAuthorizationTokenData(
      accessToken: 'prompted-token',
    );
    fakePlatform.silentAuthorization = const ClientAuthorizationTokenData(
      accessToken: 'silent-token',
    );
    final providerA = GoogleDriveProvider(identity: identityA);
    expect((await providerA.signIn()).success, isTrue);
    final requestsAfterA = fakePlatform.authorizationRequests.length;

    final providerB = GoogleDriveProvider(identity: identityB);
    expect(await providerB.isAuthenticated(), isFalse);
    expect(fakePlatform.authorizationRequests, hasLength(requestsAfterA));

    expect((await providerB.signIn()).success, isTrue);
    expect(fakePlatform.authenticateCalls, 2);
    expect((await providerB.getCachedUserInfo())?.email, 'user@example.test');
    await expectLater(
      providerA.getStorageQuota(),
      throwsA(
        isA<BackupException>().having(
          (error) => error.type,
          'type',
          BackupErrorType.cloudAuthFailed,
        ),
      ),
    );

    final freshProviderA = GoogleDriveProvider(identity: identityA);
    expect(await freshProviderA.isAuthenticated(), isFalse);
  });

  test(
    'same Google account stays partitioned into separate remote folders',
    () async {
      final identityA = LocalDataIdentity.authenticated('raw-local-user-a');
      final identityB = LocalDataIdentity.authenticated('raw-local-user-b');
      fakePlatform.promptedAuthorization = const ClientAuthorizationTokenData(
        accessToken: 'prompted-token',
      );
      fakePlatform.silentAuthorization = const ClientAuthorizationTokenData(
        accessToken: 'silent-token',
      );
      final providerA = GoogleDriveProvider(identity: identityA);
      final providerB = GoogleDriveProvider(identity: identityB);

      expect((await providerA.signIn()).success, isTrue);
      expect((await providerB.signIn()).success, isTrue);

      expect(providerA.backupFolderName, isNot(providerB.backupFolderName));
      expect(providerA.backupFolderName, contains(identityA.namespace!));
      expect(providerB.backupFolderName, contains(identityB.namespace!));
      expect(providerA.backupFolderName, isNot(contains('raw-local-user-a')));
      expect(providerB.backupFolderName, isNot(contains('raw-local-user-b')));
      final prefs = await SharedPreferences.getInstance();
      final persisted = prefs
          .getKeys()
          .map((key) => '$key=${prefs.get(key)}')
          .join('\n');
      expect(persisted, isNot(contains('raw-local-user-a')));
      expect(persisted, isNot(contains('raw-local-user-b')));
      expect(persisted, isNot(contains('google-user-1')));
    },
  );

  test(
    'stale interactive auth cannot overwrite the active partition binding',
    () async {
      final identityA = LocalDataIdentity.authenticated('stale-auth-a');
      final identityB = LocalDataIdentity.authenticated('active-auth-b');
      var activeIdentity = identityA;
      final pendingAuth = Completer<AuthenticationResults>();
      fakePlatform.authenticateCompleter = pendingAuth;
      final prefs = await SharedPreferences.getInstance();
      final activeBinding = jsonEncode({
        'identity': identityB.namespace,
        'account': 'existing-account-b',
      });
      await prefs.setString(
        localDataPreferenceKey(identityB, 'google_drive_backup_account_v1'),
        'existing-account-b',
      );
      await prefs.setString(
        'google_drive_active_authorization_v1',
        activeBinding,
      );
      final provider = GoogleDriveProvider(
        identity: identityA,
        activeIdentity: () => activeIdentity,
      );

      final signIn = provider.signIn();
      await Future<void>.delayed(Duration.zero);
      expect(fakePlatform.authenticateCalls, 1);
      activeIdentity = identityB;
      pendingAuth.complete(
        AuthenticationResults(
          user: fakePlatform.user,
          authenticationTokens: const AuthenticationTokenData(
            idToken: 'id-token',
          ),
        ),
      );

      final result = await signIn;
      expect(result.success, isFalse);
      expect(
        prefs.getString('google_drive_active_authorization_v1'),
        activeBinding,
      );
      expect(
        prefs.getString(
          localDataPreferenceKey(identityA, 'google_drive_backup_account_v1'),
        ),
        isNull,
      );
      expect(await provider.getCachedUserInfo(), isNull);
    },
  );

  test(
    'Drive download accepts exact metadata boundary and reports progress',
    () async {
      final client = _DriveDownloadClient(
        metadataSize: '3',
        mediaLength: 3,
        chunks: const [
          [1],
          [2, 3],
        ],
      );
      final provider = GoogleDriveProvider(driveApi: drive.DriveApi(client));
      expect((await provider.signIn()).success, isTrue);
      final progress = <(int, int)>[];

      final data = await provider.downloadBackup(
        fileId: 'backup-id',
        onProgress: (downloaded, total) => progress.add((downloaded, total)),
      );

      expect(data, [1, 2, 3]);
      expect(progress, [(1, 3), (3, 3)]);
    },
  );

  test(
    'large Drive backup uses the package resumable upload protocol',
    () async {
      final client = _ResumableDriveClient();
      final provider = GoogleDriveProvider(
        driveApi: drive.DriveApi(client),
        resumableUploadThresholdBytes: 1,
        resumableUploadChunkBytes: 256 * 1024,
      );
      expect((await provider.signIn()).success, isTrue);

      final id = await provider.uploadBackupStream(
        fileName: 'large.unboundbackup',
        dataStream: Stream.value(const [1, 2, 3, 4]),
        fileSize: 4,
      );

      expect(id, 'uploaded-backup');
      expect(
        client.requests.where(
          (uri) => uri.queryParameters['uploadType'] == 'resumable',
        ),
        hasLength(1),
      );
      final chunkIndex = client.requests.indexWhere(
        (uri) => uri.host == 'upload.example.test',
      );
      expect(chunkIndex, greaterThanOrEqualTo(0));
      expect(client.requestBodies[chunkIndex], [1, 2, 3, 4]);
    },
  );

  test(
    'Drive upload transport failure after create has unknown outcome',
    () async {
      final client = _DriveMutationFailureClient(failUpload: true);
      final provider = GoogleDriveProvider(driveApi: drive.DriveApi(client));
      expect((await provider.signIn()).success, isTrue);

      await expectLater(
        provider.uploadBackup(
          fileName: 'backup.unboundbackup',
          data: Uint8List.fromList(const [1, 2, 3]),
        ),
        throwsA(
          isA<BackupException>().having(
            (error) => error.type,
            'type',
            BackupErrorType.cloudUploadOutcomeUnknown,
          ),
        ),
      );

      expect(client.issuedMutationRequests, 1);
    },
  );

  test(
    'Drive delete transport failure after request has unknown outcome',
    () async {
      final client = _DriveMutationFailureClient(failUpload: false);
      final provider = GoogleDriveProvider(driveApi: drive.DriveApi(client));
      expect((await provider.signIn()).success, isTrue);

      await expectLater(
        provider.deleteBackup('backup-id'),
        throwsA(
          isA<BackupException>().having(
            (error) => error.type,
            'type',
            BackupErrorType.remoteDeleteOutcomeUnknown,
          ),
        ),
      );

      expect(client.issuedMutationRequests, 1);
    },
  );

  test('Drive backup listing traverses every page', () async {
    final client = _DriveListingClient();
    final provider = GoogleDriveProvider(driveApi: drive.DriveApi(client));
    expect((await provider.signIn()).success, isTrue);

    final backups = await provider.listBackups();

    expect(backups.map((backup) => backup.id), ['backup-1', 'backup-2']);
    expect(client.pageTokens, [null, 'page-2']);
  });

  test('Drive page bound surfaces an inconclusive listing', () async {
    final client = _DriveListingClient(alwaysTruncated: true);
    final provider = GoogleDriveProvider(
      driveApi: drive.DriveApi(client),
      maximumListPages: 2,
    );
    expect((await provider.signIn()).success, isTrue);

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
    expect(client.pageTokens, [null, 'page-2']);
  });

  test('401 refresh replays a fresh request with the original body', () async {
    final transport = _RetryingBodyClient();
    final client = GoogleDriveRefreshingAuthClient(
      const {'authorization': 'Bearer expired'},
      _RefreshingAuthorization(),
      const [drive.DriveApi.driveFileScope],
      1,
      client: transport,
    );
    addTearDown(client.close);
    final request = http.StreamedRequest(
      'PUT',
      Uri.parse('https://upload.example.test/chunk'),
    )..contentLength = 4;
    request.sink.add(const [1, 2, 3, 4]);
    unawaited(request.sink.close());

    final response = await client.send(request);

    expect(response.statusCode, 200);
    expect(transport.bodies, [
      [1, 2, 3, 4],
      [1, 2, 3, 4],
    ]);
    expect(transport.authorizations, ['Bearer expired', 'Bearer refreshed']);
  });

  test(
    'Drive download rejects absent and oversized metadata before media',
    () async {
      Future<void> expectRejected(_DriveDownloadClient client) async {
        final provider = GoogleDriveProvider(driveApi: drive.DriveApi(client));
        expect((await provider.signIn()).success, isTrue);
        await expectLater(
          provider.downloadBackup(fileId: 'backup-id'),
          throwsA(
            isA<BackupException>()
                .having(
                  (error) => error.type,
                  'type',
                  BackupErrorType.cloudDownloadFailed,
                )
                .having(
                  (error) => error.message,
                  'message',
                  contains('size metadata'),
                ),
          ),
        );
        expect(client.mediaRequests, 0);
      }

      await expectRejected(
        _DriveDownloadClient(metadataSize: null, chunks: const []),
      );
      await expectRejected(
        _DriveDownloadClient(
          metadataSize: '${BackupFileService.maximumBackupSizeBytes + 1}',
          chunks: const [],
        ),
      );
    },
  );

  test('S4 Drive streams 320 MiB without its byte API ceiling', () async {
    const size = 320 * 1024 * 1024;
    final chunk = Uint8List(BackupBuffers.chunkBytes);
    final client = _DriveDownloadClient(
      metadataSize: '$size',
      mediaLength: size,
      chunks: List.filled(5120, chunk),
    );
    final provider = GoogleDriveProvider(driveApi: drive.DriveApi(client));
    expect((await provider.signIn()).success, isTrue);
    BackupBuffers.reset();
    final stream = await provider.downloadBackupStream(fileId: 'large');
    final received = await BackupBuffers.track(
      stream,
    ).fold<int>(0, (total, bytes) => total + bytes.length);
    expect(received, size);
    expect(BackupBuffers.peakBufferedBytes, BackupBuffers.chunkBytes);
    expect(BackupBuffers.bufferedBytes, 0);
  });

  for (final bytes in [
    const [1],
    const [1, 2, 3],
  ]) {
    test(
      'S4 Drive stream rejects mismatched declared size ${bytes.length}',
      () async {
        final client = _DriveDownloadClient(
          metadataSize: '2',
          mediaLength: 2,
          chunks: [bytes],
        );
        final provider = GoogleDriveProvider(driveApi: drive.DriveApi(client));
        expect((await provider.signIn()).success, isTrue);
        final stream = await provider.downloadBackupStream(fileId: 'bad');
        await expectLater(
          stream.drain<void>(),
          throwsA(isA<BackupException>()),
        );
      },
    );
  }

  test('Drive download rejects streams that lie about declared size', () async {
    final lowClient = _DriveDownloadClient(
      metadataSize: '2',
      mediaLength: 2,
      chunks: const [
        [1, 2, 3],
      ],
    );
    final lowProvider = GoogleDriveProvider(
      driveApi: drive.DriveApi(lowClient),
    );
    expect((await lowProvider.signIn()).success, isTrue);
    await expectLater(
      lowProvider.downloadBackup(fileId: 'backup-id'),
      throwsA(
        isA<BackupException>().having(
          (error) => error.message,
          'message',
          contains('exceeded its declared size'),
        ),
      ),
    );

    final highClient = _DriveDownloadClient(
      metadataSize: '3',
      mediaLength: 3,
      chunks: const [
        [1, 2],
      ],
    );
    final highProvider = GoogleDriveProvider(
      driveApi: drive.DriveApi(highClient),
    );
    expect((await highProvider.signIn()).success, isTrue);
    await expectLater(
      highProvider.downloadBackup(fileId: 'backup-id'),
      throwsA(
        isA<BackupException>().having(
          (error) => error.message,
          'message',
          contains('did not match its metadata'),
        ),
      ),
    );
  });

  test('Guest retains the legacy Google Drive folder', () {
    expect(GoogleDriveProvider().backupFolderName, 'UnboundChat Backups');
  });

  test(
    'signing out an inactive binding does not disconnect the active one',
    () async {
      final identityA = LocalDataIdentity.authenticated('supabase-user-a');
      final identityB = LocalDataIdentity.authenticated('supabase-user-b');
      fakePlatform.promptedAuthorization = const ClientAuthorizationTokenData(
        accessToken: 'prompted-token',
      );
      fakePlatform.silentAuthorization = const ClientAuthorizationTokenData(
        accessToken: 'silent-token',
      );
      final providerA = GoogleDriveProvider(identity: identityA);
      final providerB = GoogleDriveProvider(identity: identityB);
      await providerA.signIn();
      await providerB.signIn();

      await providerA.signOut();

      expect(fakePlatform.disconnectCalls, 0);
      expect(await providerB.isAuthenticated(), isTrue);
    },
  );

  test('sign out clears cached user metadata', () async {
    fakePlatform.promptedAuthorization = const ClientAuthorizationTokenData(
      accessToken: 'prompted-token',
    );
    final provider = GoogleDriveProvider();
    await provider.signIn();

    await provider.signOut();

    expect(fakePlatform.disconnectCalls, 1);
    expect(await provider.getCachedUserInfo(), isNull);
  });

  testWidgets('sign out timeout clears local binding but reports unknown', (
    tester,
  ) async {
    fakePlatform.promptedAuthorization = const ClientAuthorizationTokenData(
      accessToken: 'prompted-token',
    );
    final provider = GoogleDriveProvider(
      transportStallTimeout: const Duration(milliseconds: 80),
    );
    await tester.runAsync(() => provider.signIn());
    fakePlatform.disconnectCompleter = Completer<void>();
    Object? failure;
    unawaited(
      provider.signOut().then<void>(
        (_) {},
        onError: (Object error) => failure = error,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    expect(
      failure,
      isA<BackupException>().having(
        (e) => e.type,
        'type',
        BackupErrorType.cloudAuthOutcomeUnknown,
      ),
    );
    expect(await provider.isAuthenticated(), isFalse);
  });

  testWidgets('sign in reports an unknown auth result after a stalled token', (
    tester,
  ) async {
    fakePlatform.promptedAuthorization = const ClientAuthorizationTokenData(
      accessToken: 'prompted-token',
    );
    final provider = GoogleDriveProvider(
      transportStallTimeout: const Duration(milliseconds: 80),
    );
    await tester.runAsync(() => provider.signIn());
    fakePlatform.authorizationCompleter =
        Completer<ClientAuthorizationTokenData?>();
    AuthResult? result;
    unawaited(provider.signIn().then((value) => result = value));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    expect(result?.success, isFalse);
    expect(result?.errorType, BackupErrorType.cloudAuthOutcomeUnknown);
  });
}
