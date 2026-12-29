// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:googleapis/drive/v3.dart' as google_drive;
import 'package:googleapis/gmail/v1.dart' as google_gmail;
import 'package:http/http.dart' as http;
import 'package:unboundchat/features/connectors/data/google/google_connector_client_factory.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_metadata_sync_clients.dart';
import 'package:unboundchat/features/connectors/data/sync/connector_metadata_sync_models.dart';
import 'package:unboundchat/features/connectors/domain/models/connector_models.dart';

const _driveIdentity = GoogleConnectorSignInIdentity(
  id: 'drive-account-1',
  email: 'drive@example.com',
);
const _gmailIdentity = GoogleConnectorSignInIdentity(
  id: 'gmail-account-1',
  email: 'gmail@example.com',
);

void main() {
  group('GoogleDriveMetadataSyncClient', () {
    late _FakeGoogleSignInAdapter signInAdapter;
    late _QueueHttpClient httpClient;
    late GoogleDriveMetadataSyncClient client;

    setUp(() {
      signInAdapter = _FakeGoogleSignInAdapter();
      httpClient = _QueueHttpClient();
      final factory = GoogleConnectorClientFactory(
        signInAdapter: signInAdapter,
        httpClientFactory: () => httpClient,
      );
      client = GoogleDriveMetadataSyncClient(factory);
    });

    test('lists paginated Drive file metadata with bounded fields', () async {
      signInAdapter.headerQueue.addAll([
        {'Authorization': 'Bearer first-token'},
        {'Authorization': 'Bearer second-token'},
      ]);
      httpClient.responses
        ..add(
          _jsonResponse({
            'nextPageToken': 'drive-page-2',
            'files': [
              {
                'id': 'drive-file-1',
                'name': 'Quarterly plan',
                'mimeType': 'application/pdf',
                'description': 'Drive metadata description snippet',
                'createdTime': '2026-06-23T08:00:00.000Z',
                'modifiedTime': '2026-06-24T09:00:00.000Z',
                'md5Checksum': 'abc123',
                'version': '7',
                'parents': ['parent-1'],
                'trashed': false,
              },
            ],
          }),
        )
        ..add(
          _jsonResponse({
            'files': [
              {
                'id': 'drive-file-2',
                'name': 'Quarterly appendix',
                'mimeType': 'text/plain',
                'modifiedTime': '2026-06-24T10:00:00.000Z',
                'trashed': false,
              },
            ],
          }),
        );

      final first = await client.fetchMetadataPage(
        _request(kind: ConnectorItemKind.file, pageSize: 2),
      );
      final second = await client.fetchMetadataPage(
        _request(
          kind: ConnectorItemKind.file,
          pageSize: 2,
          cursorToken: first.nextCursorToken,
        ),
      );

      expect(first.nextCursorToken, 'drive-page-2');
      expect(first.items, hasLength(1));
      expect(first.items.single.providerItemId, 'drive-file-1');
      expect(first.items.single.title, 'Quarterly plan');
      expect(first.items.single.kind, ConnectorItemKind.file);
      expect(first.items.single.parentProviderItemId, 'parent-1');
      expect(first.items.single.snippet, 'Drive metadata description snippet');
      expect(
        first.items.single.metadata?[ConnectorSnippetMetadataKeys.source],
        ConnectorSnippetSources.driveDescription,
      );
      expect(
        first.items.single.providerUpdatedAt,
        DateTime.utc(2026, 6, 24, 9),
      );
      expect(second.items.single.providerItemId, 'drive-file-2');

      final firstQuery = httpClient.requests[0].url.queryParameters;
      final secondQuery = httpClient.requests[1].url.queryParameters;
      expect(firstQuery['pageSize'], '2');
      expect(
        firstQuery['q'],
        contains("mimeType != 'application/vnd.google-apps.folder'"),
      );
      expect(firstQuery['q'], contains('trashed = false'));
      expect(firstQuery['supportsAllDrives'], 'true');
      expect(firstQuery['includeItemsFromAllDrives'], 'true');
      expect(firstQuery['fields'], contains('nextPageToken'));
      expect(firstQuery['fields'], contains('description'));
      expect(firstQuery['fields'], isNot(contains('permissions')));
      expect(secondQuery['pageToken'], 'drive-page-2');
    });

    test('keeps file and folder MIME queries split', () async {
      signInAdapter.headerQueue.addAll([
        {'Authorization': 'Bearer file-token'},
        {'Authorization': 'Bearer folder-token'},
      ]);
      httpClient.responses
        ..add(
          _jsonResponse({
            'files': [
              {
                'id': 'drive-file-1',
                'name': 'Drive document',
                'mimeType': 'application/pdf',
                'modifiedTime': '2026-06-24T09:00:00.000Z',
                'trashed': false,
              },
              {
                'id': 'drive-folder-1',
                'name': 'Drive folder',
                'mimeType': 'application/vnd.google-apps.folder',
                'modifiedTime': '2026-06-24T09:30:00.000Z',
                'trashed': false,
              },
            ],
          }),
        )
        ..add(
          _jsonResponse({
            'files': [
              {
                'id': 'drive-folder-1',
                'name': 'Drive folder',
                'mimeType': 'application/vnd.google-apps.folder',
                'modifiedTime': '2026-06-24T09:30:00.000Z',
                'trashed': false,
              },
            ],
          }),
        );

      final files = await client.fetchMetadataPage(
        _request(kind: ConnectorItemKind.file),
      );
      final folders = await client.fetchMetadataPage(
        _request(kind: ConnectorItemKind.folder),
      );

      expect(files.items.map((item) => item.providerItemId), ['drive-file-1']);
      expect(folders.items.map((item) => item.providerItemId), [
        'drive-folder-1',
      ]);
      expect(
        httpClient.requests[0].url.queryParameters['q'],
        "mimeType != 'application/vnd.google-apps.folder' and trashed = false",
      );
      expect(
        httpClient.requests[1].url.queryParameters['q'],
        "mimeType = 'application/vnd.google-apps.folder' and trashed = false",
      );
    });

    test('excludes trashed Drive rows returned by the provider', () async {
      signInAdapter.headerQueue.add({'Authorization': 'Bearer drive-token'});
      httpClient.responses.add(
        _jsonResponse({
          'files': [
            {
              'id': 'drive-file-visible',
              'name': 'Visible plan',
              'mimeType': 'application/pdf',
              'modifiedTime': '2026-06-24T09:00:00.000Z',
              'trashed': false,
            },
            {
              'id': 'drive-file-trashed',
              'name': 'Archived plan',
              'mimeType': 'application/pdf',
              'modifiedTime': '2026-06-24T10:00:00.000Z',
              'trashed': true,
            },
          ],
        }),
      );

      final page = await client.fetchMetadataPage(
        _request(kind: ConnectorItemKind.file),
      );

      expect(page.items.map((item) => item.providerItemId), [
        'drive-file-visible',
      ]);
      expect(page.items.every((item) => !item.isDeleted), isTrue);
    });

    test('maps Google quota responses to rate limited sync errors', () async {
      signInAdapter.headerQueue.add({'Authorization': 'Bearer drive-token'});
      httpClient.responses.add(
        _jsonResponse({
          'error': {
            'code': 403,
            'message': 'User rate limit exceeded',
            'errors': [
              {
                'domain': 'usageLimits',
                'reason': 'userRateLimitExceeded',
                'message': 'User rate limit exceeded',
              },
            ],
          },
        }, statusCode: 403),
      );

      await expectLater(
        client.fetchMetadataPage(_request(kind: ConnectorItemKind.file)),
        throwsA(
          isA<ConnectorMetadataSyncException>().having(
            (error) => error.type,
            'type',
            ConnectorMetadataSyncErrorType.rateLimited,
          ),
        ),
      );
    });
  });

  group('GoogleGmailMetadataSyncClient', () {
    late _FakeGoogleSignInAdapter signInAdapter;
    late _QueueHttpClient httpClient;
    late GoogleGmailMetadataSyncClient client;

    setUp(() {
      signInAdapter = _FakeGoogleSignInAdapter();
      signInAdapter.currentTestIdentity = _gmailIdentity;
      httpClient = _QueueHttpClient();
      final factory = GoogleConnectorClientFactory(
        signInAdapter: signInAdapter,
        httpClientFactory: () => httpClient,
      );
      client = GoogleGmailMetadataSyncClient(factory);
    });

    test(
      'lists paginated inbox message metadata with metadata-only gets',
      () async {
        signInAdapter.headerQueue.addAll([
          {'Authorization': 'Bearer gmail-token-1'},
          {'Authorization': 'Bearer gmail-token-2'},
        ]);
        httpClient.responses
          ..add(
            _jsonResponse({
              'nextPageToken': 'gmail-page-2',
              'messages': [
                {'id': 'gmail-message-1', 'threadId': 'gmail-thread-1'},
              ],
            }),
          )
          ..add(
            _jsonResponse({
              'id': 'gmail-message-1',
              'threadId': 'gmail-thread-1',
              'historyId': '1001',
              'internalDate': '1782288000000',
              'labelIds': ['INBOX', 'UNREAD'],
              'snippet': 'Bounded Gmail snippet',
              'sizeEstimate': 1234,
              'payload': {
                'headers': [
                  {'name': 'Subject', 'value': 'Quarterly inbox plan'},
                  {
                    'name': 'From',
                    'value': 'Alice Example <alice@example.test>',
                  },
                  {'name': 'Date', 'value': 'Wed, 24 Jun 2026 09:00:00 +0000'},
                ],
              },
            }),
          )
          ..add(
            _jsonResponse({
              'messages': [
                {'id': 'gmail-message-2', 'threadId': 'gmail-thread-2'},
              ],
            }),
          )
          ..add(
            _jsonResponse({
              'id': 'gmail-message-2',
              'threadId': 'gmail-thread-2',
              'historyId': '1002',
              'internalDate': '1782291600000',
              'labelIds': ['INBOX'],
              'snippet': 'Second bounded Gmail snippet',
              'payload': {
                'headers': [
                  {'name': 'Subject', 'value': 'Quarterly inbox appendix'},
                  {'name': 'From', 'value': 'bob@example.test'},
                ],
              },
            }),
          );

        final first = await client.fetchMetadataPage(
          _gmailRequest(kind: ConnectorItemKind.message, pageSize: 2),
        );
        final second = await client.fetchMetadataPage(
          _gmailRequest(
            kind: ConnectorItemKind.message,
            pageSize: 2,
            cursorToken: first.nextCursorToken,
          ),
        );

        expect(client.supportedItemKinds, contains(ConnectorItemKind.thread));
        expect(first.nextCursorToken, 'gmail-page-2');
        expect(first.items.single.kind, ConnectorItemKind.message);
        expect(first.items.single.providerItemId, 'gmail-message-1');
        expect(first.items.single.threadProviderItemId, 'gmail-thread-1');
        expect(first.items.single.title, 'Quarterly inbox plan');
        expect(first.items.single.snippet, 'Bounded Gmail snippet');
        expect(
          first.items.single.providerUpdatedAt,
          DateTime.utc(2026, 6, 24, 8),
        );
        expect(first.items.single.metadata?['labelIds'], ['INBOX', 'UNREAD']);
        expect(first.items.single.metadata?['labelCount'], 2);
        expect(
          first.items.single.metadata?['senderDisplaySummary'],
          'Alice Example @example.test',
        );
        expect(second.items.single.providerItemId, 'gmail-message-2');

        expect(signInAdapter.authorizationRequests.last.scopes, [
          google_gmail.GmailApi.gmailMetadataScope,
        ]);
        final listQuery = httpClient.requests[0].url.queryParameters;
        final getQuery = httpClient.requests[1].url.queryParameters;
        final getQueryAll = httpClient.requests[1].url.queryParametersAll;
        expect(httpClient.requests[0].url.path, endsWith('/messages'));
        expect(listQuery['labelIds'], 'INBOX');
        expect(listQuery['includeSpamTrash'], 'false');
        expect(listQuery, isNot(contains('q')));
        expect(listQuery['fields'], contains('messages(id,threadId)'));
        expect(
          httpClient.requests[1].url.path,
          endsWith('/messages/gmail-message-1'),
        );
        expect(getQuery['format'], 'metadata');
        expect(
          getQueryAll['metadataHeaders'],
          containsAll(['Subject', 'From', 'Date']),
        );
        expect(getQuery['fields'], contains('payload/headers'));
        expect(getQuery['fields'], isNot(contains('payload/body')));
        expect(getQuery['fields'], isNot(contains('raw')));
        expect(getQuery['format'], isNot(anyOf('full', 'raw')));
        expect(
          httpClient.requests[2].url.queryParameters['pageToken'],
          'gmail-page-2',
        );
      },
    );

    test(
      'lists inbox thread metadata without full or raw message formats',
      () async {
        signInAdapter.headerQueue.add({'Authorization': 'Bearer gmail-token'});
        httpClient.responses
          ..add(
            _jsonResponse({
              'threads': [
                {'id': 'gmail-thread-1'},
              ],
            }),
          )
          ..add(
            _jsonResponse({
              'id': 'gmail-thread-1',
              'historyId': '2001',
              'snippet': 'Thread bounded snippet',
              'messages': [
                {
                  'id': 'gmail-message-1',
                  'threadId': 'gmail-thread-1',
                  'historyId': '1001',
                  'internalDate': '1782288000000',
                  'labelIds': ['INBOX', 'UNREAD'],
                  'snippet': 'First snippet',
                  'payload': {
                    'headers': [
                      {'name': 'Subject', 'value': 'Thread plan'},
                      {
                        'name': 'From',
                        'value': 'Alice Example <alice@example.test>',
                      },
                    ],
                  },
                },
                {
                  'id': 'gmail-message-2',
                  'threadId': 'gmail-thread-1',
                  'historyId': '1002',
                  'internalDate': '1782295200000',
                  'labelIds': ['IMPORTANT', 'INBOX'],
                  'snippet': 'Latest snippet',
                  'payload': {
                    'headers': [
                      {'name': 'Subject', 'value': 'Re: Thread plan'},
                      {'name': 'From', 'value': 'Bob <bob@example.test>'},
                    ],
                  },
                },
              ],
            }),
          );

        final page = await client.fetchMetadataPage(
          _gmailRequest(kind: ConnectorItemKind.thread),
        );

        expect(page.items, hasLength(1));
        final item = page.items.single;
        expect(item.kind, ConnectorItemKind.thread);
        expect(item.providerItemId, 'gmail-thread-1');
        expect(item.title, 'Re: Thread plan');
        expect(item.snippet, 'Thread bounded snippet');
        expect(item.providerCreatedAt, DateTime.utc(2026, 6, 24, 8));
        expect(item.providerUpdatedAt, DateTime.utc(2026, 6, 24, 10));
        expect(item.metadata?['messageCount'], 2);
        expect(item.metadata?['labelIds'], ['IMPORTANT', 'INBOX', 'UNREAD']);
        expect(item.metadata?['senderDisplaySummary'], 'Bob @example.test');

        final listQuery = httpClient.requests[0].url.queryParameters;
        final getQuery = httpClient.requests[1].url.queryParameters;
        final getQueryAll = httpClient.requests[1].url.queryParametersAll;
        expect(httpClient.requests[0].url.path, endsWith('/threads'));
        expect(listQuery['labelIds'], 'INBOX');
        expect(listQuery['includeSpamTrash'], 'false');
        expect(listQuery, isNot(contains('q')));
        expect(
          httpClient.requests[1].url.path,
          endsWith('/threads/gmail-thread-1'),
        );
        expect(getQuery['format'], 'metadata');
        expect(
          getQueryAll['metadataHeaders'],
          containsAll(['Subject', 'From', 'Date']),
        );
        expect(getQuery['fields'], contains('messages('));
        expect(getQuery['fields'], contains('payload/headers'));
        expect(getQuery['fields'], isNot(contains('payload/body')));
        expect(getQuery['fields'], isNot(contains('raw')));
        expect(getQuery['format'], isNot(anyOf('full', 'raw')));
      },
    );

    test('maps Gmail quota responses to rate limited sync errors', () async {
      signInAdapter.headerQueue.add({'Authorization': 'Bearer gmail-token'});
      httpClient.responses.add(
        _jsonResponse({
          'error': {
            'code': 429,
            'message': 'Rate Limit Exceeded',
            'errors': [
              {
                'domain': 'usageLimits',
                'reason': 'rateLimitExceeded',
                'message': 'Rate Limit Exceeded',
              },
            ],
          },
        }, statusCode: 429),
      );

      await expectLater(
        client.fetchMetadataPage(
          _gmailRequest(kind: ConnectorItemKind.message),
        ),
        throwsA(
          isA<ConnectorMetadataSyncException>().having(
            (error) => error.type,
            'type',
            ConnectorMetadataSyncErrorType.rateLimited,
          ),
        ),
      );
    });
  });
}

