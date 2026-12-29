// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:timezone/data/latest_all.dart' as tz_data;
import 'package:timezone/timezone.dart' as tz;

import '../../../../core/errors/exceptions.dart';
import '../../../../features/agent/data/repositories/agent_schedule_job_repository.dart';
import '../../../logging/app_logger.dart';
import '../../../logging/log_events.dart';
import '../../../logging/log_event.dart';
import '../../../logging/log_fields.dart';
import 'schedule_diagnostics.dart';

/// Refuses scheduling when the host cannot supply an honest IANA zone.
final class ScheduleTimeZoneUnavailable
    with LoggableError
    implements Exception {
  const ScheduleTimeZoneUnavailable();
  @override
  String get errorCode => AppErrorCode.agentCronTimeZoneUnavailable;
}

/// Registers OS wake requests and asks the OS for its IANA time zone.
final class SchedulePlatform {
  const SchedulePlatform(
    this.jobs, {
    required this.wakeTitle,
    required this.wakeBody,
    this.platform,
    this.environment,
    this.file = File.new,
  });

  final AgentScheduleJobRepository jobs;
  final String Function() wakeTitle;
  final String Function() wakeBody;

  /// Host override for controlled platform-channel tests.
  final TargetPlatform? platform;

  /// Host inputs can be replaced without reading the test machine's settings.
  final Map<String, String>? environment;
  final File Function(String path) file;

  bool get _isLinux =>
      platform == null ? Platform.isLinux : platform == TargetPlatform.linux;
  bool get _isWindows => platform == null
      ? Platform.isWindows
      : platform == TargetPlatform.windows;
  bool get _isAndroid => platform == null
      ? Platform.isAndroid
      : platform == TargetPlatform.android;
  bool get _isIOS =>
      platform == null ? Platform.isIOS : platform == TargetPlatform.iOS;
  bool get _isMacOS =>
      platform == null ? Platform.isMacOS : platform == TargetPlatform.macOS;
  static const channel = MethodChannel('com.marko.unboundchat/agent_schedule');

  /// Returns a validated IANA zone, with a logged UTC fallback on Linux.
  Future<String> timeZone() async {
    tz_data.initializeTimeZones();
    if (_isLinux) return _linuxTimeZone();
    if (_isMacOS) return _macOSTimeZone();
    final name = _isAndroid || _isIOS || _isWindows
        ? await channel.invokeMethod<String>('timeZone')
        : (environment ?? Platform.environment)['TZ'] ?? tz.local.name;
    if (name == null || name.isEmpty) {
      throw const ScheduleTimeZoneUnavailable();
    }
    if (!_isAndroid &&
        !_isIOS &&
        !_isWindows &&
        name == 'UTC' &&
        DateTime.now().timeZoneOffset != Duration.zero) {
      throw const ScheduleTimeZoneUnavailable();
    }
    tz.getLocation(name);
    if (_isWindows) {
      AppLogger.instance.event(
        LogEvents.agentRuntimeScheduleZoneObserved,
        fields: {'phase': LogValue.token('windows_system_iana')},
      );
    }
    return name;
  }

