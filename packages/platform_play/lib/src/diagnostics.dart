// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart' show listEquals, visibleForTesting;

import 'package:platform_api/platform_api.dart';
import 'package:sentry_flutter/sentry_flutter.dart';

import 'diagnostics_privacy.dart';

typedef _ProjectedRecord = ({
  String label,
  DiagnosticLevel level,
  Map<String, int> counts,
});
typedef _RecordCapture = ({_ProjectedRecord record, SentryId id});

/// Sentry transport. The existing host consent owner can also own its session.
final class PlayDiagnostics implements DiagnosticsSessionPort {
  /// Creates an inert adapter; no SDK starts until the host initializes it.
  PlayDiagnostics({
    @visibleForTesting Duration Function()? repeatClock,
    @visibleForTesting int Function(Iterable<Object?>)? repeatHash,
  }) : _repeatClock = repeatClock ?? _monotonicClock(),
       _repeatHash = repeatHash ?? Object.hashAll;

  static const _repeatPeriod = Duration(hours: 1);
  static const _repeatCapacity = 64;
  static const _ownPackages = [
    'unboundchat',
    'unbound_platform',
    'platform_api',
  ];
  static const _catchAllContexts = {
    'application_error',
    'flutter_error',
    'platform_error',
    'zone_error',
  };
  static const _guestMigration = 'legacy_guest_migration_outcome';
  static final _frameAddress = RegExp(r'^0x[0-9a-fA-F]{1,16}$');

  final Duration Function() _repeatClock;
  final int Function(Iterable<Object?>) _repeatHash;
  final _repeatWindows = <_RepeatKey, _RepeatWindow>{};
  final _recordBindings = _RecordBindings();

  bool _withdrawn = false;
  int _revision = 0;
  PlayDiagnosticsPrivacy? _privacy;
  SentryFlutterOptions? _activeOptions;

  @override
  bool get supported => true;

  @override
  bool get isActive => !_withdrawn && Sentry.isEnabled;

  @override
  Object createNavigationObserver() => SentryNavigatorObserver();

  @override
  void withdrawConsent() {
    _withdrawn = true;
    _revision++;
    _repeatWindows.clear();
    // SentryClient reads options.transport for every envelope, including
    // client reports. HTTP can also be awaiting request creation inside send.
    final options = _activeOptions;
    _activeOptions = null;
    if (options != null) {
      options.transport = const _DiscardTransport();
      options.httpClient.close();
    }
  }

  @override
  Future<void> updateContext(DiagnosticContext context) async {
    if (context.clearIdentity) {
      await Sentry.configureScope((scope) async {
        await scope.setUser(null);
        await scope.removeTag('session_id');
      });
      return;
    }
    if (!isActive) return;
    await Sentry.configureScope((scope) {
      if (!isActive) return;
      if (context.deviceId != null)
        scope.setUser(SentryUser(id: context.deviceId));
      final tags = PlayDiagnosticsPrivacy.admitTags(context.tags);
      for (final entry in tags.entries) {
        scope.setTag(entry.key, entry.value);
      }
    });
  }

  @override
  Future<String?> captureException({
    required Object throwable,
    StackTrace? stackTrace,
    required DiagnosticContext context,
  }) async {
    if (!isActive) return null;
    final id = await Sentry.captureException(
      throwable,
      stackTrace: stackTrace,
      hint: _hint(exceptionContext: context.tags['error_context']),
      withScope: (scope) {
        final tags = PlayDiagnosticsPrivacy.admitTags(context.tags);
        for (final entry in tags.entries) {
          scope.setTag(entry.key, entry.value);
        }
        scope.setUser(
          context.deviceId == null ? null : SentryUser(id: context.deviceId),
        );
      },
    );
    return id.toString();
  }

  @override
  Future<String?> captureReport(DiagnosticReport report) async {
    if (!isActive) return null;
    final privacy = _privacy;
    final SentryEvent event;
    final Hint hint;
    try {
      if (PlayDiagnosticsPrivacy.isToolReport(
        report.message,
        report.fingerprint,
      )) {
        hint = _hint();
        final projected = privacy?.prepareToolCapture(report, hint);
        if (projected == null) return null;
        event = projected;
      } else {
        hint = _hint(guestReport: _isGuestFailure(report.fingerprint));
        event = SentryEvent(
          message: SentryMessage(report.message),
          level: _level(report.level),
          tags: PlayDiagnosticsPrivacy.admitTags(report.tags),
          fingerprint: report.fingerprint,
        );
      }
    } catch (error) {
      privacy?.reportProjectionFailure(error);
      return null;
    }
    final id = await Sentry.captureEvent(event, hint: hint);
    return id.toString();
  }

