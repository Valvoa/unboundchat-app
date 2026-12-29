// SPDX-License-Identifier: MIT
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/settings/data/repositories/api_key_repository_impl.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart'
    show ApiProvider;

import '../../helpers/mock_secure_storage_service.dart';

class RouteKeyFixture {
  RouteKeyFixture({bool timesOut = false}) {
    registerFallbackValue(ApiProvider.openRouter);
    when(() => storage.read(any())).thenAnswer(
      (call) async => values[call.positionalArguments.first as String],
    );
    when(() => storage.write(any(), any())).thenAnswer((call) async {
      values[call.positionalArguments[0] as String] =
          call.positionalArguments[1] as String;
    });
    when(() => storage.delete(any())).thenAnswer((call) async {
      values.remove(call.positionalArguments.first as String);
    });
    when(() => storage.getApiKey(any())).thenAnswer(
      (call) async => keys[call.positionalArguments.first as ApiProvider],
    );
    when(() => storage.hasApiKey(any())).thenAnswer(
      (call) async =>
          keys.containsKey(call.positionalArguments.first as ApiProvider),
    );
    when(() => storage.saveApiKey(any(), any())).thenAnswer((call) async {
      keys[call.positionalArguments[0] as ApiProvider] =
          call.positionalArguments[1] as String;
    });
    when(() => storage.deleteApiKey(any())).thenAnswer((call) async {
      keys.remove(call.positionalArguments.first as ApiProvider);
    });
    when(
      () => storage.getConfiguredProviders(),
    ).thenAnswer((_) async => keys.keys.toList());
    repository = ApiKeyRepositoryImpl(
      storage: storage,
      dio: Dio()..httpClientAdapter = _RouteKeyEndpoint(timesOut),
    );
  }

  final storage = MockSecureStorageService();
  final values = <String, String>{};
  final keys = <ApiProvider, String>{};
  late final ApiKeyRepositoryImpl repository;

  String? get saved => keys[ApiProvider.openRouter];
  set saved(String? value) {
    if (value == null) {
      keys.remove(ApiProvider.openRouter);
    } else {
      keys[ApiProvider.openRouter] = value;
    }
  }
}

class _RouteKeyEndpoint implements HttpClientAdapter {
  _RouteKeyEndpoint(this.timesOut);
  final bool timesOut;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (timesOut) {
      throw DioException(
        requestOptions: options,
        type: DioExceptionType.receiveTimeout,
      );
    }
    return ResponseBody.fromString(
      '{"data":{}}',
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

Future<void> deleteRouteKey(WidgetTester tester) async {
  final delete = find.text('Delete');
  await tester.ensureVisible(delete);
  await tester.tap(delete);
  await tester.pumpAndSettle();
  await tester.tap(find.text('Delete').last);
  await tester.pumpAndSettle();
}
