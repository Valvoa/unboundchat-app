// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/network/http_client_factory.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/self_hosted/data/providers/self_hosted_providers.dart';
import 'package:unboundchat/services/api/codex_service.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/free_tier/free_tier_providers.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';

import 'free_tier_test_defaults.dart';
import 'mock_services.dart';
import 'test_provider_overrides.dart';

/// A stored key no log line, diagnostic or screen may ever contain.
const keySentinel = 'NOT-A-KEY-SENTINEL';

/// Which provider a catalog request reached, read from its host.
enum CatalogRoute { openRouter, openAi, google, freeTier }

/// One scripted provider answer.
typedef CatalogAnswer = ({int status, String body, String contentType});

/// A scripted answer; `null` simulates a refused connection.
typedef CatalogReply = CatalogAnswer?;

/// A provider rejecting the presented credential with HTTP 401 and JSON.
const CatalogAnswer keyRejected401 = (
  status: 401,
  body: '{"error":{"message":"No auth credentials found","code":401}}',
  contentType: 'application/json',
);

/// A web filter or CDN block page: HTML, 403, no credential discriminator.
const CatalogAnswer htmlBlockPage403 = (
  status: 403,
  body:
      '<!DOCTYPE html><html><head><title>Access denied</title></head>'
      '<body><h1>This site is blocked by your network policy</h1></body></html>',
  contentType: 'text/html; charset=utf-8',
);

/// Serves catalog requests from memory; the test owns every answer.
final class CatalogTransport implements HttpClientAdapter {
  CatalogTransport(this.reply);

  /// Current answer per route; tests may swap it between loads.
  CatalogReply Function(CatalogRoute route) reply;

  /// Requests per route, the evidence for automatic retries.
  final requests = <CatalogRoute, int>{};

  int get total => requests.values.fold(0, (sum, count) => sum + count);

  /// Every service built in the container gets this transport.
  HttpClientFactory get factory =>
      ([options]) => Dio(options)..httpClientAdapter = this;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final host = options.uri.host;
    final route = host.contains('openrouter')
        ? CatalogRoute.openRouter
        : host.contains('openai')
        ? CatalogRoute.openAi
        : host.contains('googleapis')
        ? CatalogRoute.google
        : CatalogRoute.freeTier;
    requests[route] = (requests[route] ?? 0) + 1;
    final answer = reply(route);
    if (answer == null) {
      throw const SocketException(
        'synthetic refusal',
        osError: OSError('refused', 111),
      );
    }
    return ResponseBody.fromBytes(
      utf8.encode(answer.body),
      answer.status,
      headers: {
        Headers.contentTypeHeader: [answer.contentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

/// Overrides that keep the real catalog notifier and the real provider
/// services: only storage, transport and free-tier admission are synthetic.
/// Starts from empty preferences, so no capability overrides are stored.
({List<Override> overrides, AppDatabase db}) keyRejectedOverrides({
  required CatalogTransport transport,
  Set<ApiProvider> keys = const {},
  bool freeTier = false,
  List<Override> extra = const [],
}) {
  SharedPreferences.setMockInitialValues({});
  final storage = MockSecureStorageService();
  final fixture = createTestOverrides(
    models: const [],
    hasApiKey: false,
    secureStorage: storage,
  );
  for (final provider in keys) {
    when(
      () => storage.getApiKey(provider),
    ).thenAnswer((_) async => keySentinel);
  }
  final replaced = {
    modelsNotifierProvider,
    modelsProvider,
    allModelsProvider,
    hasAnyApiKeyProvider,
    configuredProvidersProvider,
  };
  return (
    db: fixture.db,
    overrides: [
      ...fixture.overrides.where(
        (override) => !replaced.contains(override.origin),
      ),
      ...noSavedFreeTierAgentOverrides(),
      hasAnyApiKeyProvider.overrideWith((_) async => keys.isNotEmpty),
      configuredProvidersProvider.overrideWith((_) async => keys.toList()),
      httpClientFactoryProvider.overrideWithValue(transport.factory),
      freeTierOpenRouterServiceProvider.overrideWith(
        (_) async => freeTier
            ? (
                service: OpenRouterService.freeTier(
                  httpClientFactory: transport.factory,
                  deviceId: '00000000-0000-4000-8000-000000000001',
                  admissionToken: 'synthetic-admission',
                ),
                availability: FreeTierAvailability.available,
              )
            : (service: null, availability: FreeTierAvailability.unavailable),
      ),
      asyncCodexServiceProvider.overrideWith((_) async => null),
      if (!extra.any(
        (override) => override.origin == enabledSelfHostedEndpointsProvider,
      ))
        enabledSelfHostedEndpointsProvider.overrideWithValue(const []),
      ...extra,
    ],
  );
}

/// A catalog OpenRouter answers with one usable model (models and ZDR list).
const CatalogAnswer catalogWithOneModel = (
  status: 200,
  body:
      '{"data":[{"id":"synthetic/model","name":"Synthetic model",'
      '"context_length":8192,"pricing":{"prompt":"0","completion":"0"},'
      '"top_provider":{"context_length":8192}}]}',
  contentType: 'application/json',
);

/// Drives one catalog load on the fake clock: the transport needs pumped time.
Future<void> settleCatalogLoad(WidgetTester tester, Future<void> load) async {
  var done = false;
  unawaited(load.whenComplete(() => done = true));
  for (var i = 0; i < 200 && !done; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
  expect(done, isTrue, reason: 'the catalog load settles');
}

/// Captures every structured log line written while a test runs.
List<String> captureLogLines() {
  final lines = <String>[];
  AppLogger.instance.installSessionSink(lines.add);
  addTearDown(AppLogger.instance.clearSessionSink);
  return lines;
}
