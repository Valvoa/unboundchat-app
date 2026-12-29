// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:platform_api/diagnostic_projection.dart';
import 'package:platform_api/platform_api.dart';
import 'package:sentry_flutter/sentry_flutter.dart';

/// Converts SDK payloads using the host's SDK-free privacy policy.
final class PlayDiagnosticsPrivacy {
  /// Binds one consent-owned host policy.
  PlayDiagnosticsPrivacy(this.policy);

  /// Host rules; never a transport or a remote callback.
  final DiagnosticsPrivacyPolicy policy;
  final _toolCaptures = Expando<({SentryId id, DiagnosticReport report})>();

  /// Admits only records declared by the shared diagnostic projection.
  static ({String label, DiagnosticLevel level, Map<String, int> counts})?
  projectRecord(DiagnosticRecord record) =>
      projectDiagnosticRecord(record.code, record.level);

  /// Builds the SDK submission and binds the projected report to its hint.
  SentryEvent? prepareToolCapture(DiagnosticReport report, Hint hint) {
    final safe = policy.sanitizeToolFault(report);
    if (safe == null) return null;
    final id = SentryId.newId();
    _toolCaptures[hint] = (id: id, report: safe);
    return _toolEvent(safe, id);
  }

  /// Selects the existing tool-fault report and its marker variants.
  static bool isToolReport(String? message, List<String>? fingerprint) =>
      message == 'agent.tool_fault.failed' ||
      message?.startsWith('agent tool fault:') == true ||
      fingerprint?.contains('agent-tool-fault') == true;

  /// Routes a projected report failure to the host's local scrub event.
  void reportProjectionFailure(Object error) {
    try {
      runZoned(
        () => policy.scrubFailure('event', error),
        zoneValues: {DiagnosticsPrivacyPolicy: true},
      );
      // A failure in the local reporter must never reach the SDK.
      // ignore: empty_catches
    } catch (_) {}
  }