  @override
  Future<void> recordBreadcrumb(DiagnosticBreadcrumb breadcrumb) async {
    if (!isActive) return;
    await Sentry.addBreadcrumb(
      PlayDiagnosticsPrivacy.admitBreadcrumb(breadcrumb),
      hint: _hint(),
    );
  }

  @override
  Future<void> initialize(
    DiagnosticsConfiguration configuration,
    PlatformAppRunner appRunner,
  ) async {
    final revision = ++_revision;
    _withdrawn = !configuration.consentGranted;
    if (_withdrawn || configuration.endpoint.isEmpty) {
      await close();
      await appRunner();
      return;
    }
    await SentryFlutter.init(
      (options) => _configureOptions(options, configuration, revision),
      appRunner: appRunner,
    );
    if (_withdrawn || revision != _revision) await Sentry.close();
  }

  /// Exercises the real SDK options without native hooks or remote transport.
  @visibleForTesting
  void configureOptionsForTesting(
    SentryFlutterOptions options,
    DiagnosticsConfiguration configuration,
  ) {
    final revision = ++_revision;
    _withdrawn = !configuration.consentGranted;
    _configureOptions(options, configuration, revision);
  }

  bool _current(int revision, Hint hint) =>
      !_withdrawn &&
      revision == _revision &&
      (hint.get('diagnostics_revision') == null ||
          hint.get('diagnostics_revision') == revision);

  Hint _hint({String? exceptionContext, bool guestReport = false}) =>
      Hint.withMap({
        'diagnostics_revision': _revision,
        'diagnostics_exception_context': ?exceptionContext,
        if (guestReport) 'diagnostics_guest_report': true,
      });

  void _configureOptions(
    SentryFlutterOptions options,
    DiagnosticsConfiguration configuration,
    int revision,
  ) {
    if (_withdrawn || revision != _revision) {
      options.dsn = '';
      options.autoInitializeNativeSdk = false;
      options.transport = const _DiscardTransport();
      return;
    }
    _activeOptions = options;
    options.dsn = configuration.endpoint;
    options.environment = configuration.environment;
    options.sampleRate = configuration.sampleRate;
    final privacy = configuration.privacy;
    final privacyAdapter = _privacy = privacy == null
        ? null
        : PlayDiagnosticsPrivacy(privacy);
    if (privacyAdapter != null) {
      privacyAdapter.configurePrivacyOptions(options);
      final beforeSend = options.beforeSend!;
      final beforeBreadcrumb = options.beforeBreadcrumb!;
      options.beforeSend = (event, hint) {
        if (!_current(revision, hint)) return null;
        final capture = _recordBindings.takeEvent(hint);
        if (capture != null) {
          return _recordEvent(capture, privacy: privacyAdapter);
        }
        if (hint.get('platform_record') != null) return null;
        final exceptions = event.exceptions;
        final admitted = beforeSend(event, hint);
        // PlayDiagnosticsPrivacy supplies a synchronous callback.
        return _limitAdmitted(admitted as SentryEvent?, hint, exceptions);
      };
      options.beforeBreadcrumb = (breadcrumb, hint) {
        if (!_current(revision, hint)) return null;
        final bound = _recordBindings.takeBreadcrumb(hint);
        if (bound != null) return bound;
        if (hint.get('platform_record') != null) return null;
        return beforeBreadcrumb(breadcrumb, hint);
      };
      options.tracesSampleRate = 0;
      return;
    }
    options.sendDefaultPii = false;
    options.tracesSampleRate = 0;
    options.attachStacktrace = false;
    options.attachThreads = false;
    options.enableLogs = false;
    options.enableMetrics = false;
    // Automatic exception text and native reports have not crossed the
    // host's sanitizer. This small port accepts only code/count records.
    options.autoInitializeNativeSdk = false;
    options.enableAutoSessionTracking = false;
    options.enableAutoPerformanceTracing = false;
    options.enableFramesTracking = false;
    options.enablePrintBreadcrumbs = false;
    options.enableAutoNativeBreadcrumbs = false;
    options.beforeBreadcrumb = (breadcrumb, hint) {
      if (!_current(revision, hint)) return null;
      return _recordBindings.takeBreadcrumb(hint);
    };
    options.beforeSend = (event, hint) {
      if (!_current(revision, hint)) return null;
      final capture = _recordBindings.takeEvent(hint);
      return capture == null ? null : _recordEvent(capture);
    };
  }

