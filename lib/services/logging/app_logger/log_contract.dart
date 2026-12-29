// SPDX-License-Identifier: MIT
part of '../app_logger.dart';

/// Log levels.
enum LogLevel { debug, info, warning, error }

/// Log categories for filtering and analysis.
enum LogCategory {
  general,
  api,
  model,
  chat,
  auth,
  storage,
  ui,
  performance,
  sync,
  backup,
  agent,
  tools,
}

/// Privacy-safe operation names permitted in durable recovery diagnostics.
enum RecoveryDiagnosticOperation {
  legacyGuestImport,
  legacyGuestSyncConfirmation,
  databaseReplacement,
}

/// Finite lifecycle states permitted in durable recovery diagnostics.
enum RecoveryDiagnosticStatus {
  started,
  heartbeat,
  completed,
  failed,
  observed,
}

/// Finite lifecycle states permitted in durable sync diagnostics.
enum SyncDiagnosticStatus { started, completed, failed, observed }

/// How much of the local log an export is permitted to carry.
enum LogExportMode {
  /// Redacted diagnostics: message, error text, and bounded stack frames.
  ///
  /// This is what makes a user-supplied log actionable. Secrets are stripped
  /// at write time and again on read; call sites are responsible for never
  /// passing user content (message bodies, prompts, file contents) in.
  fullDiagnostic,

  /// The bounded metadata projection: timestamp, level, category, error type.
  ///
  /// Retains the pre-existing export contract for users who would rather
  /// disclose nothing beyond the shape of a failure.
  metadataOnly,
}

void _forwardBreadcrumb(
  BreadcrumbSink? sink,
  String eventName, {
  String? category,
  String? type,
  Map<String, Object?>? data,
  bool encoded = false,
}) {
  if (sink == null) return;
  // The sink reports a refused breadcrumb with this event; forwarding it
  // back would loop.
  if (eventName == LogEvents.analyticsSentryBreadcrumbDegraded.id) return;
  try {
    final projected = projectDiagnosticBreadcrumb(
      eventName,
      data ?? const {},
      encoded: encoded,
    );
    if (projected != null) {
      sink(
        eventName,
        category: projectDiagnosticCategory(category),
        type: projectDiagnosticType(type),
        data: projected,
      );
      return;
    }
    final safe = filterToolBreadcrumbFields(eventName, category, data);
    if (safe != null) {
      if (safe.containsKey('tool')) {
        safe['tool'] = AgentToolLabel.wireValue(safe['tool']);
      }
      final isFault = eventName == LogEvents.agentToolFaultFailed.id;
      if ((isFault || eventName.startsWith('agent.capability_execution.')) &&
          safe.containsKey('origin')) {
        safe['origin'] = AgentToolFaultDiagnostics.origin(safe['origin']);
      }
      if (isFault) {
        safe.remove('name');
        if (safe.containsKey('faultCode')) {
          safe['faultCode'] = AgentFaultCode.wireValue(safe['faultCode']);
        }
        if (safe.containsKey('reason')) {
          safe['reason'] = AgentFaultCode.wireValue(safe['reason']);
        }
      }
      safe.removeWhere(
        (key, value) =>
            !preservesLegacyBreadcrumbField(eventName, key) &&
            switch (value) {
              null || num() || bool() => false,
              String() => SensitiveDataRedactor.redact(value) != value,
              _ => true,
            },
      );
    }
    sink(eventName, category: category, type: type, data: safe);
  } catch (error) {
    debugPrint('Failed to forward breadcrumb (errorType=${error.runtimeType})');
  }
}

// Keep references unread on projected paths. The legacy path still copies
// admitted entries before applying its existing breadcrumb rules.
final class _EncodedLogFields extends MapBase<String, Object?> {
  _EncodedLogFields(this.fields);

  final Map<String, LogValue> fields;

  @override
  Iterable<String> get keys => fields.keys;

  @override
  bool containsKey(Object? key) => fields.containsKey(key);

  @override
  String? operator [](Object? key) =>
      key is String ? fields[key]?.encodedForField(key) : null;

  @override
  void operator []=(String key, Object? value) =>
      throw UnsupportedError('Read-only log fields');

  @override
  void clear() => throw UnsupportedError('Read-only log fields');

  @override
  Object? remove(Object? key) => throw UnsupportedError('Read-only log fields');
}
