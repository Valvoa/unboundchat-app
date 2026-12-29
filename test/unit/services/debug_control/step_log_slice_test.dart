// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/services/debug_control/account_lifecycle_handler.dart';
import 'package:unboundchat/services/debug_control/debug_control_server.dart';
import 'package:unboundchat/services/debug_control/input_dispatcher.dart';
import 'package:unboundchat/services/debug_control/log_ring_buffer.dart';
import 'package:unboundchat/services/debug_control/session_logger.dart';
import 'package:unboundchat/services/debug_control/state_inspector.dart';
import 'package:unboundchat/services/debug_control/step_recorder.dart';
import 'package:unboundchat/services/debug_control/widget_inspector.dart'
    as agent;

class _Inspector extends Mock implements agent.WidgetInspector {}

void main() {
  test(
    'step bounds exclude unrelated log sequences and include failed steps',
    () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ring = LogRingBuffer();
      final logger = SessionLogger(ringBuffer: ring);
      final inspector = _Inspector();
      when(
        () => inspector.snapshot(
          withTree: true,
          withScreenshot: true,
          screenshotName: any(named: 'screenshotName'),
        ),
      ).thenAnswer((_) async => {});
      final recorder = StepRecorder(
        widgetInspector: inspector,
        sessionLogger: logger,
        ringBuffer: ring,
      );
      final server = DebugControlServer(
        container: container,
        widgetInspector: inspector,
        stateInspector: StateInspector(container),
        inputDispatcher: InputDispatcher(navigatorKey: GlobalKey()),
        accountLifecycleHandler: AccountLifecycleHandler(container: container),
        stepRecorder: recorder,
        sessionLogger: logger,
        ringBuffer: ring,
      );
      for (var i = 0; i < 8; i++) {
        ring.append('unrelated');
      }
      await recorder.run(
        action: 'fixture',
        perform: () async {
          ring.append('first');
          ring.append('last');
        },
      );
      ring.append('between');
      await expectLater(
        recorder.run(
          action: 'fails',
          perform: () async {
            ring.append('failed-step');
            throw StateError('fixture');
          },
        ),
        throwsStateError,
      );
      ring.append('after');
      final response = await server.handleRequestForTesting({
        'id': 1,
        'method': 'app.readLogSlice',
        'params': {'fromStepNumber': 1, 'toStepNumber': 1},
      });
      expect((response['result'] as Map)['lines'], ['first', 'last']);
      final failed = await server.handleRequestForTesting({
        'id': 2,
        'method': 'app.readLogSlice',
        'params': {'fromStepNumber': 2, 'toStepNumber': 2},
      });
      expect((failed['result'] as Map)['lines'], ['failed-step']);
    },
  );
}
