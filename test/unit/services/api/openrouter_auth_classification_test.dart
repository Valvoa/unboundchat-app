// SPDX-License-Identifier: MIT
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_errors.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final (detail, expected) in [
    (
      'This model does not support tools',
      'This model does not support tool calling.',
    ),
    ('Unsupported image input', 'Not supported by current model'),
    (
      'PRIVATE_SENTINEL invalid parameter',
      'Invalid request. Please try again with different settings.',
    ),
  ]) {
    test('HTTP 400 uses localized guidance for $detail', () {
      final error = OpenRouterException(
        'Invalid request',
        code: ApiErrorCode.invalidRequest,
        statusCode: 400,
        rawMessage: detail,
      );
      expect(error.userMessage, expected);
      expect(error.userMessage, isNot(contains('PRIVATE_SENTINEL')));
    });
  }

  for (final status in [401, 403]) {
    test('$status is an authentication failure even with a generic body', () {
      final request = RequestOptions(path: '/chat/completions');
      final error = handleOpenRouterDioError(
        DioException.badResponse(
          statusCode: status,
          requestOptions: request,
          response: Response(
            requestOptions: request,
            statusCode: status,
            data: {
              'error': {'message': 'Request denied'},
            },
          ),
        ),
      );
      expect(error.code, ApiErrorCode.authError);
      expect(error.statusCode, status);
    });
  }
}
