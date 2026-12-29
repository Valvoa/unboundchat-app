// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show WidgetsFlutterBinding;

import 'app_logger.dart';
import 'log_events.dart';

/// Initializes the widgets binding and makes early errors console-safe.
///
/// Both launch modes call this before their first frame. Until a launch mode
/// installs its reporting handler, a framework error reaches the console only
/// through [consoleSafeFlutterErrorDetails]. That launch handler replaces this
/// one. A launch that returns before installing it keeps this one, so the
/// console still never shows a [FormatException]'s message or source.
///
/// The same holds for [PlatformDispatcher.onError]: until a launch mode
/// installs its own, an error that reaches the root zone is recorded by type
/// only and is not printed by the engine.
void ensureBindingWithConsoleSafeFlutterErrors() {
  WidgetsFlutterBinding.ensureInitialized();
  FlutterError.onError = (details) =>
      FlutterError.presentError(consoleSafeFlutterErrorDetails(details));
  PlatformDispatcher.instance.onError = _recordEarlyPlatformError;
}

/// Records an error type through the buffered [AppLogger], with no message
/// or stack, and reports the error as handled.
bool _recordEarlyPlatformError(Object error, StackTrace stack) {
  AppLogger.instance.event(LogEvents.uiPlatformErrorFailed, error: error);
  return true;
}

/// Returns [details] in a form that is safe to print on the framework console.
///
/// [FlutterError.presentError] prints `exception.toString()`: as the stack
/// label in profile and release builds, and inside the diagnostics tree in
/// debug builds. A [FormatException]'s message and source can contain the
/// rejected input, so the console receives its type and offset only, the
/// same rule the app log line applies. The stack, context and every other
/// field are kept. Any other exception returns [details] unchanged.
FlutterErrorDetails consoleSafeFlutterErrorDetails(
  FlutterErrorDetails details,
) {
  final exception = details.exception;
  if (exception is! FormatException) return details;
  return details.copyWith(
    exception: FormatException('content withheld', null, exception.offset),
  );
}
