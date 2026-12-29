// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/features/settings/presentation/providers/api_key_provider.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/features/settings/data/repositories/api_key_repository_impl.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';

import '../../helpers/mock_secure_storage_service.dart';

// Bypass the widget binding's fake transport for the loopback socket proof.
class _RealHttp extends HttpOverrides {}

class _StalledTransport implements HttpClientAdapter {
  final entered = Completer<void>();
  final cancelled = Completer<void>();
  RequestOptions? options;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) {
    this.options = options;
    cancelFuture?.then((_) {
      if (!cancelled.isCompleted) cancelled.complete();
    });
    entered.complete();
    return Completer<ResponseBody>().future;
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  test('owner retirement closes a stalled loopback HTTP socket', () async {
    await HttpOverrides.runWithHttpOverrides(() async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final requestReceived = Completer<void>();
      final disconnected = Completer<void>();
      final sockets = <Socket>[];
      final subscription = server.listen((socket) {
        sockets.add(socket);
        socket.listen(
          (_) {
            if (!requestReceived.isCompleted) requestReceived.complete();
          },
          onDone: () {
            if (!disconnected.isCompleted) disconnected.complete();
          },
        );
      });
      final dio = Dio()
        ..interceptors.add(
          InterceptorsWrapper(
            onRequest: (options, handler) {
              options.path = 'http://127.0.0.1:${server.port}/validation';
              options.queryParameters.clear();
              handler.next(options);
            },
          ),
        );
      final repository = ApiKeyRepositoryImpl(
        storage: MockSecureStorageService(),
        dio: dio,
      );
      final container = ProviderContainer(
        overrides: [
          apiKeyRepositoryProvider.overrideWithValue(repository),
          networkStatusProvider.overrideWithValue(NetworkStatus.online),
        ],
      );
      try {
        final result = container
            .read(apiKeyNotifierProvider.notifier)
            .saveAndValidate(ApiProvider.openRouter, 'private-canary');
        await requestReceived.future.timeout(const Duration(seconds: 2));
        container.dispose();
        await disconnected.future.timeout(const Duration(seconds: 2));
        await result;
      } finally {
        container.dispose();
        dio.close(force: true);
        for (final socket in sockets) {
          socket.destroy();
        }
        await subscription.cancel();
        await server.close();
      }
    }, _RealHttp());
  });

  testWidgets('retiring the validation owner cancels its transport', (
    tester,
  ) async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final transport = _StalledTransport();
    final repository = ApiKeyRepositoryImpl(
      storage: MockSecureStorageService(),
      dio: Dio()..httpClientAdapter = transport,
    );
    final container = ProviderContainer(
      overrides: [
        apiKeyRepositoryProvider.overrideWithValue(repository),
        networkStatusProvider.overrideWithValue(NetworkStatus.online),
      ],
    );
    final result = container
        .read(apiKeyNotifierProvider.notifier)
        .saveAndValidate(ApiProvider.openRouter, 'private-canary');
    for (var i = 0; i < 10 && !transport.entered.isCompleted; i++) {
      await tester.pump(const Duration(milliseconds: 1));
    }
    expect(transport.entered.isCompleted, isTrue);
    container.dispose();
    await tester.pump();
    expect(transport.cancelled.isCompleted, isTrue);
    await result;
    expect(logs.join('\n'), contains('reason=request_cancelled'));
    expect(
      logs.join('\n'),
      contains('performance.bounded_operation.cancelled'),
    );
    expect(
      logs.join('\n'),
      isNot(contains('settings.api_key_validate.failed')),
    );
    expect(logs.join('\n'), isNot(contains('private-canary')));
  });

  for (final provider in ApiProvider.values) {
    testWidgets('$provider deadline terminates the validation transport', (
      tester,
    ) async {
      final transport = _StalledTransport();
      final dio = Dio()..httpClientAdapter = transport;
      final repository = ApiKeyRepositoryImpl(
        storage: MockSecureStorageService(),
        dio: dio,
      );
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      Object? failure;
      unawaited(
        repository
            .validateApiKey(provider, 'private-canary')
            .then<void>(
              (_) => fail('A stalled provider cannot validate credentials'),
              onError: (Object error) {
                failure = error;
              },
            ),
      );
      for (var i = 0; i < 10 && !transport.entered.isCompleted; i++) {
        await tester.pump(const Duration(milliseconds: 1));
      }
      expect(transport.entered.isCompleted, isTrue);
      await tester.pump(
        InteractionBudgets.provider + const Duration(seconds: 1),
      );
      expect(failure, isA<TimeoutException>());
      expect(transport.cancelled.isCompleted, isTrue);

      expect(transport.options?.receiveTimeout, isNotNull);
      expect(logs.join('\n'), contains('timedOut=true'));
      expect(logs.join('\n'), isNot(contains('private-canary')));
    });
  }
}