ConnectorMetadataPageRequest _request({
  required ConnectorItemKind kind,
  int pageSize = 25,
  String? cursorToken,
}) {
  return ConnectorMetadataPageRequest(
    account: ConnectorMetadataSyncAccount(
      id: 1,
      accountUuid: 'account-drive',
      providerAccountIdHash: _driveIdentity.providerAccountIdHash,
      provider: ConnectorProviderType.googleDrive,
      grantedScopes: [google_drive.DriveApi.driveMetadataReadonlyScope],
    ),
    itemKind: kind,
    pageSize: pageSize,
    cursorToken: cursorToken,
    cancellationToken: ConnectorMetadataSyncCancellationToken(),
  );
}

ConnectorMetadataPageRequest _gmailRequest({
  required ConnectorItemKind kind,
  int pageSize = 25,
  String? cursorToken,
}) {
  return ConnectorMetadataPageRequest(
    account: ConnectorMetadataSyncAccount(
      id: 1,
      accountUuid: 'account-gmail',
      providerAccountIdHash: _gmailIdentity.providerAccountIdHash,
      provider: ConnectorProviderType.gmail,
      grantedScopes: [google_gmail.GmailApi.gmailMetadataScope],
    ),
    itemKind: kind,
    pageSize: pageSize,
    cursorToken: cursorToken,
    cancellationToken: ConnectorMetadataSyncCancellationToken(),
  );
}

class _FakeGoogleSignInAdapter implements GoogleConnectorSignInAdapter {
  int initializeCalls = 0;
  GoogleConnectorSignInIdentity currentTestIdentity = _driveIdentity;

  final headerQueue = <Map<String, String>?>[];
  final authorizationRequests = <_AuthorizationRequest>[];

  @override
  GoogleConnectorSignInIdentity? get currentIdentity => currentTestIdentity;

  @override
  Future<void> initialize({String? clientId, String? serverClientId}) async {
    initializeCalls++;
  }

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

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests.add(request);
    if (responses.isEmpty) return _jsonResponse({'files': const []});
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
