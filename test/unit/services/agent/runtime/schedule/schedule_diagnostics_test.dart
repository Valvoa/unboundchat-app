// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_diagnostics.dart';
import 'package:unboundchat/services/agent/runtime/schedule/current_schedule_engine.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_engine.dart';

void main() {
  final cases = <(Object, String, String)>[
    (
      const LocalDataWorkAdmissionException(),
      'cancelled',
      AppErrorCode.localDataWorkAdmissionBlocked,
    ),
    (
      const AgentRunCancelledException(),
      'cancelled',
      AppErrorCode.agentRunCancelled,
    ),
    (
      PlatformException(
        code: 'schedule_stopped',
        message: 'private native stop',
      ),
      'cancelled',
      AppErrorCode.agentCronWorkerStopped,
    ),
    (
      TimeoutException('private timeout text'),
      'timed_out',
      AppErrorCode.agentCronTimedOut,
    ),
    (
      StateError('private failure text'),
      'failed',
      AppErrorCode.operationInvalidState,
    ),
  ];
  for (final (error, outcome, code) in cases) {
    test(
      'wrapped $outcome has a stable code and exact startup stage',
      () async {
        final lines = <String>[];
        final previous = debugPrint;
        debugPrint = (String? message, {int? wrapWidth}) {
          if (message != null) lines.add(message);
        };
        addTearDown(() => debugPrint = previous);
        final original = Provider<Object>((ref) => throw error);
        final graph = FutureProvider<ScheduleEngine>(
          (ref) => schedulePhase('graph_dependencies', () async {
            ref.read(original);
            throw StateError('The original provider must throw');
          }),
        );
        final container = ProviderContainer(retry: (count, error) => null);
        addTearDown(container.dispose);
        final current = CurrentScheduleEngine(
          () => container.read(graph.future),
          admitOrigin: (_) {},
        );
        addTearDown(current.dispose);
        await expectLater(current.refresh(), throwsA(anything));
        final line = lines.singleWhere(
          (line) => line.contains('event=agent.runtime_cron_tick.'),
        );
        expect(line, contains('agent.runtime_cron_tick.$outcome'));
        expect(line, contains('errorCode=$code'));
        final reason = error is TimeoutException
            ? 'deadline_exceeded'
            : error is StateError
            ? 'invalid_state'
            : error is PlatformException
            ? 'worker_stopped'
            : code;
        expect(line, contains('reason=$reason'));
        expect(line, contains('phase=graph_dependencies'));
        expect(line, contains('trigger=adapter'));
        expect(line, isNot(contains('private')));
      },
    );
  }
}
