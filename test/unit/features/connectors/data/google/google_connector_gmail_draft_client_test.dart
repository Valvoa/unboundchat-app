// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:googleapis/gmail/v1.dart' as google_gmail;
import 'package:http/http.dart' as http;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/agent/domain/agent_email_draft.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_client_factory.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_gmail_draft_client.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_metadata_repository.dart';
import 'package:unboundchat/features/connectors/domain/google_connector_scope_registry.dart';
import 'package:unboundchat/features/connectors/domain/models/connector_models.dart';

import '../../../../../helpers/test_database.dart';

const _gmailIdentity = GoogleConnectorSignInIdentity(
  id: 'gmail-account-1',
  email: 'sender@example.com',
);

void main() {
  group('GoogleGmailDraftCreateClient', () {
    late AppDatabase db;
    late ConnectorMetadataRepository metadataRepository;
    late _FakeGoogleSignInAdapter signInAdapter;
    late _QueueHttpClient httpClient;
    late GoogleGmailDraftCreateClient client;

    setUp(() {
      db = createTestDatabase();
      metadataRepository = ConnectorMetadataRepository(db);
      signInAdapter = _FakeGoogleSignInAdapter();
      httpClient = _QueueHttpClient();
      client = GoogleGmailDraftCreateClient(
        clientFactory: GoogleConnectorClientFactory(
          signInAdapter: signInAdapter,
          httpClientFactory: () => httpClient,
        ),
        metadataRepository: metadataRepository,
      );
    });

    tearDown(() async {
      await db.close();
    });

    test('creates provider drafts with Gmail compose scope only', () async {
      final account = await _seedGmailAccount(metadataRepository);
      signInAdapter.headerQueue.add(_authHeaders());
      httpClient.responses.add(
        _jsonResponse({
          'id': 'provider-draft-1',
          'message': {'id': 'provider-message-1'},
        }),
      );

      final result = await client.createDraft(
        GmailDraftCreateRequest(accountId: account.id, draft: _draft()),
      );

      expect(result.ok, isTrue, reason: result.data.toString());
      expect(result.data['status'], 'executed');
      expect(result.data['provider'], ConnectorProviderType.gmail.storageValue);
      expect(result.data['recipient_count'], 2);
      expect(jsonEncode(result.data), isNot(contains('recipient@example.com')));
      expect(jsonEncode(result.data), isNot(contains('Private Subject')));
      expect(jsonEncode(result.data), isNot(contains('Private body')));
      expect(jsonEncode(result.data), isNot(contains('provider-draft-1')));

      expect(signInAdapter.authorizationRequests.single.scopes, [
        google_gmail.GmailApi.gmailComposeScope,
      ]);
      expect(
        signInAdapter.authorizationRequests.single.scopes,
        isNot(
          contains(
            anyOf(
              google_gmail.GmailApi.gmailReadonlyScope,
              google_gmail.GmailApi.gmailSendScope,
              google_gmail.GmailApi.gmailModifyScope,
              google_gmail.GmailApi.mailGoogleComScope,
            ),
          ),
        ),
      );

      expect(httpClient.requests, hasLength(1));
      final request = httpClient.requests.single;
      expect(request.method, 'POST');
      expect(request.url.path, endsWith('/gmail/v1/users/me/drafts'));
      expect(
        request.url.path,
        isNot(anyOf(contains('/send'), contains('/modify'))),
      );
      final body =
          jsonDecode(utf8.decode(request.bodyBytes)) as Map<String, dynamic>;
      final message = body['message'] as Map<String, dynamic>;
      final raw = _decodeBase64Url(message['raw']!.toString());
      expect(raw, contains('To: recipient@example.com'));
      expect(raw, contains('Cc: cc@example.com'));
      expect(raw, contains('Subject: Private Subject'));
      expect(raw, contains('Private body'));
    });

    test('fails before auth when Gmail compose scope is missing', () async {
      final account = await _seedGmailAccount(
        metadataRepository,
        grantedScopes: const [google_gmail.GmailApi.gmailReadonlyScope],
      );

      final validation = await client.validateCreateDraft(
        GmailDraftCreateRequest(accountId: account.id, draft: _draft()),
      );
      final result = await client.createDraft(
        GmailDraftCreateRequest(accountId: account.id, draft: _draft()),
      );

      expect(validation.ok, isFalse);
      expect(validation.errorType, GmailDraftCreateErrorType.scopeMissing);
      expect(result.ok, isFalse);
      expect(result.errorType, GmailDraftCreateErrorType.scopeMissing);
      expect(signInAdapter.authorizationRequests, isEmpty);
      expect(httpClient.requests, isEmpty);
    });

    test('rejects unsupported attachments before provider requests', () async {
      final account = await _seedGmailAccount(metadataRepository);
      final draft = _draft(
        attachments: const [
          AgentEmailDraftAttachmentMetadata(
            fileName: 'report.pdf',
            mimeType: 'application/pdf',
            sizeBytes: 128,
          ),
        ],
      );

      final result = await client.createDraft(
        GmailDraftCreateRequest(accountId: account.id, draft: draft),
      );

      expect(result.ok, isFalse);
      expect(
        result.errorType,
        GmailDraftCreateErrorType.unsupportedAttachments,
      );
      expect(signInAdapter.authorizationRequests, isEmpty);
      expect(httpClient.requests, isEmpty);
    });
  });
}

AgentEmailDraft _draft({
  List<AgentEmailDraftAttachmentMetadata> attachments = const [],
}) {
  return AgentEmailDraft(
    to: const ['recipient@example.com'],
    cc: const ['cc@example.com'],
    subject: 'Private Subject',
    body: 'Private body',
    attachments: attachments,
    status: AgentEmailDraftStatus.ready,
  );
}

Future<ConnectorAccount> _seedGmailAccount(
  ConnectorMetadataRepository repository, {
  List<String>? grantedScopes,
}) {
  return repository.upsertAccount(
    provider: ConnectorProviderType.gmail.storageValue,
    providerAccountIdHash: _gmailIdentity.providerAccountIdHash,
    displayEmail: 'sender@example.com',
    displayName: 'Gmail Sender',
    grantedScopes:
        grantedScopes ??
        GoogleConnectorOperation.gmailDraftCreate.requiredScopes,
  );
}

Map<String, String> _authHeaders() {
  return const {'Authorization': 'Bearer gmail-compose-token'};
}

String _decodeBase64Url(String value) {
  final padded = value.padRight(
    value.length + ((4 - value.length % 4) % 4),
    '=',
  );
  return utf8.decode(base64Url.decode(padded));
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
  final requests = <_CapturedRequest>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final bodyBytes = await request.finalize().fold<List<int>>(
      <int>[],
      (previous, chunk) => previous..addAll(chunk),
    );
    requests.add(
      _CapturedRequest(
        method: request.method,
        url: request.url,
        bodyBytes: bodyBytes,
      ),
    );
    if (responses.isEmpty) return _jsonResponse(const {});
    return responses.removeAt(0);
  }
}

class _CapturedRequest {
  const _CapturedRequest({
    required this.method,
    required this.url,
    required this.bodyBytes,
  });

  final String method;
  final Uri url;
  final List<int> bodyBytes;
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