  SentryEvent? _recordEvent(
    _RecordCapture capture, {
    PlayDiagnosticsPrivacy? privacy,
  }) {
    final record = capture.record;
    final event = _event(record, capture.id);
    try {
      return record.level == DiagnosticLevel.error &&
              (privacy?.policy.isEnabled() ?? true)
          ? _limitRepeat(event, ['record', record.label])
          : event;
    } catch (error) {
      privacy?.reportProjectionFailure(error);
      return null;
    }
  }

  SentryEvent? _limitAdmitted(
    SentryEvent? event,
    Hint hint,
    List<SentryException>? originalExceptions,
  ) {
    if (event == null) return null;
    final tags = event.tags;
    if (originalExceptions == null || originalExceptions.isEmpty) {
      final stage = tags?['migration_stage'];
      final attempt = tags?['migration_attempt'];
      final errorType = tags?['migration_error_type'];
      if (hint.get('diagnostics_guest_report') == true &&
          event.level == SentryLevel.error &&
          _isGuestFailure(event.fingerprint) &&
          tags?['migration_outcome'] == 'failed' &&
          _bounded(stage, 80) &&
          stage != 'unknown' &&
          (errorType == null || _bounded(errorType, 80)) &&
          (attempt == 'initial' || attempt == 'retry')) {
        return _limitRepeat(event, ['guest', stage, attempt, errorType]);
      }
      return event;
    }
    if (originalExceptions.length != 1) return event;
    final exception = originalExceptions.single;
    // The Android SDK may nest JVM causes inside a single Dart exception.
    // ignore: invalid_use_of_internal_member
    if (exception.exceptions?.isNotEmpty ?? false) return event;
    final type = exception.type;
    final context = tags?['error_context'];
    final code = tags?['error_code'];
    if (!_bounded(type, 120) ||
        !_bounded(context, 80) ||
        (code != null && !_bounded(code, 96))) {
      return event;
    }

    final stack = exception.stackTrace;
    if (stack != null &&
        stack.snapshot != true &&
        hint.get(TypeCheckHint.currentStackTrace) != true) {
      final ownFrame = _ownFrame(stack.frames);
      if (ownFrame != null) {
        return _limitRepeat(event, [
          'own',
          type,
          context,
          ownFrame.absPath,
          ownFrame.function,
          ownFrame.lineNo,
          ownFrame.colNo,
          code,
        ]);
      }
      final addresses = event.exceptions?.single.stackTrace?.frames.reversed
          .take(128)
          .map((frame) => frame.instructionAddr)
          .whereType<String>()
          .where(_frameAddress.hasMatch)
          .take(3)
          .toList();
      if (addresses != null && addresses.isNotEmpty) {
        return _limitRepeat(event, ['address', type, context, ...addresses]);
      }
    }

    final explicitContext =
        hint.get('diagnostics_exception_context') == context;
    if (code != null ||
        (explicitContext && !_catchAllContexts.contains(context))) {
      return _limitRepeat(event, ['fallback', type, context, code]);
    }
    return event;
  }

  SentryEvent? _limitRepeat(SentryEvent event, List<Object?> identity) {
    // Only bounded identity components are retained, in the window table.
    final hashes = (_repeatHash(identity), _repeatHash(identity.reversed));
    final key = _RepeatKey(hashes, identity);
    final window = _repeatWindows[key];
    if (window == null) {
      if (_repeatWindows.length < _repeatCapacity) {
        _repeatWindows[key] = _RepeatWindow(_repeatClock());
      }
      return event;
    }
    final now = _repeatClock();
    if (now - window.admittedAt < _repeatPeriod) {
      window.dropped++;
      return null;
    }
    // ignore: deprecated_member_use
    event.extra = {'dropped_repeat_count': window.dropped};
    _repeatWindows[key] = _RepeatWindow(now);
    return event;
  }

