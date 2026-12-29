// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:googleapis/drive/v3.dart' as google_drive;
import 'package:googleapis/gmail/v1.dart' as google_gmail;
import 'package:http/http.dart' as http;
import 'package:unboundchat/features/connectors/data/content/connector_content_fetch_models.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_client_factory.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_content_clients.dart';
import 'package:unboundchat/features/connectors/domain/models/connector_models.dart';

import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/connectors/data/content/connector_content_fetch_service.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_metadata_repository.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../../../helpers/test_database.dart';

const _gmailIdentity = GoogleConnectorSignInIdentity(
  id: 'gmail-account-1',
  email: 'gmail@example.com',
);

void main() {
  group('GoogleGmailContentClient', () {
    late _FakeGoogleSignInAdapter signInAdapter;
    late _QueueHttpClient httpClient;
    late GoogleGmailContentClient client;

    setUp(() {
      signInAdapter = _FakeGoogleSignInAdapter();
      httpClient = _QueueHttpClient();
      final factory = GoogleConnectorClientFactory(
        signInAdapter: signInAdapter,
        httpClientFactory: () => httpClient,
      );
      client = GoogleGmailContentClient(factory);
    });

    test(
      'fetches one message with readonly full format and parses nested plain text',
      () async {
        signInAdapter.headerQueue.add({'Authorization': 'Bearer gmail-token'});
        httpClient.responses.add(
          _jsonResponse({
            'id': 'raw-message-1',
            'threadId': 'raw-thread-should-not-expand',
            'payload': {
              'headers': [
                {'name': 'Subject', 'value': 'Private subject'},
                {'name': 'From', 'value': 'ada@example.test'},
                {'name': 'Date', 'value': 'Thu, 25 Jun 2026 09:00:00 +0000'},
              ],
              'mimeType': 'multipart/mixed',
              'parts': [
                {
                  'mimeType': 'multipart/alternative',
                  'parts': [
                    {
                      'mimeType': 'text/html',
                      'body': {
                        'data': _gmailData('<p>HTML should not win</p>'),
                        'size': 26,
                      },
                    },
                    {
                      'mimeType': 'text/plain',
                      'body': {
                        'data': _gmailData('Plain body from nested MIME.'),
                        'size': 28,
                      },
                    },
                  ],
                },
                {
                  'filename': 'agenda.pdf',
                  'mimeType': 'application/pdf',
                  'body': {
                    'attachmentId': 'raw-attachment-id-secret',
                    'size': 1234,
                  },
                },
              ],
            },
          }),
        );

        final result = await client.fetchContent(
          _contentRequest(
            itemKind: ConnectorItemKind.message,
            providerItemId: 'raw-message-1',
            threadProviderItemId: 'raw-thread-should-not-expand',
          ),
        );

        final data = result.toAgentData();
        final encoded = jsonEncode(data);
        expect(client.supportedItemKinds, contains(ConnectorItemKind.thread));
        expect(signInAdapter.authorizationRequests.single.scopes, [
          google_gmail.GmailApi.gmailReadonlyScope,
        ]);
        expect(
          signInAdapter.authorizationRequests.single.scopes,
          isNot(
            contains(
              anyOf(
                google_gmail.GmailApi.gmailComposeScope,
                google_gmail.GmailApi.gmailSendScope,
                google_gmail.GmailApi.gmailModifyScope,
                google_gmail.GmailApi.mailGoogleComScope,
              ),
            ),
          ),
        );
        expect(httpClient.requests, hasLength(1));
        expect(
          httpClient.requests.single.url.path,
          endsWith('/messages/raw-message-1'),
        );
        expect(
          httpClient.requests.single.url.queryParameters['format'],
          'full',
        );
        expect(
          httpClient.requests.single.url.queryParameters['fields'],
          'payload',
        );
        expect(data['content'], 'Message 1:\nPlain body from nested MIME.');
        expect(data['item_kind'], 'message');
        expect(data['message_count'], 1);
        expect(data['attachment_count'], 1);
        expect(data['returned_attachment_count'], 1);
        expect(data['attachments'], [
          {
            'file_name': 'agenda.pdf',
            'mime_type': 'application/pdf',
            'size_bytes': 1234,
          },
        ]);
        expect(encoded, isNot(contains('Private subject')));
        expect(encoded, isNot(contains('ada@example.test')));
        expect(encoded, isNot(contains('HTML should not win')));
        expect(encoded, isNot(contains('raw-attachment-id-secret')));
        expect(
          httpClient.requests.map((request) => request.url.path).join('\n'),
          isNot(contains('/threads/raw-thread-should-not-expand')),
        );
        expect(
          httpClient.requests.map((request) => request.url.path).join('\n'),
          isNot(contains('/attachments/')),
        );
      },
    );

    test('uses stripped HTML when no text/plain body exists', () async {
      signInAdapter.headerQueue.add({'Authorization': 'Bearer gmail-token'});
      httpClient.responses.add(
        _jsonResponse({
          'payload': {
            'mimeType': 'text/html',
            'body': {
              'data': _gmailData(
                '<style>.x{color:red}</style><p>Hello&nbsp;<b>there</b>'
                '&amp; welcome</p><script>secret()</script>',
              ),
            },
          },
        }),
      );

      final result = await client.fetchContent(
        _contentRequest(
          itemKind: ConnectorItemKind.message,
          providerItemId: 'raw-message-html',
        ),
      );

      expect(
        result.toAgentData()['content'],
        'Message 1:\nHello there & welcome',
      );
    });

    test('fetches thread message IDs then bounded full messages', () async {
      signInAdapter.headerQueue.add({'Authorization': 'Bearer gmail-token'});
      httpClient.responses
        ..add(
          _jsonResponse({
            'messages': [
              {'id': 'raw-thread-message-1'},
              {'id': 'raw-thread-message-2'},
            ],
          }),
        )
        ..add(
          _jsonResponse({
            'payload': {
              'mimeType': 'text/plain',
              'body': {'data': _gmailData('First thread body.')},
            },
          }),
        )
        ..add(
          _jsonResponse({
            'payload': {
              'mimeType': 'multipart/mixed',
              'parts': [
                {
                  'mimeType': 'text/plain',
                  'body': {'data': _gmailData('Second thread body.')},
                },
                {
                  'filename': 'unsafe/path.txt',
                  'mimeType': 'application/octet-stream',
                  'body': {
                    'attachmentId': 'raw-thread-attachment-id',
                    'size': 55,
                  },
                },
              ],
            },
          }),
        );

      final result = await client.fetchContent(
        _contentRequest(
          itemKind: ConnectorItemKind.thread,
          providerItemId: 'raw-thread-1',
          mimeType: 'application/vnd.google.gmail.thread',
        ),
      );

      final data = result.toAgentData();
      expect(httpClient.requests, hasLength(3));
      expect(
        httpClient.requests[0].url.path,
        endsWith('/threads/raw-thread-1'),
      );
      expect(httpClient.requests[0].url.queryParameters['format'], 'metadata');
      expect(
        httpClient.requests[0].url.queryParameters['fields'],
        'messages/id',
      );
      expect(
        httpClient.requests[1].url.path,
        endsWith('/messages/raw-thread-message-1'),
      );
      expect(httpClient.requests[1].url.queryParameters['format'], 'full');
      expect(
        httpClient.requests[2].url.path,
        endsWith('/messages/raw-thread-message-2'),
      );
      expect(data['item_kind'], 'thread');
      expect(data['mime_type'], 'application/vnd.google.gmail.thread');
      expect(data['message_count'], 2);
      expect(data['attachment_count'], 1);
      expect(data['returned_attachment_count'], 1);
      expect(data['attachments'], [
        {'mime_type': 'application/octet-stream', 'size_bytes': 55},
      ]);
      expect(
        data['content'],
        'Message 1:\nFirst thread body.\n\nMessage 2:\nSecond thread body.',
      );
      expect(jsonEncode(data), isNot(contains('raw-thread-attachment-id')));
    });

    test('text attachments cannot displace the actual HTML body', () async {
      signInAdapter.headerQueue.add({'Authorization': 'Bearer gmail-token'});
      httpClient.responses.add(
        _jsonResponse({
          'payload': {
            'mimeType': 'multipart/mixed',
            'parts': [
              {
                'mimeType': 'text/html',
                'body': {'data': _gmailData('<p>Actual message</p>')},
              },
              {
                'mimeType': 'text/plain',
                'filename': 'notes.txt',
                'body': {'data': _gmailData('Attachment secret'), 'size': 17},
              },
              {
                'mimeType': 'text/plain',
                'headers': [
                  {'name': 'Content-Disposition', 'value': 'attachment'},
                ],
                'body': {'data': _gmailData('Nameless attachment secret')},
              },
            ],
          },
        }),
      );
      final result = await client.fetchContent(
        _contentRequest(
          itemKind: ConnectorItemKind.message,
          providerItemId: 'message-1',
        ),
      );
      final data = result.toAgentData();
      expect(data['content'], 'Message 1:\nActual message');
      expect(data['attachment_count'], 2);
      expect(
        data['attachments'],
        contains(
          equals({
            'file_name': 'notes.txt',
            'mime_type': 'text/plain',
            'size_bytes': 17,
          }),
        ),
      );
      expect(jsonEncode(data), isNot(contains('Attachment secret')));
      expect(httpClient.requests, hasLength(1));
    });

    test(
      'retrieves selected body handles while excluding ordinary attachments',
      () async {
        signInAdapter.headerQueue.add({'Authorization': 'Bearer gmail-token'});
        httpClient.responses
          ..add(
            _jsonResponse({
              'payload': {
                'mimeType': 'multipart/mixed',
                'parts': [
                  {
                    'mimeType': 'text/plain',
                    'body': {'attachmentId': 'body-handle', 'size': 12},
                  },
                  {
                    'mimeType': 'text/html',
                    'body': {'attachmentId': 'unused-alternative', 'size': 16},
                  },
                  {
                    'mimeType': 'text/plain',
                    'filename': 'attachment.txt',
                    'body': {'attachmentId': 'do-not-read', 'size': 50},
                  },
                ],
              },
            }),
          )
          ..add(
            _jsonResponse({'data': _gmailData('Handled body'), 'size': 12}),
          );
        final result = await client.fetchContent(
          _contentRequest(
            itemKind: ConnectorItemKind.message,
            providerItemId: 'message-1',
          ),
        );
        final data = result.toAgentData();
        expect(data['content'], 'Message 1:\nHandled body');
        expect(data['truncated'], isFalse);
        expect(data['attachment_count'], 1);
        expect(httpClient.requests, hasLength(2));
        expect(
          httpClient.requests.last.url.path,
          endsWith('/messages/message-1/attachments/body-handle'),
        );
        expect(jsonEncode(data), isNot(contains('body-handle')));
      },
    );

    test(
      'oversized body handles report truncated even with empty text',
      () async {
        signInAdapter.headerQueue.add({'Authorization': 'Bearer gmail-token'});
        httpClient.responses.add(
          _jsonResponse({
            'payload': {
              'mimeType': 'text/plain',
              'body': {'attachmentId': 'huge-body', 'size': 128001},
            },
          }),
        );
        final result = await client.fetchContent(
          _contentRequest(
            itemKind: ConnectorItemKind.message,
            providerItemId: 'message-1',
          ),
        );
        expect(result.toAgentData()['content'], isEmpty);
        expect(result.truncated, isTrue);
        expect(result.toAgentData()['attachment_count'], 0);
        expect(httpClient.requests, hasLength(1));
      },
    );

    test('missing handled body reaches existing failure diagnostics', () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final metadata = ConnectorMetadataRepository(db);
      final runs = AgentRunRepository(db);
      final account = await metadata.upsertAccount(
        provider: ConnectorProviderType.gmail.storageValue,
        providerAccountIdHash: _gmailIdentity.providerAccountIdHash,
        grantedScopes: const [google_gmail.GmailApi.gmailReadonlyScope],
      );
      final item = await metadata.upsertItem(
        itemUuid: 'local-message',
        accountId: account.id,
        provider: ConnectorProviderType.gmail.storageValue,
        itemType: ConnectorItemKind.message.storageValue,
        providerItemIdHash: 'synthetic-message-hash',
        providerItemId: 'private-message-sentinel',
        mimeType: 'message/rfc822',
      );
      final run = await runs.createRun(query: 'test', title: 'test');
      final service = ConnectorContentFetchService(
        metadataRepository: metadata,
        clients: [client],
      );
      final kernel = AgentCapabilityKernel(
        [AgentFetchConnectorContentCapability(service)],
        runRepository: runs,
        permissionService: AgentPermissionService(runs),
      );
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      signInAdapter.headerQueue.add({'Authorization': 'Bearer gmail-token'});
      httpClient.responses
        ..add(
          _jsonResponse({
            'payload': {
              'mimeType': 'text/plain',
              'body': {'attachmentId': 'private-handle-sentinel', 'size': 12},
            },
          }),
        )
        ..add(_jsonResponse({'size': 12}));
      final result = await kernel.execute(
        AgentCapabilityCall(
          run: run,
          name: 'agent_connector_fetch_content',
          arguments: {'account_id': account.id, 'item_uuid': item.itemUuid},
          executionScope: AgentCapabilityExecutionScope(
            runtimeTier: AgentCapabilityTier.agent,
            advertisedCapabilityNames: const {'agent_connector_fetch_content'},
          ),
        ),
      );
      expect(result.hasError, isTrue);
      expect(result.data['error_type'], 'provider_error');
      expect(
        logs.join('\n'),
        contains('event=agent.capability_execution.failed'),
      );
      expect(logs.join('\n'), contains('errorCode='));
      expect(logs.join('\n'), isNot(contains('sentinel')));
    });

    test('fails before auth when gmail readonly scope is missing', () async {
      await expectLater(
        client.fetchContent(
          _contentRequest(
            itemKind: ConnectorItemKind.message,
            providerItemId: 'raw-message-1',
            grantedScopes: const [google_gmail.GmailApi.gmailMetadataScope],
          ),
        ),
        throwsA(
          isA<ConnectorContentFetchException>().having(
            (error) => error.type,
            'type',
            ConnectorContentFetchErrorType.scopeMissing,
          ),
        ),
      );

      expect(signInAdapter.authorizationRequests, isEmpty);
      expect(httpClient.requests, isEmpty);
    });
  });

  group('GoogleDriveContentClient bounded downloads', () {
    for (final mode in ConnectorContentFetchMode.values) {
      test('stops and cancels on overflow for ${mode.name}', () async {
        final adapter = _FakeGoogleSignInAdapter()
          ..headerQueue.add({'Authorization': 'Bearer drive-token'});
        final transport = _QueueHttpClient();
        var chunksRead = 0;
        var cancelled = false;
        Stream<List<int>> chunks() async* {
          try {
            for (var i = 0; i < 100; i++) {
              chunksRead++;
              yield Uint8List.fromList([i, i, i, i]);
            }
          } finally {
            cancelled = true;
          }
        }

        transport.responses.add(_jsonResponse({'size': '400'}));
        transport.mediaResponse = http.StreamedResponse(
          chunks(),
          200,
          headers: {'content-type': 'application/pdf'},
        );
        final client = GoogleDriveContentClient(
          GoogleConnectorClientFactory(
            signInAdapter: adapter,
            httpClientFactory: () => transport,
          ),
        );
        final result =
            await client.fetchContent(_driveRequest(mode: mode, maxBytes: 4))
                as ConnectorBinaryFileContentResult;
        expect(result.bytes, [0, 0, 0, 0]);
        expect(result.truncated, isTrue);
        expect(result.totalBytes, 400);
        expect(chunksRead, lessThanOrEqualTo(2));
        expect(cancelled, isTrue);
        expect(transport.requests.first.url.queryParameters['fields'], 'size');
        expect(adapter.authorizationRequests.single.promptIfNecessary, isFalse);
      });
    }

    test(
      'an exact byte limit is complete and typed chunks are retained',
      () async {
        final adapter = _FakeGoogleSignInAdapter()
          ..headerQueue.add({'Authorization': 'Bearer drive-token'});
        final transport = _QueueHttpClient()
          ..responses.addAll([
            _jsonResponse({'size': '4'}),
            http.StreamedResponse(
              Stream.value(Uint8List.fromList([1, 2, 3, 4])),
              200,
              headers: {'content-type': 'application/pdf'},
            ),
          ]);
        final client = GoogleDriveContentClient(
          GoogleConnectorClientFactory(
            signInAdapter: adapter,
            httpClientFactory: () => transport,
          ),
        );
        final result =
            await client.fetchContent(_driveRequest(maxBytes: 4))
                as ConnectorBinaryFileContentResult;
        expect(result.bytes, [1, 2, 3, 4]);
        expect(result.truncated, isFalse);
        expect(result.totalBytes, 4);
      },
    );
  });
}

