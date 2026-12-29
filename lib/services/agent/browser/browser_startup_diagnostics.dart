import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

import '../../../core/errors/exceptions.dart';
import '../../../features/agent/domain/agent_browser_session.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import 'agent_browser_session_service.dart';

/// A controlled startup throw keeps its meaning after Dart obfuscation.
class BrowserStartupException with LoggableError implements Exception {
  const BrowserStartupException.controllerUnavailable();

  @override
  String get errorCode => AppErrorCode.agentBrowserControllerUnavailable;
}

/// Records only stage and error metadata, never messages, stacks or URLs.
/// Type checks keep [causeKind] useful when runtime class names are obfuscated.
void logBrowserStartupIssue({
  required String stage,
  required Object error,
  String reason = 'exception',
}) {
  final timedOut =
      error is TimeoutException ||
      error is BrowserSessionException &&
          error.status == BrowserNavigationStatus.timedOut;
  final causeKind = switch (error) {
    PlatformException() => 'platform_exception',
    MissingPluginException() => 'missing_plugin_exception',
    BrowserStartupException() => 'browser_startup_exception',
    BrowserSessionException() => 'browser_session_exception',
    TimeoutException() => 'timeout_exception',
    StateError() => 'state_error',
    ArgumentError() => 'argument_error',
    FormatException() => 'format_exception',
    SocketException() => 'socket_exception',
    _ => 'application_error',
  };
  AppLogger.instance.event(
    timedOut
        ? LogEvents.agentBrowserStartupTimedOut
        : LogEvents.agentBrowserStartupDegraded,
    fields: {
      'stage': LogValue.token(stage),
      'reason': LogValue.token(reason),
      'causeType': LogValue.errorType(error),
      'causeKind': LogValue.token(causeKind),
      'errorCode': LogValue.errorCode(
        error is LoggableError
            ? error.errorCode
            : AppErrorCode.agentBrowserStartupUnclassified,
      ),
      if (error is PlatformException)
        'platformCode': LogValue.errorCode(error.code),
    },
  );
}
