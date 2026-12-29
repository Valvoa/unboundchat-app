// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/features/self_hosted/data/repositories/self_hosted_endpoint_repository.dart';
import 'package:unboundchat/features/self_hosted/domain/models/self_hosted_api_key_edit.dart';
import 'package:unboundchat/features/self_hosted/domain/models/self_hosted_endpoint.dart';
import 'package:unboundchat/services/api/self_hosted_service.dart';

import '../../helpers/silent_error_log_capture.dart';
import '../../helpers/mock_secure_storage_service.dart';

class _Preferences extends Mock implements SharedPreferences {}

class _Transport implements HttpClientAdapter {
  final sent = <RequestOptions>[];
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? body,
    Future<void>? cancelFuture,
  ) async {
    sent.add(options);
    return ResponseBody.fromString(
      'data: [DONE]\n\n',
      200,
      headers: {
        Headers.contentTypeHeader: ['text/event-stream'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final committed in [false, true]) {
    test(
      'interrupted origin change never sends old secret to new origin (commit=$committed)',
      () async {
        final prefs = _Preferences();
        final storage = MockSecureStorageService();
        final values = <String, String>{};
        final secrets = <String, String>{};
        var interrupt = false;
        var reloadFails = false;
        when(
          () => prefs.getString(any()),
        ).thenAnswer((call) => values[call.positionalArguments.single]);
        when(() => prefs.reload()).thenAnswer((_) async {
          if (reloadFails) {
            reloadFails = false;
            throw StateError('Synthetic interrupted verification');
          }
        });
        when(() => prefs.setString(any(), any())).thenAnswer((call) async {
          final key = call.positionalArguments[0] as String;
          final value = call.positionalArguments[1] as String;
          if (interrupt && key == 'self_hosted_endpoints') {
            interrupt = false;
            if (committed) values[key] = value;
            reloadFails = true;
            return true;
          }
          values[key] = value;
          return true;
        });
        when(
          () => storage.read(any()),
        ).thenAnswer((call) async => secrets[call.positionalArguments.single]);
        when(() => storage.write(any(), any())).thenAnswer((call) async {
          secrets[call.positionalArguments[0] as String] =
              call.positionalArguments[1] as String;
        });
        when(() => storage.delete(any())).thenAnswer((call) async {
          secrets.remove(call.positionalArguments.single);
        });
        SelfHostedEndpointRepository open() => SelfHostedEndpointRepository(
          secureStorage: storage,
          preferences: () async => prefs,
        );
        final repo = open();
        final original = await repo.addEndpoint(
          name: 'Synthetic',
          baseUrl: 'https://origin-a.test/v1',
          apiKey: 'synthetic-old',
        );
        final logs = SilentErrorLogCapture()..install();
        addTearDown(logs.clear);
        interrupt = true;
        await expectLater(
          repo.updateEndpoint(
            original.copyWith(baseUrl: 'https://origin-b.test/v1'),
            apiKeyEdit: SelfHostedApiKeyEdit.replace('synthetic-new'),
          ),
          throwsStateError,
        );
        logs.expectFailure(
          event: 'ui.async_dependency.degraded',
          source: 'self_hosted_endpoint_repository',
          type: 'StateError',
        );
        // Reopen with no in-memory transaction state, as after process death.
        final restarted = open();
        final endpoint = (await restarted.getEndpoints()).single;
        final key = await restarted.getApiKey(endpoint.id);
        final transport = _Transport();
        final client = SelfHostedService(
          baseUrl: endpoint.baseUrl,
          apiKey: key,
          dio: Dio()..httpClientAdapter = transport,
        );
        await client
            .streamMessage(modelId: 'synthetic', messages: const [])
            .drain<void>();
        final request = transport.sent.single;
        expect(request.uri.host, committed ? 'origin-b.test' : 'origin-a.test');
        expect(
          request.headers['Authorization'],
          committed ? 'Bearer synthetic-new' : 'Bearer synthetic-old',
        );
        expect(secrets.values, [committed ? 'synthetic-new' : 'synthetic-old']);
        expect(logs.lines.join('\n'), isNot(contains('synthetic-old')));
        expect(logs.lines.join('\n'), isNot(contains('synthetic-new')));
      },
    );
  }

  test(
    'first read migrates legacy credential and keeps origin confirmation',
    () async {
      final endpoint = SelfHostedEndpoint.create(
        name: 'Legacy',
        baseUrl: 'https://origin-a.test',
      );
      SharedPreferences.setMockInitialValues({
        'self_hosted_endpoints': jsonEncode([endpoint.toJson()]),
      });
      final storage = MockSecureStorageService();
      final secrets = {'self_hosted_key_${endpoint.id}': 'synthetic-old'};
      when(
        () => storage.read(any()),
      ).thenAnswer((call) async => secrets[call.positionalArguments.single]);
      when(() => storage.write(any(), any())).thenAnswer((call) async {
        secrets[call.positionalArguments[0] as String] =
            call.positionalArguments[1] as String;
      });
      when(() => storage.delete(any())).thenAnswer((call) async {
        secrets.remove(call.positionalArguments.single);
      });
      final repo = SelfHostedEndpointRepository(secureStorage: storage);
      final migrated = (await repo.getEndpoints()).single;
      expect(migrated.credentialId, isNotEmpty);
      expect(await repo.getApiKey(endpoint.id), 'synthetic-old');
      expect(secrets.containsKey('self_hosted_key_${endpoint.id}'), isFalse);
      await expectLater(
        repo.updateEndpoint(
          migrated.copyWith(baseUrl: 'https://origin-b.test'),
          apiKeyEdit: const SelfHostedApiKeyEdit.keep(),
        ),
        throwsStateError,
      );
      await repo.updateEndpoint(
        migrated.copyWith(baseUrl: 'https://origin-b.test'),
        apiKeyEdit: const SelfHostedApiKeyEdit.keep(
          confirmReuseAcrossOrigins: true,
        ),
      );
      expect(await repo.getApiKey(endpoint.id), 'synthetic-old');
    },
  );
}
