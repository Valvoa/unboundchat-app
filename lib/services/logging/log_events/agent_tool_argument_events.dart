// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import '../../agent/trace/agent_tool_fault.dart';
import '../app_logger.dart';
import '../log_event.dart';
import '../log_events.dart';
import '../log_fields.dart';

/// A rejected call's bounded structure, never its input or error prose.
const agentToolArgumentsDegraded = LogEvent(
  LogSubsystem.agent,
  'tool_arguments',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

/// Shares the public input with the kernel without changing tool contracts.
/// A nested code RPC gets its own scope; parallel calls never share a flag.
final class ToolArgumentLogScope {
  ToolArgumentLogScope({
    required this.toolName,
    this.toolLabel = AgentToolLabel.unknown,
    required this.arguments,
    this.rawLength,
    this.schema,
    this.logger,
  });
  final String toolName;
  final AgentToolLabel toolLabel;
  final Object? arguments;
  final int? rawLength;
  final Map? schema;
  final AppLogger? logger;
  bool _recorded = false;
  static final _zoneKey = Object();
  static ToolArgumentLogScope? get current =>
      Zone.current[_zoneKey] as ToolArgumentLogScope?;

  T run<T>(T Function() body) => runZoned(body, zoneValues: {_zoneKey: this});

  void record(
    String code, {
    Map? fallbackSchema,
    bool malformedJson = false,
    AppLogger? fallbackLogger,
  }) {
    if (_recorded) return;
    _recorded = true;
    (logger ?? fallbackLogger ?? AppLogger.instance).event(
      LogEvents.agentToolArgumentsDegraded,
      fields: toolArgumentRejectionFields(
        tool: toolLabel.logValue,
        rejectionCode: code,
        arguments: arguments,
        rawLength: rawLength ?? jsonEncode(arguments).length,
        schema: schema ?? fallbackSchema,
        malformedJson: malformedJson,
      ),
      // Full diagnostics must keep this even with ordinary logging disabled.
      releaseVisible: true,
    );
  }

  /// Used by schema checks called without a public runtime dispatcher too.
  static void rejected({
    required String toolName,
    required Map<String, dynamic> arguments,
    required Map<String, dynamic> schema,
    required String code,
    AppLogger? logger,
  }) {
    final scope =
        current ??
        ToolArgumentLogScope(
          toolName: toolName,
          arguments: arguments,
          schema: schema,
          logger: logger,
        );
    scope.record(code, fallbackSchema: schema, fallbackLogger: logger);
  }
}

/// Captures rejected wire JSON before a provider can discard the call.
/// Parsing is only for structure; neither values nor exception text are logged.
void logRawToolArgumentRejection({
  AgentToolLabel toolLabel = AgentToolLabel.unknown,
  required String rawArguments,
  String code = 'invalid_arguments',
  Map? schema,
}) {
  final Object? decoded;
  try {
    decoded = jsonDecode(rawArguments);
  } on FormatException {
    AppLogger.instance.event(
      LogEvents.agentToolArgumentsDegraded,
      fields: toolArgumentRejectionFields(
        tool: toolLabel.logValue,
        rejectionCode: 'invalid_json',
        arguments: null,
        rawLength: rawArguments.length,
        schema: schema,
        malformedJson: true,
      ),
      releaseVisible: true,
    );
    return;
  }
  ToolArgumentLogScope(
    toolName: toolLabel.value,
    toolLabel: toolLabel,
    arguments: decoded,
    rawLength: rawArguments.length,
    schema: schema,
  ).record(code);
}

const agentToolArgumentEvents = <LogEvent>[agentToolArgumentsDegraded];
