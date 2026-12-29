// SPDX-License-Identifier: MIT
import 'app_logger.dart';
import 'log_event.dart';
import 'log_fields.dart';

/// Keeps management diagnostics outside the Hermes feature kernel.
void recordHermesManagementEvent(
  LogEvent event, {
  Map<String, LogValue> fields = const {},
}) => AppLogger.instance.event(event, fields: fields);
