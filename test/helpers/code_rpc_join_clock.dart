// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/code/agent_code_sandbox.dart';
import 'package:unboundchat/services/agent/code/code_rpc_deadline.dart';

import 'controlled_deadline_clock.dart';

/// Keep every retirement and repair timer on real time. An RPC join timer can
/// be created before the retirement future delivers its listeners, so record
/// timers from the start and advance only those still active after retirement.
final class CodeRpcJoinClock {
  final _clock = ControlledDeadlineClock();

  Future<CodeRunResult> run(Future<CodeRunResult> Function() cell) => runZoned(
    cell,
    zoneSpecification: ZoneSpecification(
      createTimer: (self, parent, zone, duration, callback) {
        final real = parent.createTimer(zone, duration, callback);
        _clock.timer(duration, () {
          if (!real.isActive) return;
          real.cancel();
          zone.runGuarded(callback);
        });
        return real;
      },
    ),
  );

  /// Call after Stop is acknowledged or the native owner has retired, while
  /// the admitted RPC is still pending.
  Future<void> advancePastCellLifetime() async {
    await pumpEventQueue();
    _clock.elapse(codeCellMaximumLifetime + const Duration(seconds: 1));
    await pumpEventQueue();
  }
}
