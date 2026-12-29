// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/async/bounded.dart';
import 'package:unboundchat/core/database/tables.dart' as tables;
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/chat/chat_streaming_service.dart';
import 'package:unboundchat/services/chat/title_generation_service.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/privacy/privacy_settings_provider.dart';
import 'package:unboundchat/shared/providers/app_localizations_provider.dart';

import '../../../helpers/test_data_builders.dart';
import '../../../helpers/test_models.dart';
import '../../../helpers/test_provider_overrides.dart';

// Records dispatch only. Cancellation is entirely Dio's real IO adapter.
class _LoopbackOverrides extends HttpOverrides {}

class _RecordingIO implements HttpClientAdapter {
  final inner = IOHttpClientAdapter(
    createHttpClient: () => HttpOverrides.runWithHttpOverrides(
      HttpClient.new,
      _LoopbackOverrides(),
    ),
  );
  int dispatches = 0;
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) {
    dispatches++;
    return inner.fetch(options, requestStream, cancelFuture);
  }

  @override
  void close({bool force = false}) => inner.close(force: force);
}

// Unrelated balance/cost polling is local. streamMessage is NOT overridden.
class _LocalOpenRouter extends OpenRouterService {
  _LocalOpenRouter(Dio dio) : super(apiKey: 'synthetic', dio: dio);
  @override
  Future<OpenRouterBalance> getBalance() async => const OpenRouterBalance(
    usage: 0,
    usageDaily: 0,
    usageWeekly: 0,
    usageMonthly: 0,
    isFreeTier: false,
  );
  @override
  Future<GenerationInfo?> getGenerationInfo(String generationId) async => null;
}

class _Title extends Mock implements TitleGenerationService {}

Future<T> _wait<T>(Future<T> future) => bounded(
  future,
  within: const Duration(seconds: 5),
  onTimeout: LogEvents.chatStreamStatusTimedOut,
);

// Incremental HTTP reading exposes peer EOF even before response headers.
class _Peer {
  _Peer(this.server) {
    server.listen((socket) {
      sockets.add(socket);
      final bytes = <int>[];
      socket.listen(
        (data) {
          bytes.addAll(data);
          final text = latin1.decode(bytes);
          final headerEnd = text.indexOf('\r\n\r\n');
          if (headerEnd < 0 || received.isCompleted) return;
          final length = int.parse(
            RegExp(
              r'content-length:\s*(\d+)',
              caseSensitive: false,
            ).firstMatch(text)!.group(1)!,
          );
          if (bytes.length < headerEnd + 4 + length) return;
          received.complete(socket);
        },
        onDone: () {
          if (!cleaning) {
            eofCount++;
            if (!closed.isCompleted) closed.complete();
          }
        },
        onError: (Object error, StackTrace stack) {
          if (!cleaning) errors.add(error);
        },
      );
    });
  }
  final ServerSocket server;
  final sockets = <Socket>[];
  final received = Completer<Socket>();
  final closed = Completer<void>();
  final errors = <Object>[];
  var eofCount = 0;
  var cleaning = false;
  Future<void> dispose() async {
    cleaning = true;
    for (final socket in sockets) {
      socket.destroy();
    }
    await server.close();
  }

