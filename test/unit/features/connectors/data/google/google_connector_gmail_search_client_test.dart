// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:googleapis/gmail/v1.dart' as google_gmail;
import 'package:http/http.dart' as http;
import 'package:unboundchat/features/connectors/data/google/google_connector_client_factory.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_gmail_search_client.dart';
import 'package:unboundchat/features/connectors/data/sync/connector_metadata_sync_models.dart';
import 'package:unboundchat/features/connectors/domain/models/connector_models.dart';

const _gmailIdentity = GoogleConnectorSignInIdentity(
  id: 'gmail-account-1',
  email: 'gmail@example.com',
);

void main() {
  group('GoogleGmailSearchClient', () {
    late _FakeGoogleSignInAdapter signInAdapter;
    late _QueueHttpClient httpClient;
    late GoogleGmailSearchClient client;

    setUp(() {
      signInAdapter = _FakeGoogleSignInAdapter();
      httpClient = _QueueHttpClient();
      final factory = GoogleConnectorClientFactory(
        signInAdapter: signInAdapter,
        httpClientFactory: () => httpClient,
      );
      client = GoogleGmailSearchClient(factory);
    });

    test(
      'searches threads with q, dates, labels and metadata-only detail fetches',
      () async {
        signInAdapter.headerQueue.add({'Authorization': 'Bearer gmail-token'});
        httpClient.responses
          ..add(
            _jsonResponse({
              'nextPageToken': 'gmail-search-page-2',
              'threads': [
                {'id': 'gmail-thread-1'},
              ],
            }),
          )
          ..add(
            _jsonResponse({
              'id': 'gmail-thread-1',
              'historyId': '2001',
              'snippet': 'Bounded Gmail search snippet',
              'messages': [
                {
                  'id': 'gmail-message-1',
                  'threadId': 'gmail-thread-1',
                  'historyId': '1001',
                  'internalDate': '1782288000000',
                  'labelIds': ['INBOX', 'IMPORTANT'],
                  'snippet': 'First message snippet',
                  'payload': {
                    'headers': [
                      {'name': 'Subject', 'value': 'Search result subject'},
                      {
                        'name': 'From',
                        'value': 'Ada Example <ada@example.test>',
                      },
                      {
                        'name': 'Date',
                        'value': 'Wed, 24 Jun 2026 09:00:00 +0000',
                      },
                    ],
                  },
                },
              ],
            }),
          );

        final result = await client.search(
          _request(
            query: ' from:ada@example.test\r\nquarterly ',
            startDate: DateTime.utc(2026, 6),
            endDate: DateTime.utc(2026, 6, 24),
            labelIds: const {'INBOX', 'IMPORTANT'},
            maxResults: 3,
          ),
        );

        expect(result.hasMore, isTrue);
        expect(result.items, hasLength(1));
        final item = result.items.single;
        expect(item.kind, ConnectorItemKind.thread);
        expect(item.providerItemId, 'gmail-thread-1');
        expect(item.title, 'Search result subject');
        expect(item.snippet, 'Bounded Gmail search snippet');
        expect(item.metadata?['labelIds'], ['IMPORTANT', 'INBOX']);
        expect(item.metadata?['messageCount'], 1);
        expect(
          item.metadata?['senderDisplaySummary'],
          'Ada Example @example.test',
        );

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

        final listQuery = httpClient.requests[0].url.queryParameters;
        final listQueryAll = httpClient.requests[0].url.queryParametersAll;
        final getQuery = httpClient.requests[1].url.queryParameters;
        final getQueryAll = httpClient.requests[1].url.queryParametersAll;
        expect(httpClient.requests[0].url.path, endsWith('/threads'));
        expect(listQuery['maxResults'], '3');
        expect(listQuery['includeSpamTrash'], 'false');
        expect(
          listQuery['q'],
          'from:ada@example.test quarterly after:2026/06/01 before:2026/06/25',
        );
        expect(listQueryAll['labelIds'], ['IMPORTANT', 'INBOX']);
        expect(listQuery['fields'], contains('threads(id)'));
        expect(listQuery['fields'], isNot(contains('messages(')));
        expect(
          httpClient.requests[1].url.path,
          endsWith('/threads/gmail-thread-1'),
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
          httpClient.requests.map((request) => request.url.path).join('\n'),
          isNot(
            anyOf(contains('/drafts'), contains('/send'), contains('/modify')),
          ),
        );
      },
    );

    test('fails before auth when Gmail readonly scope is missing', () async {
      await expectLater(
        client.search(
          _request(
            query: 'quarterly',
            grantedScopes: const [google_gmail.GmailApi.gmailMetadataScope],
          ),
        ),
        throwsA(
          isA<ConnectorMetadataSyncException>().having(
            (error) => error.type,
            'type',
            ConnectorMetadataSyncErrorType.scopeMissing,
          ),
        ),
      );

      expect(signInAdapter.authorizationRequests, isEmpty);
      expect(httpClient.requests, isEmpty);
    });

    test('normalizes Gmail search queries without retaining unsafe tokens', () {
      expect(
        normalizeGmailSearchQuery('  hello\r\nworld\tfrom:ada@example.test  '),
        'hello world from:ada@example.test',
      );
      expect(normalizeGmailSearchQuery('Bearer ya29.private'), isNull);
      expect(normalizeGmailSearchQuery('access_token=private'), isNull);
      expect(normalizeGmailSearchQuery(''), isNull);
      expect(
        normalizeGmailSearchQuery(List.filled(300, 'x').join()),
        hasLength(256),
      );
    });

    test('rejects unsafe labels before making provider requests', () async {
      signInAdapter.headerQueue.add({'Authorization': 'Bearer gmail-token'});

      await expectLater(
        client.search(
          _request(query: 'quarterly', labelIds: const {'INBOX', 'bad:label'}),
        ),
        throwsA(
          isA<ConnectorMetadataSyncException>().having(
            (error) => error.type,
            'type',
            ConnectorMetadataSyncErrorType.validation,
          ),
        ),
      );

      expect(httpClient.requests, isEmpty);
    });
  });
}

GoogleGmailSearchRequest _request({
  required String query,
  DateTime? startDate,
  DateTime? endDate,
  Set<String> labelIds = const {},
  int maxResults = 10,
  List<String> grantedScopes = const [google_gmail.GmailApi.gmailReadonlyScope],
}) {
  return GoogleGmailSearchRequest(
    account: ConnectorMetadataSyncAccount(
      id: 1,
      accountUuid: 'account-gmail',
      providerAccountIdHash: _gmailIdentity.providerAccountIdHash,
      provider: ConnectorProviderType.gmail,
      grantedScopes: grantedScopes,
    ),
    query: query,
    startDate: startDate,
    endDate: endDate,
    labelIds: labelIds,
    maxResults: maxResults,
    cancellationToken: ConnectorMetadataSyncCancellationToken(),
  );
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
  final responses = <http.StreamedResponse>[];
  final requests = <http.BaseRequest>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests.add(request);
    if (responses.isEmpty) return _jsonResponse({'threads': const []});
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
