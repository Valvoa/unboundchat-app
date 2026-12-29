// SPDX-License-Identifier: MIT
import 'dart:async';

/// Runs the host after optional crash integration has been installed.
typedef PlatformAppRunner = FutureOr<void> Function();

/// Content-free diagnostic severity.
enum DiagnosticLevel {
  /// A normal state transition.
  info,

  /// Degraded operation.
  warning,

  /// Confirmed failure.
  error,
}

/// A code-only diagnostic record. No messages, exceptions, URLs or free text.
final class DiagnosticRecord {
  /// Validates the event code and copies bounded, non-negative counts.
  DiagnosticRecord({
    required this.code,
    this.level = DiagnosticLevel.error,
    Map<String, int> counts = const {},
  }) : counts = Map.unmodifiable(counts) {
    if (!_code.hasMatch(code) ||
        counts.length > 16 ||
        counts.entries.any((e) => !_key.hasMatch(e.key) || e.value < 0)) {
      throw ArgumentError('Diagnostics require static codes and counts');
    }
  }

  static final _code = RegExp(r'^[a-z][a-z0-9_.]{0,95}$');
  static final _key = RegExp(r'^[a-z][a-z0-9_]{0,31}$');

  /// Source-declared event code, never user input.
  final String code;

  /// The event's severity.
  final DiagnosticLevel level;

  /// Source-declared keys and aggregate counts; no identifiers or content.
  final Map<String, int> counts;
}

/// Explicit diagnostics setup; construction alone never starts an SDK.
final class DiagnosticsConfiguration {
  /// Requires an explicit consent choice; the default is off in both graphs.
  const DiagnosticsConfiguration({
    required this.endpoint,
    this.consentGranted = false,
    this.environment = 'production',
    this.privacy,
    this.sampleRate = 1,
  });

  /// Host privacy rules; absent rules permit only code/count records.
  final DiagnosticsPrivacyPolicy? privacy;

  /// Crash sampling rate, independent of disabled performance tracing.
  final double sampleRate;

  /// Deployment-owned ingestion endpoint. Never log this value.
  final String endpoint;

  /// Whether the host's canonical consent owner permits remote transport.
  final bool consentGranted;

  /// Deployment label, not a user/account identifier.
  final String environment;
}

/// Content-free reporting. Host consent owns startup and withdrawal.
abstract interface class CrashReportingPort {
  /// Whether this distribution can ever send remote crash reports.
  bool get supported;

  /// Whether the underlying consent-owned reporting session is active.
  bool get isActive;

  /// Installs hooks only with consent, and runs the host exactly once.
  Future<void> initialize(
    DiagnosticsConfiguration configuration,
    PlatformAppRunner appRunner,
  );

  /// Sends a source-declared code and counts only when active.
  Future<void> capture(DiagnosticRecord record);

  /// Adds a content-free breadcrumb only when active; never enables reporting.
  Future<void> addBreadcrumb(DiagnosticRecord record);

  /// Withdraws capture immediately and joins underlying SDK cleanup.
  Future<void> close();
}

/// Host-owned privacy rules used by the transport's automatic error hooks.
final class DiagnosticsPrivacyPolicy {
  /// Keeps app classification and redaction independent of any vendor SDK.
  const DiagnosticsPrivacyPolicy({
    required this.isEnabled,
    required this.errorCode,
    required this.suppressionReason,
    required this.redact,
    required this.routeToken,
    required this.scrubFailure,
    required this.sanitizeToolFault,
    required this.sanitizeTag,
    required this.breadcrumbCategory,
    required this.breadcrumbType,
  });

  /// Checks current consent again at transport admission.
  final bool Function() isEnabled;

  /// Extracts only a source-declared error code; never exception text.
  final String? Function(Object?) errorCode;

  /// Classifies expected failures locally, before any event is sent.
  final String? Function(Iterable<String?>) suppressionReason;

  /// Redacts secrets locally before retaining any metadata.
  final String Function(String) redact;

