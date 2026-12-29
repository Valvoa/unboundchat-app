// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/api/self_hosted_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

class _StalledAdapter implements HttpClientAdapter {
  final response = Completer<ResponseBody>();
  RequestOptions? request;
  bool cancelled = false;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) {
    request = options;
    unawaited(cancelFuture?.then((_) => cancelled = true));
    return response.future;
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  testWidgets('catalog wall deadline cancels a server that never responds', (
    tester,
  ) async {
    final adapter = _StalledAdapter();
    final dio = Dio()..httpClientAdapter = adapter;
    final service = SelfHostedService(
      baseUrl: 'http://localhost:1234/v1',
      dio: dio,
    );
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final load = service.getModels(
      endpointId: 'synthetic',
      endpointName: 'private',
    );
    var settled = false;
    Object? failure;
    final observed = load.then<void>(
      (_) => settled = true,
      onError: (Object error, StackTrace stackTrace) {
        failure = error;
        settled = true;
      },
    );
    try {
      for (var tick = 0; tick < 20 && adapter.request == null; tick++) {
        await tester.pump(const Duration(milliseconds: 1));
      }
      expect(adapter.request?.path, '/models');
      await tester.pump(const Duration(seconds: 9));
      expect(adapter.cancelled, isFalse);
      await tester.pump(const Duration(seconds: 1));
      expect(settled, isTrue);
      await observed;
      expect(failure, isA<TimeoutException>());
      expect(adapter.cancelled, isTrue);
      expect(adapter.request?.receiveTimeout, const Duration(seconds: 10));
      expect(adapter.request?.sendTimeout, const Duration(seconds: 10));
      expect(dio.options.receiveTimeout, const Duration(seconds: 300));
      expect(
        logs,
        contains(
          allOf(
            contains('event=api.http_request.timed_out'),
            contains('operation=model_catalog'),
            contains('errorCode=operation_timed_out'),
          ),
        ),
      );
      adapter.response.complete(
        ResponseBody.fromString(
          '{"data":[]}',
          200,
          headers: {
            'content-type': ['application/json'],
          },
        ),
      );
      await tester.pump();
      expect(
        logs.where((line) => line.contains('event=api.model_catalog.ok')),
        isEmpty,
      );
    } finally {
      if (!adapter.response.isCompleted) {
        adapter.response.complete(
          ResponseBody.fromString(
            '{"data":[]}',
            200,
            headers: {
              'content-type': ['application/json'],
            },
          ),
        );
      }
      await tester.pump(const Duration(milliseconds: 1));
      await observed;
      dio.close(force: true);
    }
  });
}
