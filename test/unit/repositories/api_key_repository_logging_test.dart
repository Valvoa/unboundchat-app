// SPDX-License-Identifier: MIT
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/settings/data/repositories/api_key_repository_impl.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';

import '../../helpers/mock_secure_storage_service.dart';

class _MockDio extends Mock implements Dio {}

void main() {
  setUpAll(() {
    registerFallbackValue(Options());
  });

  test(
    'OpenRouter validation transport failure is logged without the key',
    () async {
      final dio = _MockDio();
      final storage = MockSecureStorageService();
      final repository = ApiKeyRepositoryImpl(storage: storage, dio: dio);
      final emittedLines = <String>[];
      const apiKey = 'sk-private-key-must-not-appear';
      final failure = DioException(
        requestOptions: RequestOptions(path: '/api/v1/models'),
        type: DioExceptionType.connectionError,
        message: 'network unavailable',
      );

      AppLogger.instance.installSessionSink(emittedLines.add);
      addTearDown(AppLogger.instance.clearSessionSink);

      when(
        () => dio.get(
          any(),
          options: any(named: 'options'),
          cancelToken: any(named: 'cancelToken'),
        ),
      ).thenThrow(failure);

      await expectLater(
        repository.validateApiKey(ApiProvider.openRouter, apiKey),
        throwsA(same(failure)),
      );
      final failureEvents = emittedLines
          .where(
            (line) =>
                line.contains(LogEvents.settingsApiKeyValidationDegraded.id),
          )
          .toList();
      expect(failureEvents, hasLength(1));
      expect(failureEvents.single, contains('provider=open_router'));
      expect(failureEvents.single, contains('errorType=DioException'));
      expect(failureEvents.single, isNot(contains(apiKey)));
      expect(failureEvents.single, isNot(contains(failure.message!)));
    },
  );
}
