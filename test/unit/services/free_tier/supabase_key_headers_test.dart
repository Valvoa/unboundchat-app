// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';
import 'package:unboundchat/services/free_tier/free_tier_service.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';

import '../../../helpers/deployment_fixtures.dart';

// Redirect to a run-owned loopback server; no external traffic is possible.
class _LoopbackClient extends Mock implements HttpClient {
  _LoopbackClient(this.inner, this.origin);
  final HttpClient inner;
  final Uri origin;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) =>
      inner.openUrl(method, origin.replace(path: url.path, query: url.query));

  @override
  void close({bool force = false}) => inner.close(force: force);
}

void main() {
  for (final key in [
    'fake-header.fake-legacy-payload.fake-signature',
    'sb_publishable_fake_test_key',
  ]) {
    test(
      'chat, status, admission and deletion send exact headers for $key',
      () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        final captured = <String, Map<String, String>>{};
        server.listen((request) async {
          captured[request.uri.path] = {
            'apikey': ?request.headers.value('apikey'),
            'Authorization': ?request.headers.value('authorization'),
          };
          await request.drain<void>();
          final path = request.uri.path;
          if (path.endsWith('/chat/completions')) {
            request.response.headers.contentType = ContentType(
              'text',
              'event-stream',
            );
            request.response.write('data: [DONE]\n\n');
          } else {
            request.response.headers.contentType = ContentType.json;
            request.response.write(
              jsonEncode(
                path.endsWith('/admission')
                    ? {'admission_token': 'a' * 43}
                    : path.endsWith('/delete-user')
                    ? {'success': true, 'status': 'completed'}
                    : {
                        'messages_used': 0,
                        'cost_usd': 0,
                        'is_exhausted': false,
                      },
              ),
            );
          }
          await request.response.close();
        });
        BackendBuildProfile.debugSelectedOverride =
            BackendBuildProfile.fromValues({
              ...DeploymentFixtures.values('production'),
              BackendBuildProfileDefines.supabaseUrl: 'https://fake.invalid',
              BackendBuildProfileDefines.supabasePublishableKey: key,
              BackendBuildProfileDefines.supabasePublishableKeySha256: sha256
                  .convert(utf8.encode(key))
                  .toString(),
            });
        addTearDown(() => BackendBuildProfile.debugSelectedOverride = null);
        final origin = Uri.parse('http://127.0.0.1:${server.port}');
        final inner = HttpClient();
        await HttpOverrides.runZoned(() async {
          final dio = Dio();
          addTearDown(() => dio.close(force: true));
          final chat = OpenRouterService.freeTier(
            deviceId: 'fake-device',
            dio: dio,
          );
          await chat
              .streamMessage(
                modelId: 'fake/model',
                messages: const [
                  ChatMessage(role: 'user', content: 'fake message'),
                ],
              )
              .drain<void>();
          final service = FreeTierService(deviceId: 'fake-device');
          expect((await service.getStatus()).messagesUsed, 0);
          expect(await service.issueAdmission(nonce: 'fake-nonce'), 'a' * 43);
          final client = SupabaseClient('https://fake.invalid', key);
          addTearDown(client.dispose);
          await SyncAuthService.resumeRemoteAccountDeletionForIntent(
            client,
            LocalDataAccountErasureIntent(
              identity: LocalDataIdentity.authenticated('fake-user'),
              capability: 'fake-capability',
            ),
          );
        }, createHttpClient: (_) => _LoopbackClient(inner, origin));
        addTearDown(() => inner.close(force: true));
        for (final path in [
          'chat/completions',
          'status',
          'admission',
          'delete-user',
        ]) {
          final actual = captured.entries
              .singleWhere((entry) => entry.key.endsWith('/$path'))
              .value;
          expect(
            actual,
            key.startsWith('sb_publishable_')
                ? {'apikey': key}
                : {
                    if (path == 'delete-user') 'apikey': key,
                    'Authorization': 'Bearer $key',
                  },
            reason: path,
          );
        }
      },
    );
  }
}