  static const String _legacyGuestMigrationEventName =
      'legacy_guest_migration_outcome';
  static final RegExp _eventIdPattern = RegExp(r'^[a-z][a-z0-9_.]{0,95}$');
  // Every Mechanism type the pinned sentry/sentry_flutter SDK can emit with
  // this configuration. The app creates no Mechanism of its own.
  static const Set<String> _sdkMechanismTypes = {
    'FlutterError',
    'PlatformDispatcher.onError',
    'runZonedGuarded',
    'isolateError',
    'generic',
    'OSError',
    'SentryHttpClient',
    'platformException',
  };
  // Dart AOT snapshot symbols that native symbolication needs; never app text.
  static const Set<String> _snapshotSymbols = {
    '_kDartIsolateSnapshotInstructions',
    '_kDartVmSnapshotInstructions',
  };
  static final RegExp _anonymousDeviceIdPattern = RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
    caseSensitive: false,
  );
  static final RegExp _metadataKeyPattern = RegExp(r'^[a-z][a-z0-9_]{0,31}$');
  static final RegExp _metadataValuePattern = RegExp(
    r'^[A-Za-z0-9][A-Za-z0-9_.+-]{0,79}$',
  );
  void configurePrivacyOptions(SentryFlutterOptions options) {
    // Linux and Windows report errors through the Dart HTTP transport only.
    // The native SDK is not started there.
    final desktop = options.platform.isLinux || options.platform.isWindows;
    options.autoInitializeNativeSdk = !desktop;
    options.enableNativeCrashHandling = !desktop;
    options.anrEnabled = true;
    options.enableTombstone = false;
    options.enableWatchdogTerminationTracking = false;
    options.enableAppHangTracking = true;
    // Native close ends an active session even when consent was just withdrawn.
    options.enableAutoSessionTracking = false;
    options.enableAutoNativeBreadcrumbs = false;
    options.enableNativeTraceSync = false;
    options.enableNdkScopeSync = false;
    options.enableAutoPerformanceTracing = false;
    options.enableFramesTracking = false;
    options.captureFailedRequests = false;
    options.captureNativeFailedRequests = false;
    options.attachScreenshot = false;
    // ignore: experimental_member_use
    options.attachViewHierarchy = false;
    options.reportViewHierarchyIdentifiers = false;
    options.replay.sessionSampleRate = 0;
    options.replay.onErrorSampleRate = 0;

    // Flutter's release-mode integration otherwise turns every debugPrint into
    // a remote breadcrumb before individual call sites can classify content.
    options.enablePrintBreadcrumbs = false;
    options.sendDefaultPii = false;
    options.beforeSend = _scrubEvent;
    options.beforeBreadcrumb = _scrubBreadcrumb;
  }

  /// Scrub PII from a Sentry event before sending
  SentryEvent? _scrubEvent(SentryEvent event, Hint hint) {
    final toolCapture = _toolCaptures[hint];
    try {
      if (toolCapture == null &&
          isToolReport(event.message?.formatted, event.fingerprint)) {
        return null;
      }
      if (!policy.isEnabled()) return null;

      if (toolCapture != null) {
        _toolCaptures[hint] = null;
        final safe = _toolEvent(
          toolCapture.report,
          toolCapture.id,
          timestamp: event.timestamp,
        );
        safe.release = _safeRelease(event.release);
        safe.dist = _safeBuildNumber(event.dist);
        safe.environment = _safeEnvironment(event.environment);
        return safe;
      }
      if (isToolReport(event.message?.formatted, event.fingerprint)) {
        return null;
      }
      final isLegacyGuestMigrationEvent =
          event.message?.formatted == _legacyGuestMigrationEventName;
      final originalExceptions = event.exceptions;
      final suppressionReason = policy.suppressionReason([
        event.throwable?.runtimeType.toString(),
        event.throwable?.toString(),
        event.message?.formatted,
        event.message?.template,
        event.culprit,
        event.transaction,
        if (originalExceptions != null)
          for (final exception in originalExceptions) ...[
            exception.type,
            exception.value,
          ],
      ]);
      if (suppressionReason != null) return null;
      if (originalExceptions?.any(
            (exception) =>
                exception.type?.contains('AuthRetryableFetch') == true,
          ) ==
          true) {
        return null;
      }

      final throwable = event.throwable;
      final code = policy.errorCode(throwable);
      final tags = _scrubTags(event.tags) ?? <String, String>{};
      final contextLabel = _deriveErrorContext(event, tags);

      if (!isLegacyGuestMigrationEvent) {
        tags['error_context'] = contextLabel;
        tags['error_coded'] = code == null ? 'false' : 'true';
        if (code != null) {
          tags['error_code'] = code;
        } else {
          tags.remove('error_code');
        }
      }
      event.tags = tags.isEmpty ? null : tags;
      event.fingerprint = isLegacyGuestMigrationEvent
          ? [
              _legacyGuestMigrationEventName,
              tags['migration_outcome'] ?? 'failed',
            ]
          : code == null
          ? [SentryEvent.defaultFingerprint, contextLabel, 'uncoded']
          : [contextLabel, code];

      final message = event.message?.formatted;
      final safeMessage =
          message == _legacyGuestMigrationEventName ||
              (message != null && _eventIdPattern.hasMatch(message))
          ? message
          : contextLabel;
      event.message = SentryMessage(safeMessage!);

      event.exceptions = originalExceptions
          ?.map(
            (exception) => SentryException(
              type: _capped(exception.type, 120),
              value: code,
              stackTrace: _scrubStackTrace(exception.stackTrace),
              mechanism: _scrubMechanism(exception.mechanism),
              threadId: exception.threadId,
            ),
          )
          .toList(growable: false);
      event.threads = event.threads
          ?.map(
            (thread) => SentryThread(
              id: thread.id,
              name: thread.name == null ? null : 'app_isolate',
              crashed: thread.crashed,
              current: thread.current,
              stacktrace: _scrubStackTrace(thread.stacktrace),
            ),
          )
          .toList(growable: false);
      event.breadcrumbs = event.breadcrumbs
          ?.map(_scrubBreadcrumbData)
          .whereType<Breadcrumb>()
          .toList(growable: false);

      for (final image in event.debugMeta?.images ?? const <DebugImage>[]) {
        image.codeFile = _moduleFileName(image.codeFile);
        image.debugFile = _moduleFileName(image.debugFile);
        image.name = _moduleFileName(image.name);
      }
      _scrubContexts(event.contexts);
      final userId = event.user?.id;
      event.user = userId != null && _anonymousDeviceIdPattern.hasMatch(userId)
          ? SentryUser(id: userId)
          : null;
      event.request = null;
      final dynamic mutableEvent = event;
      (mutableEvent.extra as Map?)?.clear();
      mutableEvent.extra = null;
      (mutableEvent.unknown as Map?)?.clear();
      // Tracing is off, so any transaction name is unplanned route/user text.
      event.transaction = null;
      event.culprit = null;
      event.logger = null;
      event.serverName = null;
      event.modules?.clear();
      event.modules = null;
      event.platform = _safeEventPlatform(event.platform);
      event.release = _safeRelease(event.release);
      event.dist = _safeBuildNumber(event.dist);
      event.environment = _safeEnvironment(event.environment);
      event.type = 'default';
      return event;
    } catch (error) {
      if (toolCapture == null) {
        policy.scrubFailure('event', error);
      } else {
        reportProjectionFailure(error);
      }
      return null;
    }
  }

  Mechanism? _scrubMechanism(Mechanism? mechanism) {
    if (mechanism == null) return null;
    return Mechanism(
      type: _sdkMechanismTypes.contains(mechanism.type)
          ? mechanism.type
          : 'generic',
      handled: mechanism.handled,
      synthetic: mechanism.synthetic,
    );
  }

  /// Scrub PII from breadcrumbs.
  Breadcrumb? _scrubBreadcrumb(Breadcrumb? breadcrumb, Hint hint) {
    try {
      if (!policy.isEnabled() || breadcrumb == null) return null;
      return _scrubBreadcrumbData(breadcrumb);
    } catch (error) {
      policy.scrubFailure('breadcrumb', error);
      return null;
    }
  }

  Breadcrumb? _scrubBreadcrumbData(Breadcrumb breadcrumb) {
    final projected = _projectBreadcrumb(breadcrumb);
    if (projected != null) return projected;

    final rawMessage = breadcrumb.message;
    final message =
        breadcrumb.category == 'navigation' || breadcrumb.type == 'navigation'
        ? policy.routeToken(rawMessage)
        : rawMessage;
    final safeMessage =
        message != null &&
            _eventIdPattern.hasMatch(message) &&
            policy.redact(message) == message
        ? message
        : null;
    final data = <String, dynamic>{};
    final isToolFault = rawMessage == 'agent.tool_fault.failed';
    final isCapability =
        rawMessage?.startsWith('agent.capability_execution.') ?? false;
    final toolFields = filterToolBreadcrumbFields(
      rawMessage,
      breadcrumb.category,
      breadcrumb.data,
    );
    for (final entry
        in toolFields?.entries ?? const <MapEntry<String, Object?>>[]) {
      if (!_metadataKeyPattern.hasMatch(entry.key)) continue;
      final value = entry.value;
      if (entry.key == 'tool' ||
          (entry.key == 'origin' && (isToolFault || isCapability))) {
        final safe = policy.sanitizeTag(
          entry.key,
          value is String ? value : 'unknown',
        );
        if (safe != null) data[entry.key] = safe;
        continue;
      }
      if (isToolFault) {
        if (entry.key == 'name') continue;
        if (entry.key == 'faultCode' || entry.key == 'reason') {
          final safe = policy.sanitizeTag(
            'fault_code',
            value is String ? value : 'unknown',
          );
          if (safe != null) data[entry.key] = safe;
          continue;
        }
      }
      if (value is num || value is bool) {
        data[entry.key] = value;
      } else if (value is String &&
          value.length <= 80 &&
          policy.redact(value) == value &&
          _metadataValuePattern.hasMatch(value)) {
        data[entry.key] = value;
      }
    }
    return Breadcrumb(
      message: safeMessage,
      timestamp: breadcrumb.timestamp,
      category: policy.breadcrumbCategory(breadcrumb.category),
      type: policy.breadcrumbType(breadcrumb.type),
      level: breadcrumb.level,
      data: data.isEmpty ? null : data,
    );
  }

  SentryStackTrace? _scrubStackTrace(SentryStackTrace? stackTrace) {
    if (stackTrace == null) return null;
    return SentryStackTrace(
      frames: stackTrace.frames
          .map(
            (frame) => SentryStackFrame(
              fileName: _safeStackFile(frame.fileName),
              function: _capped(frame.function, 200),
              lineNo: frame.lineNo,
              colNo: frame.colNo,
              inApp: frame.inApp,
              package: _safeStackFile(frame.package),
              native: frame.native,
              platform: frame.platform,
              imageAddr: frame.imageAddr,
              symbolAddr: frame.symbolAddr,
              instructionAddr: frame.instructionAddr,
              rawFunction: _snapshotSymbol(frame.rawFunction),
              stackStart: frame.stackStart,
              symbol: _snapshotSymbol(frame.symbol),
            ),
          )
          .toList(growable: false),
      lang: stackTrace.lang,
      snapshot: stackTrace.snapshot,
    );
  }

  static String? _snapshotSymbol(String? value) =>
      _snapshotSymbols.contains(value) ? value : null;

  String _deriveErrorContext(
    SentryEvent event,
    Map<String, String> scrubbedTags,
  ) {
    final tagged = scrubbedTags['error_context'];
    if (tagged != null) return tagged;
    String? mechanism;
    if (event.throwableMechanism is ThrowableMechanism) {
      mechanism =
          (event.throwableMechanism as ThrowableMechanism).mechanism.type;
    } else {
      for (final exception in event.exceptions ?? const <SentryException>[]) {
        mechanism = exception.mechanism?.type;
        if (mechanism != null) break;
      }
    }
    return switch (mechanism) {
      'FlutterError' => 'flutter_error',
      'PlatformDispatcher.onError' => 'platform_error',
      _ => 'application_error',
    };
  }

  String? _capped(String? value, int maxLength) {
    if (value == null) return null;
    return value.length <= maxLength ? value : value.substring(0, maxLength);
  }

  void _scrubContexts(Contexts contexts) {
    final safe = Contexts(
      app: contexts.app == null
          ? null
          : SentryApp.fromJson(
              _safeContextFields(contexts.app!.toJson(), const {
                'app_name',
                'app_version',
                'app_identifier',
                'app_build',
                'build_type',
                'app_start_time',
                'app_memory',
                'in_foreground',
                'text_scale',
              }),
            ),
      device: contexts.device == null
          ? null
          : SentryDevice.fromJson(
              _safeContextFields(contexts.device!.toJson(), const {
                'family',
                'model',
                'model_id',
                'arch',
                'battery_level',
                'orientation',
                'manufacturer',
                'brand',
                'screen_width_pixels',
                'screen_height_pixels',
                'screen_density',
                'screen_dpi',
                'online',
                'charging',
                'low_memory',
                'simulator',
                'memory_size',
                'free_memory',
                'usable_memory',
                'storage_size',
                'free_storage',
                'external_storage_size',
                'external_free_storage',
                'boot_time',
                'processor_count',
                'cpu_description',
                'processor_frequency',
                'device_type',
                'battery_status',
                'supports_vibration',
                'supports_accelerometer',
                'supports_gyroscope',
                'supports_audio',
                'supports_location_service',
              }),
            ),
      operatingSystem: contexts.operatingSystem == null
          ? null
          : SentryOperatingSystem.fromJson(
              _safeContextFields(contexts.operatingSystem!.toJson(), const {
                'name',
                'version',
                'build',
                'kernel_version',
                'rooted',
                'raw_description',
                'theme',
              }),
            ),
      runtimes: contexts.runtimes
          .map(
            (runtime) => SentryRuntime.fromJson(
              _safeContextFields(runtime.toJson(), const {
                'name',
                'compiler',
                'version',
                'raw_description',
                'build',
              }),
            ),
          )
          .toList(growable: false),
      gpu: contexts.gpu == null
          ? null
          : SentryGpu.fromJson(
              _safeContextFields(contexts.gpu!.toJson(), const {
                'name',
                'id',
                'vendor_id',
                'vendor_name',
                'memory_size',
                'api_type',
                'multi_threaded_rendering',
                'version',
                'npot_support',
                'graphics_shader_level',
                'max_texture_size',
                'supports_compute_shaders',
                'supports_draw_call_instancing',
                'supports_geometry_shaders',
                'supports_ray_tracing',
              }),
            ),
      culture: contexts.culture == null
          ? null
          : SentryCulture.fromJson(
              _safeContextFields(contexts.culture!.toJson(), const {
                'calendar',
                'display_name',
                'locale',
                'is_24_hour_format',
                'timezone',
              }),
            ),
      trace: contexts.trace == null
          ? null
          : SentryTraceContext(
              operation: _eventIdPattern.hasMatch(contexts.trace!.operation)
                  ? contexts.trace!.operation
                  : 'default',
              traceId: contexts.trace!.traceId,
              spanId: contexts.trace!.spanId,
              parentSpanId: contexts.trace!.parentSpanId,
            ),
    );
    contexts.clear();
    for (final entry in safe.entries) {
      final value = entry.value;
      if (value == null || value is List && value.isEmpty) continue;
      contexts[entry.key] = value;
    }
  }

  Map<String, dynamic> _safeContextFields(
    Map<String, dynamic> input,
    Set<String> allowedKeys,
  ) {
    final safe = <String, dynamic>{};
    for (final entry in input.entries) {
      if (!allowedKeys.contains(entry.key)) continue;
      final value = entry.value;
      if (value is String) {
        if (value.length > 80 ||
            value.contains('/') ||
            value.contains(r'\') ||
            policy.redact(value) != value ||
            !_metadataValuePattern.hasMatch(value)) {
          continue;
        }
        safe[entry.key] = value;
      } else if (value is num || value is bool) {
        safe[entry.key] = value;
      }
    }
    return safe;
  }

  static String? _moduleFileName(String? path) =>
      path?.replaceAll(r'\', '/').split('/').last;

  String? _safeStackFile(String? value) {
    if (value == null || value.isEmpty) return null;
    final normalized = value.replaceAll('\\', '/');
    if (normalized.startsWith('package:unboundchat/')) {
      return RegExp(
            r'^package:unboundchat/[a-z0-9_./-]{1,180}\.dart$',
          ).hasMatch(normalized)
          ? normalized
          : null;
    }
    if (normalized.startsWith('dart:')) {
      return RegExp(
            r'^dart:[a-z_]+(?:/[a-z0-9_./-]{1,160}\.dart)?$',
          ).hasMatch(normalized)
          ? normalized
          : null;
    }
    final basename = normalized.split('/').last;
    return RegExp(r'^[a-z0-9_][a-z0-9_.-]{0,79}\.dart$').hasMatch(basename)
        ? basename
        : null;
  }

  String? _safeEventPlatform(String? value) {
    const allowed = {'dart'};
    return allowed.contains(value) ? value : null;
  }

  String? _safeRelease(String? value) {
    if (value == null) return null;
    return RegExp(
          r'^[A-Za-z0-9_.-]+@[0-9]+\.[0-9]+\.[0-9]+(?:[-+][A-Za-z0-9.-]+)?$',
        ).hasMatch(value)
        ? value
        : null;
  }

  String? _safeBuildNumber(String? value) {
    if (value == null) return null;
    return RegExp(r'^[0-9]{1,12}$').hasMatch(value) ? value : null;
  }

  String? _safeEnvironment(String? value) {
    const allowed = {'debug', 'production', 'verification'};
    return allowed.contains(value) ? value : null;
  }

  Map<String, String>? _scrubTags(Map<String, String>? input) {
    if (input == null) return null;
    final scrubbed = <String, String>{};
    for (final entry in input.entries) {
      final safeValue = policy.sanitizeTag(entry.key, entry.value);
      if (safeValue != null) {
        scrubbed[entry.key] = safeValue;
      }
    }
    return scrubbed;
  }

  /// Filters tool fields and indexed capability argument keys before the SDK
  /// receives a host breadcrumb.
  static Breadcrumb admitBreadcrumb(DiagnosticBreadcrumb breadcrumb) {
    final incoming = Breadcrumb(
      message: breadcrumb.message,
      category: breadcrumb.category,
      type: breadcrumb.type,
      timestamp: breadcrumb.timestamp,
      data: breadcrumb.data,
    );
    final admitted =
        _projectBreadcrumb(incoming) ??
        (incoming
          ..data = filterToolBreadcrumbFields(
            breadcrumb.message,
            breadcrumb.category,
            breadcrumb.data,
          ));
    final data = admitted.data;
    if (data != null) admitted.data = _withoutIndexedArguments(data);
    return admitted;
  }

  /// Copies host tags without indexed capability argument keys before the SDK
  /// receives them; the event hook still applies the tag rules.
  static Map<String, String> admitTags(Map<String, String> tags) =>
      _withoutIndexedArguments(tags);

  static Map<String, V> _withoutIndexedArguments<V>(Map<String, V> fields) => {
    for (final entry in fields.entries)
      if (!isIndexedArgumentKey(entry.key)) entry.key: entry.value,
  };

  static Breadcrumb? _projectBreadcrumb(Breadcrumb breadcrumb) {
    final data = projectDiagnosticBreadcrumb(
      breadcrumb.message,
      breadcrumb.data ?? const {},
    );
    if (data == null) return null;
    return Breadcrumb(
      message: breadcrumb.message,
      timestamp: breadcrumb.timestamp,
      category: projectDiagnosticCategory(breadcrumb.category),
      type: projectDiagnosticType(breadcrumb.type),
      level: breadcrumb.level,
      data: data,
    );
  }

  static SentryEvent _toolEvent(
    DiagnosticReport report,
    SentryId id, {
    DateTime? timestamp,
  }) => SentryEvent(
    eventId: id,
    timestamp: timestamp,
    message: SentryMessage(report.message),
    level: SentryLevel.warning,
    tags: Map.of(report.tags),
    fingerprint: report.fingerprint,
  );
}
