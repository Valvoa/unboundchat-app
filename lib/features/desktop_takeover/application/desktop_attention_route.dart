// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:flutter/widgets.dart';
import 'package:go_router/go_router.dart';

import '../../../core/async/bounded.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../../../core/errors/exceptions.dart';
import '../domain/desktop_viewer.dart';

/// A notification is only an entry point. Resolve the decrypted attention
/// request locally after catch-up; never put desktop details in push metadata.
Future<void> openDesktopAttention(
  BuildContext context, {
  required Future<DesktopHelpTarget?> Function() resolveCurrentHelp,
}) async {
  AppLogger.instance.event(
    LogEvents.agentDesktopOperationStarted,
    releaseVisible: true,
    fields: {'operation': LogValue.token('attention_route')},
  );
  try {
    final target = await bounded(
      resolveCurrentHelp(),
      within: const Duration(seconds: 20),
      onTimeout: LogEvents.agentDesktopOperationTimedOut,
    );
    if (!context.mounted) return;
    if (target == null) throw StateError('desktop_help_unavailable');
    unawaited(context.push(desktopAttentionLocation(target)));
    AppLogger.instance.event(
      LogEvents.agentDesktopOperationOk,
      releaseVisible: true,
      fields: {'operation': LogValue.token('attention_route')},
    );
  } catch (error) {
    AppLogger.instance.event(
      error is TimeoutException
          ? LogEvents.agentDesktopOperationTimedOut
          : LogEvents.agentDesktopOperationFailed,
      error: error,
      releaseVisible: true,
      fields: {
        'operation': LogValue.token('attention_route'),
        'errorCode': LogValue.errorCode(
          error is TimeoutException
              ? AppErrorCode.desktopOperationTimedOut
              : AppErrorCode.desktopOperationFailed,
        ),
      },
    );
    rethrow;
  }
}

String desktopAttentionLocation(DesktopHelpTarget target) => Uri(
  pathSegments: ['', 'desktop-help', target.binding, target.helpId],
).toString();

/// Installed by the router owner, so native wake handling needs no widget Ref.
/// A push is a hint; the handler always decrypts and rechecks current help.
abstract final class DesktopAttentionEntrypoint {
  static Future<bool> Function(String binding)? open;
}
