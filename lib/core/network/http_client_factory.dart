// SPDX-License-Identifier: MIT
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Creates an independent transport with the owner's base options.
typedef HttpClientFactory = Dio Function([BaseOptions? options]);

/// Owners retain their adapter configuration and interceptor order. No shared
/// mutable client, interceptors, timeout policy or credentials are introduced.
Dio createHttpClient([BaseOptions? options]) => Dio(options);

/// Override this seam to supply transports throughout a provider container.
final httpClientFactoryProvider = Provider<HttpClientFactory>(
  (_) => createHttpClient,
);