ConnectorContentProviderRequest _driveRequest({
  ConnectorContentFetchMode mode = ConnectorContentFetchMode.preview,
  int maxBytes = 4,
}) => ConnectorContentProviderRequest(
  accountId: 1,
  accountUuid: 'drive-account',
  providerAccountIdHash: _gmailIdentity.providerAccountIdHash,
  provider: ConnectorProviderType.googleDrive,
  itemKind: ConnectorItemKind.file,
  providerItemId: 'file-1',
  grantedScopes: const [google_drive.DriveApi.driveReadonlyScope],
  mode: mode,
  maxChars: 6000,
  maxBytes: maxBytes,
  mimeType: 'application/pdf',
  cancellationToken: const ConnectorContentFetchCancellationToken(),
);

ConnectorContentProviderRequest _contentRequest({
  required ConnectorItemKind itemKind,
  required String providerItemId,
  String? threadProviderItemId,
  String? mimeType = 'message/rfc822',
  List<String> grantedScopes = const [google_gmail.GmailApi.gmailReadonlyScope],
}) {
  return ConnectorContentProviderRequest(
    accountId: 1,
    accountUuid: 'gmail-account-local',
    providerAccountIdHash: _gmailIdentity.providerAccountIdHash,
    provider: ConnectorProviderType.gmail,
    itemKind: itemKind,
    providerItemId: providerItemId,
    threadProviderItemId: threadProviderItemId,
    grantedScopes: grantedScopes,
    mode: ConnectorContentFetchMode.preview,
    maxChars: 6000,
    maxBytes: 128000,
    cancellationToken: const ConnectorContentFetchCancellationToken(),
    mimeType: mimeType,
  );
}

String _gmailData(String value) {
  return base64Encode(
    utf8.encode(value),
  ).replaceAll('+', '-').replaceAll('/', '_').replaceAll('=', '');
}

class _FakeGoogleSignInAdapter implements GoogleConnectorSignInAdapter {
  final headerQueue = <Map<String, String>?>[];
  final authorizationRequests = <_AuthorizationRequest>[];

  @override
  GoogleConnectorSignInIdentity? get currentIdentity => _gmailIdentity;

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
  http.StreamedResponse? mediaResponse;
  final responses = <http.StreamedResponse>[];
  final requests = <http.BaseRequest>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests.add(request);
    if (request.url.queryParameters['alt'] == 'media' &&
        mediaResponse != null) {
      return mediaResponse!;
    }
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
