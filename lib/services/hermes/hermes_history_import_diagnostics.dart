// SPDX-License-Identifier: MIT
import '../logging/app_logger.dart';
import '../logging/log_event.dart';
import '../logging/log_fields.dart';

/// Composition-root sink; the data kernel owns no concrete logger.
void recordHermesHistoryDiagnostic(
  LogEvent event, {
  Map<String, LogValue> fields = const {},
}) => AppLogger.instance.event(event, fields: fields);