  /// Replaces navigation locations with fixed route names.
  final String Function(String?) routeToken;

  /// Reports scrub failure through the host's local structured logger.
  final void Function(String, Object) scrubFailure;

  /// Admits only source-defined state tags and bounded diagnostic metadata.
  final String? Function(String, String) sanitizeTag;

  /// Maps breadcrumb categories to the host's fixed allowlist.
  final String Function(String?) breadcrumbCategory;

  /// Maps breadcrumb kinds to the host's fixed allowlist.
  final String Function(String?) breadcrumbType;

  /// Rebuilds a tool-fault sample from its bounded shared contract.
  final DiagnosticReport? Function(DiagnosticReport) sanitizeToolFault;
}

/// A bounded app diagnostic, independent of SDK event and identity types.
final class DiagnosticReport {
  /// Copies already sanitized tags and issue-grouping tokens.
  DiagnosticReport({
    required this.message,
    this.level = DiagnosticLevel.error,
    Map<String, String> tags = const {},
    List<String> fingerprint = const [],
  }) : tags = Map.unmodifiable(tags),
       fingerprint = List.unmodifiable(fingerprint);

  /// Source-defined event name or sanitized tool-fault summary.
  final String message;

  /// Content-free severity.
  final DiagnosticLevel level;

  /// Sanitized diagnostic state, never user content.
  final Map<String, String> tags;

  /// Source-defined issue-grouping tokens.
  final List<String> fingerprint;
}

/// Anonymous diagnostic context, with explicit clearing for consent withdrawal.
final class DiagnosticContext {
  /// Copies safe state tags and an optional anonymous device id.
  DiagnosticContext({
    this.deviceId,
    Map<String, String> tags = const {},
    this.clearIdentity = false,
    this.replaceIdentity = false,
  }) : tags = Map.unmodifiable(tags);

  /// Anonymous installation id, never an account id.
  final String? deviceId;

  /// Safe state tags.
  final Map<String, String> tags;

  /// Replaces the current device identity, including an explicit null.
  final bool replaceIdentity;

  /// Clears the device and per-launch identity before SDK shutdown.
  final bool clearIdentity;
}

/// A host-sanitized breadcrumb with bounded metadata.
final class DiagnosticBreadcrumb {
  /// Retains only the fields that the host's privacy policy can admit.
  DiagnosticBreadcrumb({
    required this.message,
    required this.category,
    required this.type,
    required this.timestamp,
    Map<String, Object?>? data,
  }) : data = data == null ? null : Map.unmodifiable(data);

  /// Source-defined event name.
  final String message;

  /// Source-defined subsystem.
  final String category;

  /// Source-defined operation kind.
  final String type;

  /// Local occurrence time.
  final DateTime timestamp;

  /// Bounded metadata, scrubbed again before transport.
  final Map<String, Object?>? data;
}

/// The consent owner's richer session operations; no SDK objects escape it.
abstract interface class DiagnosticsSessionPort implements CrashReportingPort {
  /// Creates the optional Flutter navigator observer owned by this transport.
  /// The host accepts only its framework's NavigatorObserver; null means absent.
  /// Object keeps this core-Dart contract independent of Flutter and SDK types.
  Object? createNavigationObserver();

  /// Denies queued/in-flight admission synchronously, before cleanup can await.
  void withdrawConsent();

  /// Updates anonymous identity and source-defined state tags.
  Future<void> updateContext(DiagnosticContext context);

  /// Captures an error locally; the privacy policy strips its text before send.
  Future<String?> captureException({
    required Object throwable,
    StackTrace? stackTrace,
    required DiagnosticContext context,
  });

  /// Captures a sanitized app report, returning an opaque receipt when available.
  Future<String?> captureReport(DiagnosticReport report);

  /// Adds an app breadcrumb without exposing SDK types.
  Future<void> recordBreadcrumb(DiagnosticBreadcrumb breadcrumb);
}
