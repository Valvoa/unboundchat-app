// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/network/http_client_factory.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../storage/secure_storage_provider.dart';
import '../storage/secure_storage_service.dart';
import 'api_logging_interceptor.dart';

const codexOAuthClientId = 'app_EMoamEEZ73f0CkXaXp7hrann';
const _authOrigin = 'https://auth.openai.com';

final codexAuthProvider = Provider<CodexAuthService>((ref) {
  final service = CodexAuthService(
    storage: ref.watch(secureStorageProvider),
    httpClientFactory: ref.watch(httpClientFactoryProvider),
  );
  ref.onDispose(service.close);
  return service;
});

/// A public user code; the device authorization secret is kept in memory.
class CodexDeviceChallenge {
  CodexDeviceChallenge({
    required this.userCode,
    required this.deviceAuthId,
    required this.interval,
  });

  final String userCode;
  final String deviceAuthId;
  final Duration interval;
  Uri get verificationUri => Uri.parse('$_authOrigin/codex/device');
}

/// One account-scoped OAuth access and rotating refresh token pair.
class CodexCredentials {
  CodexCredentials({required this.accessToken, required this.refreshToken});

  final String accessToken;
  final String refreshToken;

  DateTime? get expiresAt {
    final exp = _jwtClaims(accessToken)['exp'];
    return exp is num
        ? DateTime.fromMillisecondsSinceEpoch(exp.toInt() * 1000, isUtc: true)
        : null;
  }

  String? get accountId {
    final auth = _jwtClaims(accessToken)['https://api.openai.com/auth'];
    return auth is Map ? auth['chatgpt_account_id'] as String? : null;
  }

  String? get residency {
    final auth = _jwtClaims(accessToken)['https://api.openai.com/auth'];
    if (auth is! Map) return null;
    return (auth['chatgpt_data_residency'] ?? auth['chatgpt_compute_residency'])
        as String?;
  }

  String encode() =>
      jsonEncode({'access_token': accessToken, 'refresh_token': refreshToken});

  static CodexCredentials? decode(String? raw) {
    if (raw == null) return null;
    try {
      final json = jsonDecode(raw);
      if (json is! Map) {
        throw const FormatException('Invalid ChatGPT credential value');
      }
      final access = json['access_token'];
      final refresh = json['refresh_token'];
      if (access is! String ||
          access.isEmpty ||
          refresh is! String ||
          refresh.isEmpty) {
        throw const FormatException('Incomplete ChatGPT credentials');
      }
      return CodexCredentials(accessToken: access, refreshToken: refresh);
    } on Object {
      throw StateError(
        'Stored ChatGPT credentials are invalid. Sign in again.',
      );
    }
  }
}

Map<String, dynamic> _jwtClaims(String token) {
  try {
    final segments = token.split('.');
    if (segments.length < 2) return const {};
    final decoded = jsonDecode(
      utf8.decode(base64Url.decode(base64Url.normalize(segments[1]))),
    );
    return decoded is Map<String, dynamic> ? decoded : const {};
  } on Object {
    throw StateError('ChatGPT session is invalid. Sign in again.');
  }
}

/// OAuth device authorization and rotating token storage for this app's
/// current local-data partition. No token or upstream response body is logged.
class CodexAuthService {
  CodexAuthService({
    required this.storage,
    Dio? dio,
    HttpClientFactory httpClientFactory = createHttpClient,
  }) : _dio =
           dio ??
           httpClientFactory(
             BaseOptions(
               baseUrl: _authOrigin,
               connectTimeout: const Duration(seconds: 15),
               receiveTimeout: const Duration(seconds: 20),
               headers: const {
                 'User-Agent': 'UnboundChat/1.0',
                 'Accept': 'application/json',
               },
               validateStatus: (_) => true,
             ),
           ) {
    ApiLoggingInterceptor.attachTo(_dio);
  }

  final SecureStorageService storage;
  final Dio _dio;
  static final Map<String?, Future<void>> _refreshTails = {};
  static final Map<String?, Object> _loginAuthorities = {};

  Future<CodexCredentials?> readCredentials() async =>
      CodexCredentials.decode(await storage.readCodexCredentials());

  Future<CodexDeviceChallenge> beginLogin() async {
    final response = await _post(
      '/api/accounts/deviceauth/usercode',
      data: {'client_id': codexOAuthClientId},
    );
    if (response.statusCode != 200 || response.data == null) {
      throw StateError(
        'ChatGPT sign-in is unavailable (${response.statusCode}).',
      );
    }
    final data = response.data!;
    final code = data['user_code'];
    final id = data['device_auth_id'];
    if (code is! String || code.isEmpty || id is! String || id.isEmpty) {
      throw StateError('ChatGPT sign-in returned an incomplete challenge.');
    }
    final seconds = int.tryParse('${data['interval'] ?? 5}') ?? 5;
    return CodexDeviceChallenge(
      userCode: code,
      deviceAuthId: id,
      interval: Duration(seconds: seconds.clamp(3, 30)),
    );
  }

