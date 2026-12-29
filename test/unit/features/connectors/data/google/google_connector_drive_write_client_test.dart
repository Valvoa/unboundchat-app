// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_client_factory.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_drive_write_client.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_metadata_repository.dart';
import 'package:unboundchat/features/connectors/domain/drive_write_eligibility.dart';
import 'package:unboundchat/features/connectors/domain/google_connector_scope_registry.dart';
import 'package:unboundchat/features/connectors/domain/models/connector_models.dart';

import '../../../../../helpers/test_database.dart';

const _driveIdentity = GoogleConnectorSignInIdentity(
  id: 'drive-account-1',
  email: 'drive@example.com',
);

void main() {
  group('GoogleDriveWriteClient', () {
    late AppDatabase db;
    late ConnectorMetadataRepository metadataRepository;
    late _FakeGoogleSignInAdapter signInAdapter;
    late _QueueHttpClient httpClient;
    late GoogleDriveWriteClient client;

    setUp(() {
      db = createTestDatabase();
      metadataRepository = ConnectorMetadataRepository(db);
      signInAdapter = _FakeGoogleSignInAdapter();
      httpClient = _QueueHttpClient();
      client = GoogleDriveWriteClient(
        clientFactory: GoogleConnectorClientFactory(
          signInAdapter: signInAdapter,
          httpClientFactory: () => httpClient,
        ),
        metadataRepository: metadataRepository,
        now: () => DateTime.utc(2026, 6, 25, 12),
      );
    });

    tearDown(() async {
      await db.close();
    });

    test(
      'uploads app files and records app-created Drive eligibility',
      () async {
        final account = await _seedDriveAccount(metadataRepository);
        final folder = await _seedDriveItem(
          metadataRepository,
          accountId: account.id,
          itemUuid: 'folder-1',
          providerItemId: 'drive-folder-1',
          kind: ConnectorItemKind.folder,
          eligibility: DriveWriteEligibility.userGranted,
        );
        signInAdapter.headerQueue.add(_authHeaders());
        httpClient.responses.add(
          _jsonResponse({
            'id': 'created-drive-file-1',
            'name': 'Export.txt',
            'mimeType': 'text/plain',
            'createdTime': '2026-06-25T12:00:00.000Z',
            'modifiedTime': '2026-06-25T12:00:01.000Z',
            'parents': ['drive-folder-1'],
            'size': '5',
            'version': '1',
            'trashed': false,
          }),
        );

        final result = await client.upload(
          DriveUploadRequest(
            accountId: account.id,
            fileName: 'Export.txt',
            mimeType: 'text/plain',
            bytes: const [104, 101, 108, 108, 111],
            declaredByteCount: 5,
            parentFolderItemUuid: folder.itemUuid,
          ),
        );

        expect(result.ok, isTrue, reason: result.data.toString());
        expect(result.data['action_type'], 'drive_upload');
        expect(result.data['write_eligibility'], 'app_created');
        expect(httpClient.requests, hasLength(1));
        expect(httpClient.requests.single.method, 'POST');
        expect(
          httpClient.requests.single.url.path,
          contains('/upload/drive/v3/files'),
        );
        expect(
          signInAdapter.authorizationRequests.single.scopes,
          GoogleConnectorOperation.driveFileWrite.requiredScopes,
        );
        expect(
          signInAdapter.authorizationRequests.single.promptIfNecessary,
          isFalse,
        );

        final created = await metadataRepository.getItem(
          accountId: account.id,
          itemUuid: result.data['item_uuid']!.toString(),
        );
        expect(created, isNotNull);
        expect(
          driveWriteEligibilityFromMetadata(_decodeMetadata(created!.metadata)),
          DriveWriteEligibility.appCreated,
        );
      },
    );

    test('shares, moves, trashes, and deletes eligible Drive items', () async {
      final account = await _seedDriveAccount(metadataRepository);
      final item = await _seedDriveItem(
        metadataRepository,
        accountId: account.id,
        itemUuid: 'item-1',
        providerItemId: 'drive-file-1',
        parentProviderItemId: 'drive-parent-1',
        eligibility: DriveWriteEligibility.userGranted,
      );
      final folder = await _seedDriveItem(
        metadataRepository,
        accountId: account.id,
        itemUuid: 'folder-1',
        providerItemId: 'drive-folder-1',
        kind: ConnectorItemKind.folder,
        eligibility: DriveWriteEligibility.appCreated,
      );
      final deleteItem = await _seedDriveItem(
        metadataRepository,
        accountId: account.id,
        itemUuid: 'item-2',
        providerItemId: 'drive-file-2',
        eligibility: DriveWriteEligibility.appCreated,
      );
      signInAdapter.headerQueue.addAll([
        _authHeaders(),
        _authHeaders(),
        _authHeaders(),
        _authHeaders(),
      ]);
      httpClient.responses
        ..add(
          _jsonResponse({
            'id': 'permission-1',
            'type': 'user',
            'role': 'reader',
          }),
        )
        ..add(
          _jsonResponse({
            'id': 'drive-file-1',
            'name': 'Renamed.txt',
            'mimeType': 'text/plain',
            'modifiedTime': '2026-06-25T12:01:00.000Z',
            'parents': ['drive-folder-1'],
            'size': '7',
            'version': '2',
            'trashed': false,
          }),
        )
        ..add(
          _jsonResponse({
            'id': 'drive-file-1',
            'trashed': true,
            'modifiedTime': '2026-06-25T12:02:00.000Z',
          }),
        )
        ..add(_streamedResponse(204));

      final share = await client.share(
        DriveShareRequest(
          accountId: account.id,
          itemUuid: item.itemUuid,
          shareType: 'user',
          role: 'reader',
          recipientEmail: 'recipient@example.com',
          sendNotificationEmail: false,
        ),
      );
      final move = await client.move(
        DriveMoveRequest(
          accountId: account.id,
          itemUuid: item.itemUuid,
          destinationFolderItemUuid: folder.itemUuid,
          newName: 'Renamed.txt',
        ),
      );
      final trash = await client.delete(
        DriveDeleteRequest(
          accountId: account.id,
          itemUuid: item.itemUuid,
          deleteMode: 'trash',
        ),
      );
      final permanentDelete = await client.delete(
        DriveDeleteRequest(
          accountId: account.id,
          itemUuid: deleteItem.itemUuid,
          deleteMode: 'delete',
        ),
      );

      expect(share.ok, isTrue);
      expect(share.data['recipient_count'], 1);
      expect(move.ok, isTrue);
      expect(move.data['action_type'], 'drive_move');
      expect(trash.ok, isTrue);
      expect(trash.data['action_type'], 'drive_trash');
      expect(permanentDelete.ok, isTrue);
      expect(permanentDelete.data['action_type'], 'drive_delete');
      expect(httpClient.requests.map((request) => request.method), [
        'POST',
        'PATCH',
        'PATCH',
        'DELETE',
      ]);
      expect(
        jsonEncode([share.data, move.data, trash.data, permanentDelete.data]),
        isNot(contains('recipient@example.com')),
      );
    });

    test(
      'fails closed for cached Drive items without write eligibility',
      () async {
        final account = await _seedDriveAccount(metadataRepository);
        final item = await _seedDriveItem(
          metadataRepository,
          accountId: account.id,
          itemUuid: 'cached-item-1',
          providerItemId: 'drive-file-1',
        );

        final validation = await client.validateShare(
          DriveShareRequest(
            accountId: account.id,
            itemUuid: item.itemUuid,
            shareType: 'user',
            role: 'reader',
            recipientEmail: 'recipient@example.com',
          ),
        );
        final result = await client.share(
          DriveShareRequest(
            accountId: account.id,
            itemUuid: item.itemUuid,
            shareType: 'user',
            role: 'reader',
            recipientEmail: 'recipient@example.com',
          ),
        );

        expect(validation.ok, isFalse);
        expect(validation.errorType, DriveWriteErrorType.writeTargetNotGranted);
        expect(result.ok, isFalse);
        expect(result.errorType, DriveWriteErrorType.writeTargetNotGranted);
        expect(httpClient.requests, isEmpty);
        expect(signInAdapter.authorizationRequests, isEmpty);
      },
    );

    group('upload with an idempotency key', () {
      const key = 'operation-binding-1';
      final derivedKey = sha256
          .convert(utf8.encode('unbound_drive_upload_key_v1:$key'))
          .toString();

      Map<String, dynamic> fileJson(String id) => {
        'id': id,
        'name': 'Export.txt',
        'mimeType': 'text/plain',
        'createdTime': '2026-06-25T12:00:00.000Z',
        'modifiedTime': '2026-06-25T12:00:01.000Z',
        'size': '5',
        'version': '1',
        'trashed': false,
      };

      Future<DriveWriteResult> upload(ConnectorAccount account) {
        return client.upload(
          DriveUploadRequest(
            accountId: account.id,
            fileName: 'Export.txt',
            mimeType: 'text/plain',
            bytes: const [104, 101, 108, 108, 111],
            declaredByteCount: 5,
            idempotencyKey: key,
          ),
        );
      }

      test('reuses the file an earlier attempt already uploaded', () async {
        final account = await _seedDriveAccount(metadataRepository);
        signInAdapter.headerQueue.add(_authHeaders());
        httpClient.responses.add(
          _jsonResponse({
            'files': [fileJson('earlier-drive-file-1')],
          }),
        );

        final result = await upload(account);

        expect(result.ok, isTrue, reason: result.data.toString());
        expect(result.data['status'], 'executed');
        final lookup = httpClient.requests.single;
        expect(lookup.method, 'GET');
        expect(lookup.url.path, isNot(contains('/upload/')));
        expect(
          lookup.url.queryParameters['q'],
          "appProperties has { key='unboundUploadKey' and "
          "value='$derivedKey' } and trashed = false",
        );
        expect(lookup.url.queryParameters['pageSize'], '1');
        expect(lookup.url.queryParameters['supportsAllDrives'], 'true');
        expect(lookup.url.queryParameters['includeItemsFromAllDrives'], 'true');
        expect(
          lookup.url.queryParameters['fields'],
          'files(id,name,mimeType,createdTime,modifiedTime,parents,size,'
          'version,trashed)',
        );
        final item = await metadataRepository.getItem(
          accountId: account.id,
          itemUuid: result.data['item_uuid']!.toString(),
        );
        expect(item?.providerItemId, 'earlier-drive-file-1');
      });

      test('marks a new upload when no earlier file exists', () async {
        final account = await _seedDriveAccount(metadataRepository);
        signInAdapter.headerQueue.add(_authHeaders());
        httpClient.responses
          ..add(_jsonResponse(const {'files': <Object>[]}))
          ..add(_jsonResponse(fileJson('created-drive-file-2')));

        final result = await upload(account);

        expect(result.ok, isTrue, reason: result.data.toString());
        expect(httpClient.requests, hasLength(2));
        expect(httpClient.requests[0].method, 'GET');
        final create = httpClient.requests[1];
        expect(create.method, 'POST');
        expect(create.url.path, contains('/upload/drive/v3/files'));
        expect(
          httpClient.bodies[1],
          contains('"appProperties":{"unboundUploadKey":"$derivedKey"}'),
        );
      });
    });

    test('scope failures do not reach the Drive API', () async {
      final account = await _seedDriveAccount(
        metadataRepository,
        grantedScopes: const [],
      );

      final result = await client.validateUpload(
        DriveUploadRequest(
          accountId: account.id,
          fileName: 'Export.txt',
          mimeType: 'text/plain',
          declaredByteCount: 5,
        ),
      );

      expect(result.ok, isFalse);
      expect(result.errorType, DriveWriteErrorType.scopeMissing);
      expect(httpClient.requests, isEmpty);
      expect(signInAdapter.authorizationRequests, isEmpty);
    });
  });
}