  Future<String> _macOSTimeZone() async {
    try {
      final override = (environment ?? Platform.environment)['TZ'];
      final configured = _ianaZoneName(override);
      if (override != null && configured == null) {
        throw const ScheduleTimeZoneUnavailable();
      }
      // macOS links /etc/localtime into /var/db/timezone/zoneinfo. The
      // resolved IANA name retains future DST rules, unlike the current offset.
      final name =
          configured ??
          _ianaZoneName(await file('/etc/localtime').resolveSymbolicLinks());
      if (name == null) throw const ScheduleTimeZoneUnavailable();
      AppLogger.instance.event(
        LogEvents.agentRuntimeScheduleZoneObserved,
        fields: {
          'phase': LogValue.token(
            configured == null ? 'macos_system_iana' : 'macos_configured_iana',
          ),
        },
      );
      return name;
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.agentRuntimeScheduleZoneDegraded,
        fields: {
          'phase': LogValue.token('macos_zone_discovery'),
          'failureType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(
            AppErrorCode.agentCronTimeZoneUnavailable,
          ),
        },
      );
      throw const ScheduleTimeZoneUnavailable();
    }
  }

  Future<String> _linuxTimeZone() async {
    final configured = _ianaZoneName(
      (environment ?? Platform.environment)['TZ'],
    );
    if (configured != null) return configured;

    // Report read errors once, only if no later source can recover the zone.
    Object? localtimeError;
    Object? timezoneError;
    try {
      final target = await file('/etc/localtime').resolveSymbolicLinks();
      final name = _ianaZoneName(target);
      if (name != null) return name;
      // A copied TZif file has no IANA name; /etc/timezone may still supply it.
    } on FileSystemException catch (error) {
      localtimeError = error;
    }
    try {
      final name = _ianaZoneName(await file('/etc/timezone').readAsString());
      if (name != null) return name;
    } on FileSystemException catch (error) {
      timezoneError = error;
    } on FormatException catch (error) {
      timezoneError = error;
    }
    AppLogger.instance.event(
      LogEvents.agentRuntimeScheduleZoneDegraded,
      fields: {
        'localtimeError': LogValue.errorType(localtimeError),
        'timezoneError': LogValue.errorType(timezoneError),
      },
    );
    return 'UTC';
  }

  String? _ianaZoneName(String? value) {
    if (value == null) return null;
    var name = value.trim();
    if (name.startsWith(':')) name = name.substring(1);
    if (name.startsWith('/')) {
      final target = p.posix.normalize(name);
      const marker = '/zoneinfo/';
      final index = target.indexOf(marker);
      if (index < 0) return null;
      name = target.substring(index + marker.length);
    }
    // These alternate zoneinfo trees use the same IANA names.
    for (final prefix in ['posix/', 'right/']) {
      if (name.startsWith(prefix)) name = name.substring(prefix.length);
    }
    return tz.timeZoneDatabase.locations.containsKey(name) ? name : null;
  }

  /// Android arms the earliest due time; periodic work remains a safety net.
  Future<void> register() async {
    if (_isAndroid) {
      final timer = Stopwatch()..start();
      AppLogger.instance.event(
        LogEvents.agentScheduleWakeStarted,
        fields: {'phase': LogValue.token('register')},
      );
      var phase = 'load_jobs';
      try {
        final rows = await jobs.list();
        final activeIds = rows.where((job) => !job.paused).map((job) => job.id);
        final pending =
            await (jobs.database.select(jobs.database.agentScheduleOccurrences)
                  ..where(
                    (row) =>
                        row.status.isIn(['claimed', 'started']) |
                        (row.status.equals('due') & row.jobId.isIn(activeIds)),
                  ))
                .get();
        final dates = [
          for (final job in rows)
            if (!job.paused && job.nextDueAt != null) job.nextDueAt!,
          for (final occurrence in pending)
            if (occurrence.status == 'due') occurrence.dueAt,
        ]..sort();
        final due = dates.firstOrNull;
        // Claimed one-shots have no next due time. Keep their running engine;
        // never replace it when arming a different occurrence.
        final active = due != null || pending.isNotEmpty;
        phase = active ? 'register' : 'unregister';
        final receipt = await channel.invokeMapMethod<String, Object?>(
          phase,
          active ? {'dueAtMs': due?.millisecondsSinceEpoch} : null,
        );
        AppLogger.instance.event(
          LogEvents.agentScheduleWakeOk,
          fields: {
            'phase': LogValue.token(phase),
            'policy': LogValue.token(active ? 'workmanager_one_off' : 'none'),
            'exact': LogValue.flag(false),
            'fallbackIntervalMs': LogValue.count(900000),
            if (due != null)
              'dueAtMs': LogValue.number(due.millisecondsSinceEpoch),
            if (receipt?['initialDelayMs'] case final int delay)
              'initialDelayMs': LogValue.number(delay),
            if (receipt?['nativeStartedAtMs'] case final int started)
              'nativeStartedAtMs': LogValue.number(started),
            if (receipt?['wakeDueAtMs'] case final int wakeDue)
              'wakeDueAtMs': LogValue.number(wakeDue),
            if (receipt?['nativeLateByMs'] case final int nativeLate)
              'nativeLateByMs': LogValue.number(nativeLate),
            if (receipt?['deviceIdle'] case final bool idle)
              'deviceIdle': LogValue.flag(idle),
            if (receipt?['powerSave'] case final bool saving)
              'powerSave': LogValue.flag(saving),
            if (receipt?['backgroundRestricted'] case final bool restricted)
              'backgroundRestricted': LogValue.flag(restricted),
            'elapsedMs': LogValue.elapsed(timer.elapsed),
          },
        );
      } catch (error) {
        AppLogger.instance.event(
          scheduleTickErrorEvent(error).outcome == LogOutcome.timedOut
              ? LogEvents.agentScheduleWakeTimedOut
              : LogEvents.agentScheduleWakeFailed,
          fields: {
            'phase': LogValue.token(phase),
            'errorCode': LogValue.errorCode(scheduleErrorCode(error)),
            'errorRuntimeType': LogValue.errorType(
              scheduleUnderlyingError(error),
            ),
            'elapsedMs': LogValue.elapsed(timer.elapsed),
          },
        );
        rethrow;
      }
    } else if (_isIOS) {
      final due = (await jobs.list())
          .where((job) => !job.paused && job.nextDueAt != null)
          .map((job) => job.nextDueAt!)
          .fold<DateTime?>(
            null,
            (earliest, item) =>
                earliest == null || item.isBefore(earliest) ? item : earliest,
          );
      if (due == null) {
        await channel.invokeMethod<void>('unregister');
      } else {
        await channel.invokeMethod<void>('schedule', {
          'dueAtMs': due.millisecondsSinceEpoch,
          'title': wakeTitle(),
          'body': wakeBody(),
        });
      }
    }
  }

  /// Removes only this scheduler's OS work.
  Future<void> unregister() async {
    if (_isAndroid || _isIOS) {
      await channel.invokeMethod<void>('unregister');
    }
  }
}
