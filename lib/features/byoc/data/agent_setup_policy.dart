// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';

/// Whether this build may set up an agent: give it model keys or sign-ins,
/// or create a one-click server.
///
/// Apple builds only connect to agents that already exist (Hermes,
/// OpenClaw): no keys and no one-click server, so App Review never sees a
/// key form or an external purchase. Android and
/// desktop offer everything.
final agentSetupOfferedProvider = Provider<bool>((ref) {
  final platform = defaultTargetPlatform;
  final offered =
      platform != TargetPlatform.iOS && platform != TargetPlatform.macOS;
  AppLogger.instance.event(
    LogEvents.apiHermesPathObserved,
    fields: {
      'operation': LogValue.token('agent_setup_policy'),
      'state': LogValue.token(offered ? 'offered' : 'withheld'),
      'platform': LogValue.token(platform.name),
    },
  );
  return offered;
});