Future<ConnectorAccount> _seedDriveAccount(
  ConnectorMetadataRepository repository, {
  List<String>? grantedScopes,
}) {
  return repository.upsertAccount(
    provider: ConnectorProviderType.googleDrive.storageValue,
    providerAccountIdHash: _driveIdentity.providerAccountIdHash,
    displayName: 'Drive Account',
    grantedScopes:
        grantedScopes ?? GoogleConnectorOperation.driveFileWrite.requiredScopes,
  );
}

Future<ConnectorItem> _seedDriveItem(
  ConnectorMetadataRepository repository, {
  required int accountId,
  required String itemUuid,
  required String providerItemId,
  ConnectorItemKind kind = ConnectorItemKind.file,
  String? parentProviderItemId,
  DriveWriteEligibility eligibility = DriveWriteEligibility.none,
}) {
  return repository.upsertItem(
    itemUuid: itemUuid,
    accountId: accountId,
    provider: ConnectorProviderType.googleDrive.storageValue,
    itemType: kind.storageValue,
    providerItemIdHash: _hash('item', providerItemId),
    providerItemId: providerItemId,
    parentProviderItemId: parentProviderItemId,
    parentProviderItemIdHash: parentProviderItemId == null
        ? null
        : _hash('parent', parentProviderItemId),
    title: kind == ConnectorItemKind.folder ? 'Drive Folder' : 'Drive Report',
    mimeType: kind == ConnectorItemKind.folder
        ? 'application/vnd.google-apps.folder'
        : 'text/plain',
    providerCreatedAt: DateTime.utc(2026, 6, 25, 11),
    providerUpdatedAt: DateTime.utc(2026, 6, 25, 11, 30),
    metadata: eligibility == DriveWriteEligibility.none
        ? const {'providerMetadata': 'cached'}
        : withDriveWriteEligibility(
            metadata: const {'providerMetadata': 'cached'},
            eligibility: eligibility,
            recordedAt: DateTime.utc(2026, 6, 25, 11, 45),
          ),
  );
}

