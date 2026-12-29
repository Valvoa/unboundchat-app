// SPDX-License-Identifier: MIT
import 'package:dio/dio.dart';

import 'openrouter_errors.dart';

/// Whether a catalog id can be used for synchronous interactive chat.
/// Unknown variants remain eligible; only the batch variant is excluded.
bool isInteractiveOpenRouterModel(String id) =>
    !id.split(':').skip(1).contains('batch');

/// Rejects batch variants at the shared completion transport boundary.
bool rejectNonInteractiveOpenRouterModel(
  Object? body,
  RequestOptions options,
  RequestInterceptorHandler handler,
) {
  final model = body is Map ? body['model'] : null;
  if (model is! String || isInteractiveOpenRouterModel(model)) return false;
  handler.reject(
    DioException(
      requestOptions: options,
      error: OpenRouterException(
        'Model is not interactive',
        code: ApiErrorCode.invalidRequest,
      ),
    ),
  );
  return true;
}