  @override
  Future<void> capture(DiagnosticRecord record) async {
    if (!isActive) return;
    final projected = PlayDiagnosticsPrivacy.projectRecord(record);
    if (projected == null) return;
    final id = SentryId.newId();
    final hint = _hint();
    _recordBindings.bindEvent(hint, (record: projected, id: id));
    await Sentry.captureEvent(_event(projected, id), hint: hint);
  }

  @override
  Future<void> addBreadcrumb(DiagnosticRecord record) async {
    if (!isActive) return;
    final projected = PlayDiagnosticsPrivacy.projectRecord(record);
    if (projected == null) return;
    final hint = _hint();
    _recordBindings.bindBreadcrumb(hint, projected);
    await Sentry.addBreadcrumb(_recordBreadcrumb(projected), hint: hint);
  }

  @override
  Future<void> close() async {
    // Normal quit still lets the SDK drain. Only an explicit withdrawal
    // cancels transport work before close.
    _withdrawn = true;
    _revision++;
    await Sentry.close();
    _activeOptions = null;
  }
}

final class _DiscardTransport implements Transport {
  const _DiscardTransport();

  @override
  Future<SentryId?> send(SentryEnvelope envelope) async =>
      const SentryId.empty();
}

Duration Function() _monotonicClock() {
  final stopwatch = Stopwatch()..start();
  return () => stopwatch.elapsed;
}

// Record hints carry one-use metadata private to each SDK hook.
final class _RecordBindings {
  final _recordCaptures = Expando<_RecordCapture>();
  final _recordBreadcrumbs = Expando<_ProjectedRecord>();

  void bindEvent(Hint hint, _RecordCapture capture) {
    _recordCaptures[hint] = capture;
  }

  void bindBreadcrumb(Hint hint, _ProjectedRecord record) {
    _recordBreadcrumbs[hint] = record;
  }

  _RecordCapture? takeEvent(Hint hint) => _take(_recordCaptures, hint);

  Breadcrumb? takeBreadcrumb(Hint hint) {
    final record = _take(_recordBreadcrumbs, hint);
    return record == null ? null : _recordBreadcrumb(record);
  }

  T? _take<T extends Object>(Expando<T> bindings, Hint hint) {
    final record = bindings[hint];
    if (record != null) bindings[hint] = null;
    return record;
  }
}

final class _RepeatKey {
  _RepeatKey(this._hashes, this._identity);

  final (int, int) _hashes;
  final List<Object?> _identity;

  @override
  int get hashCode => _hashes.hashCode;

  @override
  bool operator ==(Object other) =>
      other is _RepeatKey &&
      _hashes == other._hashes &&
      listEquals(_identity, other._identity);
}

final class _RepeatWindow {
  _RepeatWindow(this.admittedAt);

  final Duration admittedAt;
  int dropped = 0;
}

bool _bounded(String? value, int maxLength) =>
    value != null && value.isNotEmpty && value.length <= maxLength;

SentryStackFrame? _ownFrame(List<SentryStackFrame> frames) {
  // The SDK places the newest frame last.
  for (final frame in frames.reversed.take(128)) {
    final path = frame.absPath;
    if (path == null ||
        !PlayDiagnostics._ownPackages.any(
          (name) => path.startsWith('package:$name/'),
        )) {
      continue;
    }
    return _bounded(path, 512) &&
            _bounded(frame.function, 200) &&
            (frame.lineNo ?? 0) > 0
        ? frame
        : null;
  }
  return null;
}

bool _isGuestFailure(List<String>? fingerprint) =>
    fingerprint?.length == 2 &&
    fingerprint!.first == PlayDiagnostics._guestMigration &&
    fingerprint.last == 'failed';

SentryLevel _level(DiagnosticLevel level) => switch (level) {
  DiagnosticLevel.info => SentryLevel.info,
  DiagnosticLevel.warning => SentryLevel.warning,
  DiagnosticLevel.error => SentryLevel.error,
};

SentryEvent _event(_ProjectedRecord record, SentryId eventId) => SentryEvent(
  eventId: eventId,
  message: SentryMessage(record.label),
  level: _level(record.level),
  tags: const {'platform_record': 'true'},
  // beforeSend rebuilds the record here to discard scope enrichment.
  breadcrumbs: const [],
  contexts: Contexts.fromJson({'counts': record.counts}),
);

Breadcrumb _recordBreadcrumb(_ProjectedRecord record) => Breadcrumb(
  category: record.label,
  type: 'http',
  level: _level(record.level),
  timestamp: DateTime.now().toUtc(),
  data: record.counts,
);