String _hash(String kind, String value) {
  return sha256.convert(utf8.encode('$kind:$value')).toString();
}

Map<String, String> _authHeaders() {
  return const {'Authorization': 'Bearer drive-file-token'};
}

Map<String, dynamic>? _decodeMetadata(String? encoded) {
  if (encoded == null || encoded.isEmpty) return null;
  final decoded = jsonDecode(encoded);
  if (decoded is Map<String, dynamic>) return decoded;
  if (decoded is Map) {
    return decoded.map((key, value) => MapEntry(key.toString(), value));
  }
  return null;
}

class _FakeGoogleSignInAdapter implements GoogleConnectorSignInAdapter {
  final headerQueue = <Map<String, String>?>[];
  final authorizationRequests = <_AuthorizationRequest>[];

  @override
  GoogleConnectorSignInIdentity? get currentIdentity => _driveIdentity;

  @override
  Future<void> initialize({String? clientId, String? serverClientId}) async {}

  @override
  bool supportsAuthenticate() => false;

  @override
  Future<GoogleConnectorSignInIdentity> authenticate({
    required List<String> scopeHint,
  }) {
    throw StateError('interactive auth not expected');
  }

  @override
  Future<Map<String, String>?> authorizationHeaders(
    List<String> scopes, {
    required bool promptIfNecessary,
    String? expectedProviderAccountIdHash,
  }) async {
    authorizationRequests.add(
      _AuthorizationRequest(
        scopes: List.unmodifiable(scopes),
        promptIfNecessary: promptIfNecessary,
      ),
    );
    if (headerQueue.isEmpty) return null;
    return headerQueue.removeAt(0);
  }

  @override
  Future<void> disconnect() async {}
}

class _AuthorizationRequest {
  const _AuthorizationRequest({
    required this.scopes,
    required this.promptIfNecessary,
  });

  final List<String> scopes;
  final bool promptIfNecessary;
}

class _QueueHttpClient extends http.BaseClient {
  final responses = <http.StreamedResponse>[];
  final requests = <http.BaseRequest>[];
  final bodies = <String>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests.add(request);
    bodies.add(
      utf8.decode(await request.finalize().toBytes(), allowMalformed: true),
    );
    if (responses.isEmpty) return _jsonResponse(const {});
    return responses.removeAt(0);
  }
}

http.StreamedResponse _jsonResponse(
  Map<String, dynamic> body, {
  int statusCode = 200,
}) {
  return http.StreamedResponse(
    Stream.value(utf8.encode(jsonEncode(body))),
    statusCode,
    headers: const {'content-type': 'application/json; charset=utf-8'},
  );
}

http.StreamedResponse _streamedResponse(int statusCode) {
  return http.StreamedResponse(Stream.value(const <int>[]), statusCode);
}