  Future<void> content(
    Socket socket,
    String value, {
    bool headers = false,
  }) async {
    if (headers) {
      socket.write(
        'HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n'
        'Transfer-Encoding: chunked\r\n\r\n',
      );
    }
    final data = utf8.encode(
      'data: {"choices":[{"delta":{"content":"$value"}}]}\n\n',
    );
    socket.write('${data.length.toRadixString(16)}\r\n');
    socket.add(data);
    socket.write('\r\n');
    await socket.flush();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final phase in [
    'before headers',
    'after content',
    'idle after content',
    'no Stop control',
  ]) {
    test('Q02 service Stop with real IO: $phase', () async {
      SharedPreferences.setMockInitialValues({});
      final peer = _Peer(
        await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
      );
      final adapter = _RecordingIO();
      final dio = Dio()..httpClientAdapter = adapter;
      final router = _LocalOpenRouter(dio);
      dio.options.baseUrl = 'http://127.0.0.1:${peer.server.port}';
      dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            if (options.uri.host != '127.0.0.1' ||
                options.uri.port != peer.server.port) {
              handler.reject(
                DioException(
                  requestOptions: options,
                  error: 'nonlocal request',
                ),
              );
            } else {
              handler.next(options);
            }
          },
        ),
      );
      final fixture = createTestOverrides(models: [testModelGpt4o]);
      final title = _Title();
      when(
        () => title.generateTitleAndEmoji(any()),
      ).thenAnswer((_) async => null);
      final container = ProviderContainer(
        overrides: [
          ...fixture.overrides.where(
            (override) => override.origin != chatStreamingServiceProvider,
          ),
          chatStreamingServiceProvider.overrideWith((ref) {
            final service = ChatStreamingService(
              ref,
              costPollDelay: (_) async {},
            );
            ref.onDispose(service.dispose);
            return service;
          }),
          asyncOpenRouterServiceProvider.overrideWith((_) async => router),
          titleGenerationServiceProvider.overrideWithValue(title),
          appLocalizationsProvider.overrideWithValue(
            lookupAppLocalizations(const Locale('en')),
          ),
          zdrEnabledProvider.overrideWith((_) => false),
        ],
      );
      final service = container.read(chatStreamingServiceProvider);
      try {
        final conv = await insertTestConversation(
          fixture.db,
          title: 'Synthetic stop probe',
        );
        final asst = await insertTestMessage(
          fixture.db,
          conversationId: conv.id,
          content: '',
          role: tables.MessageRole.assistant,
          status: tables.MessageStatus.streaming,
        );
        final session = await _wait(
          service.startStreaming(
            conversationId: conv.id,
            assistantMessageId: asst.id,
            model: testModelGpt4o,
            messages: const [ChatMessage(role: 'user', content: 'synthetic')],
            userMessage: 'synthetic',
          ),
        );
        expect(session, isNotNull);
        final socket = await _wait(peer.received.future);
        if (phase != 'before headers') {
          final contentSeen = session!.contentRevisions.first;
          await peer.content(socket, 'first', headers: true);
          await _wait(contentSeen);
          expect(session.content, 'first');
        }
        if (phase == 'idle after content' || phase == 'no Stop control') {
          // Explicit quiet observation window, not a guess at dispatch timing.
          final quiet = Completer<void>();
          final timer = Timer(
            const Duration(milliseconds: 100),
            quiet.complete,
          );
          await Future.any([quiet.future, peer.closed.future]);
          timer.cancel();
          expect(peer.eofCount, 0);
          expect(service.hasActiveSession(conv.id), isTrue);
        }
        if (phase == 'no Stop control') {
          expect(adapter.dispatches, 1);
          expect(peer.sockets, hasLength(1));
          expect(peer.eofCount, 0);
          peer.cleaning = true;
          await _wait(service.cancelSession(conv.id));
          return;
        }
        await _wait(service.cancelSession(conv.id));
        await _wait(peer.closed.future);
        expect(peer.eofCount, 1);
        expect(peer.sockets, hasLength(1));
        expect(adapter.dispatches, 1, reason: 'Stop must never retry');
        expect(peer.errors, isEmpty);
        expect(service.hasActiveSession(conv.id), isFalse);
        expect(session!.isCancelled, isTrue);
        // EOF was observed before teardown; try late content on the remaining
        // server side before checking the persisted message.
        socket.add(
          utf8.encode('data: {"choices":[{"delta":{"content":"late"}}]}\n\n'),
        );
        final saved = await container
            .read(messageRepositoryProvider)
            .getMessage(asst.id);
        if (phase == 'before headers') {
          expect(saved, isNull);
        } else {
          expect(saved!.content, 'first');
          expect(saved.status, tables.MessageStatus.sent);
        }
      } finally {
        await service.cancelAllSessionsAndWait();
        container.dispose();
        dio.close(force: true);
        await peer.dispose();
        await fixture.db.close();
      }
    });
  }
}
