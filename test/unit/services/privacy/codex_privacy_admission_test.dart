// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/api/codex_auth_service.dart';
import 'package:unboundchat/services/api/codex_service.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/privacy/ai_transfer_client_admission.dart';
import 'package:unboundchat/services/privacy/privacy_settings_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';

const _boundaryTimeout = Duration(seconds: 2);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('Codex preserves typed unsent refusal after held policy edit', () async {
    final rig = await _Rig.create();
    addTearDown(rig.close);
    final policy = await rig.capturePolicy();
    final hold = rig.holdRequest();
    final result = rig
        .request(policy)
        .then<Object?>((_) => null, onError: (Object error) => error);
    try {
      await hold.entered.future.timeout(_boundaryTimeout);
      await rig.settings.setZdrEnabled(false);
      expect(policy.isCurrent, isFalse);
      expect(rig.adapter.fetches, 0);
    } finally {
      hold.release();
    }
    final failure = await result;
    expect(rig.adapter.fetches, 0);
    expect(
      failure,
      isA<AiTransferAdmissionException>().having(
        (error) => error.reason,
        'known unsent reason',
        AiTransferAdmissionFailure.contextChanged,
      ),
    );
  });

  test(
    'Codex fresh policy reaches transport and completes valid SSE',
    () async {
      final rig = await _Rig.create();
      addTearDown(rig.close);
      final original = await rig.capturePolicy();
      await rig.settings.setZdrEnabled(false);
      final fresh = await rig.capturePolicy();
      expect(original.isCurrent, isFalse);
      expect(fresh.isCurrent, isTrue);
      expect(fresh.zdrEnabled, isFalse);

      final chunks = await rig.request(fresh);

      expect(rig.adapter.fetches, 1);
      expect(
        chunks.map((chunk) => chunk.content ?? '').join(),
        'fixture response',
      );
      expect(chunks.last.finishReason, 'stop');
      expect(chunks.where((chunk) => chunk.usage != null), hasLength(1));
    },
  );

  test(
    'Codex explicit cancellation remains distinct from policy refusal',
    () async {
      final rig = await _Rig.create();
      addTearDown(rig.close);
      final policy = await rig.capturePolicy();
      final hold = rig.holdRequest();
      final cancellation = CancelToken();
      final result = expectLater(
        rig.request(policy, cancelToken: cancellation),
        throwsA(
          isA<DioException>().having(
            (error) => error.type,
            'explicit caller cancellation',
            DioExceptionType.cancel,
          ),
        ),
      );
      try {
        await hold.entered.future.timeout(_boundaryTimeout);
        expect(policy.isCurrent, isTrue);
        cancellation.cancel();
      } finally {
        hold.release();
      }
      await result;
      expect(policy.isCurrent, isTrue);
      expect(rig.adapter.fetches, 0);
    },
  );
}

class _Rig {
  _Rig(this.container, this.auth, this.dio, this.adapter) {
    service = CodexService(auth: auth, dio: dio);
  }

  final ProviderContainer container;
  final CodexAuthService auth;
  final Dio dio;
  final _RecordingAdapter adapter;
  late final CodexService service;
  bool _current = true;

  PrivacySettingsNotifier get settings =>
      container.read(privacySettingsProvider.notifier);

  static Future<_Rig> create() async {
    SharedPreferences.setMockInitialValues({'privacy_zdr_enabled': true});
    final preferences = await SharedPreferences.getInstance();
    final container = ProviderContainer(
      overrides: [
        entitlementAccessProvider.overrideWithValue(
          const EntitlementAccessState(
            pro: EntitlementDecision.granted,
            sync: EntitlementDecision.granted,
          ),
        ),
        localDataSharedPreferencesProvider(
          const LocalDataIdentity.guest(),
        ).overrideWithValue(Future.value(preferences)),
      ],
    );
    final auth = CodexAuthService(storage: _MemoryStorage());
    final adapter = _RecordingAdapter();
    final dio = Dio(
      BaseOptions(baseUrl: 'https://chatgpt.com/backend-api/codex'),
    )..httpClientAdapter = adapter;
    return _Rig(container, auth, dio, adapter);
  }

  Future<PrivacyPolicyRequest> capturePolicy() => waitForPrivacyPolicy(
    settings: settings,
    readProDecision: () => container.read(entitlementAccessProvider).pro,
    ownerIsCurrent: () => _current,
  );

  Future<List<StreamingChunk>> request(
    PrivacyPolicyRequest policy, {
    CancelToken? cancelToken,
  }) => service
      .streamMessage(
        modelId: 'gpt-fixture',
        messages: const [ChatMessage(role: 'user', content: 'fixture input')],
        zdrEnabled: policy.zdrEnabled,
        requestIsCurrent: () => policy.isCurrent,
        cancelToken: cancelToken,
      )
      .toList();

  _RequestHold holdRequest() {
    final hold = _RequestHold();
    // Added after Codex installs its real admission interceptor and adapter.
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) async {
          hold.entered.complete();
          await hold.released.future;
          handler.next(options);
        },
      ),
    );
    return hold;
  }

  void close() {
    _current = false;
    container.dispose();
    dio.close(force: true);
    auth.close();
  }
}

class _RequestHold {
  final entered = Completer<void>();
  final released = Completer<void>();

  void release() {
    if (!released.isCompleted) released.complete();
  }
}

class _MemoryStorage extends SecureStorageService {
  final _credentials = _syntheticCredentials().encode();

  @override
  Future<String?> readCodexCredentials() async => _credentials;
}

CodexCredentials _syntheticCredentials() {
  String segment(Map<String, Object> value) =>
      base64Url.encode(utf8.encode(jsonEncode(value))).replaceAll('=', '');
  final generated = base64Url
      .encode(List<int>.generate(32, (index) => index + 1))
      .replaceAll('=', '');
  final header = segment({'alg': 'none'});
  final claims = segment({
    'exp':
        DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch ~/
        1000,
    'https://api.openai.com/auth': {'chatgpt_account_id': 'fixture-account'},
  });
  return CodexCredentials(
    accessToken: '$header.$claims.$generated',
    refreshToken: generated,
  );
}

class _RecordingAdapter implements HttpClientAdapter {
  int fetches = 0;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    fetches++;
    final events = [
      {'type': 'response.output_text.delta', 'delta': 'fixture response'},
      {
        'type': 'response.completed',
        'response': {
          'id': 'fixture-response',
          'status': 'completed',
          'output': <Object>[],
          'usage': {'input_tokens': 1, 'output_tokens': 1},
        },
      },
    ];
    final sse = [
      for (final event in events) 'data: ${jsonEncode(event)}',
      'data: [DONE]',
      '',
    ].join('\n\n');
    return ResponseBody.fromString(
      sse,
      200,
      headers: {
        Headers.contentTypeHeader: ['text/event-stream'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}
