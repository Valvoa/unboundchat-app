// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/config/agent_test_config.dart';
import 'session_logger.dart';

/// Always-visible "Agent control · 127.0.0.1:8765 · session ID" banner
/// pinned to the top of the agent_test app. Pointer events fall through so
/// the agent can still tap UI behind it.
///
/// Mounted via `MaterialApp.builder` only when [AgentTestConfig.isActive].
class AgentTestIndicator extends ConsumerWidget {
  const AgentTestIndicator({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (!AgentTestConfig.isActive) return child;
    final sessionId = ref.watch(sessionLoggerProvider).sessionId;
    return Stack(
      fit: StackFit.expand,
      children: [
        child,
        Positioned(
          top: 0,
          left: 0,
          right: 0,
          child: IgnorePointer(
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
              decoration: BoxDecoration(
                color: Colors.purple.shade700.withValues(alpha: 0.85),
                border: const Border(bottom: BorderSide(color: Colors.white24)),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const Icon(Icons.adb, size: 14, color: Colors.white),
                  const SizedBox(width: 6),
                  Text(
                    'Agent control · 127.0.0.1:'
                    '${AgentTestConfig.controlPort}'
                    '${sessionId != null ? ' · session $sessionId' : ''}',
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 11,
                      fontFeatures: [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}
