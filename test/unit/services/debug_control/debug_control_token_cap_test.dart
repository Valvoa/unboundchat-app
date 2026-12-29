// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_response_decoder.dart';
import 'package:unboundchat/services/debug_control/account_lifecycle_handler.dart';
import 'package:unboundchat/services/debug_control/debug_control_server.dart';
import 'package:unboundchat/services/debug_control/input_dispatcher.dart';
import 'package:unboundchat/services/debug_control/log_ring_buffer.dart';
import 'package:unboundchat/services/debug_control/session_logger.dart';
import 'package:unboundchat/services/debug_control/state_inspector.dart';
import 'package:unboundchat/services/debug_control/step_recorder.dart';
import 'package:unboundchat/services/debug_control/widget_inspector.dart'
    as agent;

import '../../../helpers/service_failure_logs.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late SessionLogger logger;
  late DebugControlServer server;
  late List<String> logs;

  setUp(() async {
    logs = captureServiceFailureLogs();
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final ringBuffer = LogRingBuffer();
    logger = SessionLogger(ringBuffer: ringBuffer);
    final inspector = agent.WidgetInspector(
      repaintBoundaryKey: GlobalKey(),
      sessionLogger: logger,
    );
    server = DebugControlServer(
      container: container,
      widgetInspector: inspector,
      stateInspector: StateInspector(container),
      inputDispatcher: InputDispatcher(navigatorKey: GlobalKey()),
      accountLifecycleHandler: AccountLifecycleHandler(container: container),
      stepRecorder: StepRecorder(
        widgetInspector: inspector,
        sessionLogger: logger,
        ringBuffer: ringBuffer,
      ),
      sessionLogger: logger,
      ringBuffer: ringBuffer,
    );
    await logger.start(); // Same eager session creation as agent-test boot.
    final directory = logger.sessionDir!;
    SessionLogger.registerForStaticHelpers(logger);
    addTearDown(() async {
      SessionLogger.registerForStaticHelpers(null);
      await logger.stop();
      await directory.delete(recursive: true);
    });
  });

  Future<Map<String, dynamic>> request(
    String method, [
    Map<String, dynamic> params = const {},
  ]) => server.handleRequestForTesting({
    'id': 1,
    'method': method,
    'params': params,
  });

  test(
    'app.start applies cap to boot session without resetting provider usage',
    () async {
      final id = logger.sessionId;
      OpenRouterResponseDecoder().decode({
        'id': 'generation',
        'choices': [],
        'usage': {
          'prompt_tokens': 5,
          'completion_tokens': 15,
          'total_tokens': 20,
        },
      });
      expect(logger.tokensUsed, 20);
      final response = await request('app.start', {'tokenCap': 20});
      expect((response['result'] as Map)['tokenCap'], 20);
      expect(logger.sessionId, id);
      expect(logger.tokensUsed, 20);
      expect(logger.tokenCapExceeded, isTrue);
      expect(
        logs.any(
          (line) =>
              line.contains('session_token_cap') &&
              line.contains('tokenCap=20'),
        ),
        isTrue,
      );
      final blocked = await request('app.type', {'text': 'fixture'});
      expect((blocked['error'] as Map)['code'], 'token_cap_exceeded');
      final cleanup = await request('app.cleanupRemoteState');
      expect(cleanup['error'], isNull);
      expect((await request('app.stop'))['result'], {'ok': true});
      expect(logger.isActive, isFalse);
    },
  );

  test(
    'omitting cap preserves it and an explicit update keeps charged usage',
    () async {
      await request('app.start', {'tokenCap': 10});
      logger.recordTokens(10);
      await request('app.start');
      expect(logger.tokenCap, 10);
      await request('app.start', {'tokenCap': 30});
      expect(logger.tokenCap, 30);
      expect(logger.tokensUsed, 10);
      expect(logger.tokenCapExceeded, isFalse);
    },
  );

  test(
    'invalid caps are rejected and logged without changing the session',
    () async {
      final id = logger.sessionId;
      final cap = logger.tokenCap;
      for (final value in [0, -1, 1.5, '20', true]) {
        logs.clear();
        final response = await request('app.start', {'tokenCap': value});
        expect(response['error'], isA<Map>(), reason: 'cap=$value');
        expect(logger.sessionId, id);
        expect(logger.tokenCap, cap);
        expect(
          logs.any(
            (line) =>
                line.contains('event=tools.debug_harness.degraded') &&
                line.contains('invalid_token_cap') &&
                line.contains('errorCode='),
          ),
          isTrue,
        );
      }
    },
  );

  test(
    'direct session startup rejects a non-positive cap before creating files',
    () async {
      final inactive = SessionLogger(ringBuffer: LogRingBuffer());
      addTearDown(() async {
        final directory = inactive.sessionDir;
        await inactive.stop();
        if (directory != null) await directory.delete(recursive: true);
      });
      await expectLater(inactive.start(tokenCap: 0), throwsArgumentError);
      expect(inactive.isActive, isFalse);
      expect(inactive.sessionId, isNull);
      expect(logs.any((line) => line.contains('invalid_token_cap')), isTrue);
    },
  );
}