  Future<void> finishLogin(
    CodexDeviceChallenge challenge, {
    CancelToken? cancelToken,
  }) async {
    final namespace = storage.localDataIdentity.namespace;
    final authority = Object();
    _loginAuthorities[namespace] = authority;
    final deadline = DateTime.now().add(const Duration(minutes: 15));
    while (DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(challenge.interval);
      if (cancelToken?.isCancelled ?? false) return;
      final poll = await _post(
        '/api/accounts/deviceauth/token',
        data: {
          'device_auth_id': challenge.deviceAuthId,
          'user_code': challenge.userCode,
        },
        cancelToken: cancelToken,
      );
      if (poll.statusCode == 403 || poll.statusCode == 404) continue;
      if (poll.statusCode != 200 || poll.data == null) {
        throw StateError('ChatGPT sign-in failed (${poll.statusCode}).');
      }
      final code = poll.data!['authorization_code'];
      final verifier = poll.data!['code_verifier'];
      if (code is! String || verifier is! String) {
        throw StateError(
          'ChatGPT sign-in returned an incomplete authorization.',
        );
      }
      final response = await _post(
        '/oauth/token',
        data: {
          'grant_type': 'authorization_code',
          'code': code,
          'redirect_uri': '$_authOrigin/deviceauth/callback',
          'client_id': codexOAuthClientId,
          'code_verifier': verifier,
        },
        options: Options(contentType: Headers.formUrlEncodedContentType),
        cancelToken: cancelToken,
      );
      final credentials = _credentialsFrom(response.data);
      if (response.statusCode != 200 || credentials == null) {
        throw StateError(
          'ChatGPT token exchange failed (${response.statusCode}).',
        );
      }
      await _withCredentialsLock(() async {
        // Sign-out retires authority before joining any admitted writes. A
        // queued exchange must recheck here, inside the same deletion fence.
        if (!identical(_loginAuthorities[namespace], authority) ||
            (cancelToken?.isCancelled ?? false)) {
          AppLogger.instance.event(
            LogEvents.apiProviderCancelled,
            fields: {
              'provider': LogValue.token('chatgpt'),
              'operation': LogValue.token('login_install'),
              'phase': LogValue.token('authority_retired'),
            },
          );
          return;
        }
        await storage.writeCodexCredentials(credentials.encode());
      });
      return;
    }
    throw StateError('ChatGPT sign-in timed out.');
  }

  Future<CodexCredentials> validCredentials() async {
    return _withCredentialsLock(() async {
      final current = await readCredentials();
      if (current == null) throw StateError('Sign in to ChatGPT first.');
      final expires = current.expiresAt;
      if (expires != null &&
          expires.isAfter(
            DateTime.now().toUtc().add(const Duration(minutes: 5)),
          )) {
        return current;
      }
      final response = await _post(
        '/oauth/token',
        data: {
          'grant_type': 'refresh_token',
          'refresh_token': current.refreshToken,
          'client_id': codexOAuthClientId,
        },
        options: Options(contentType: Headers.formUrlEncodedContentType),
      );
      if (response.statusCode == 429) {
        throw StateError('ChatGPT is rate limiting sign-in. Try again later.');
      }
      final fresh = _credentialsFrom(
        response.data,
        oldRefresh: current.refreshToken,
      );
      if (response.statusCode != 200 || fresh == null) {
        throw StateError('ChatGPT session expired. Sign in again.');
      }
      await storage.writeCodexCredentials(fresh.encode());
      return fresh;
    });
  }

  Future<T> _withCredentialsLock<T>(Future<T> Function() action) async {
    final namespace = storage.localDataIdentity.namespace;
    final previous = _refreshTails[namespace];
    final released = Completer<void>();
    _refreshTails[namespace] = released.future;
    if (previous != null) await previous;
    try {
      return await action();
    } finally {
      released.complete();
      if (identical(_refreshTails[namespace], released.future)) {
        await _refreshTails.remove(namespace);
      }
    }
  }

  Future<void> signOut() {
    _loginAuthorities.remove(storage.localDataIdentity.namespace);
    return _withCredentialsLock(storage.deleteCodexCredentials);
  }

  void close() => _dio.close();

  Future<Response<Map<String, dynamic>>> _post(
    String path, {
    required Object data,
    Options? options,
    CancelToken? cancelToken,
  }) async {
    try {
      return await _dio.post<Map<String, dynamic>>(
        path,
        data: data,
        options: options,
        cancelToken: cancelToken,
      );
    } on DioException catch (error) {
      if (CancelToken.isCancel(error)) {
        throw DioException(
          requestOptions: RequestOptions(path: ''),
          type: DioExceptionType.cancel,
          message: 'ChatGPT sign-in cancelled',
        );
      }
      throw StateError(
        'ChatGPT sign-in network request failed (${error.response?.statusCode ?? 'network'}).',
      );
    }
  }

  static CodexCredentials? _credentialsFrom(
    Map<String, dynamic>? data, {
    String? oldRefresh,
  }) {
    final access = data?['access_token'];
    final refresh = data?['refresh_token'] ?? oldRefresh;
    if (access is! String ||
        access.isEmpty ||
        refresh is! String ||
        refresh.isEmpty) {
      return null;
    }
    return CodexCredentials(accessToken: access, refreshToken: refresh);
  }
}
