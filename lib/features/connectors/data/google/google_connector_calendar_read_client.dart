// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:googleapis/calendar/v3.dart' as google_calendar;
import 'package:timezone/data/latest_all.dart' as tz_data;
import 'package:timezone/timezone.dart' as tz;

import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../domain/google_connector_scope_registry.dart';
import '../../domain/models/connector_models.dart';
import '../repositories/connector_metadata_repository.dart';
import '../sync/connector_metadata_sync_models.dart';
import 'google_connector_auth_models.dart';
import 'google_connector_client_factory.dart';
import 'google_connector_error_mapper.dart';

final googleCalendarReadClientProvider = Provider<GoogleCalendarReadClient>((
  ref,
) {
  return GoogleCalendarReadClient(
    ref.watch(googleConnectorClientFactoryProvider),
    metadataRepository: ref.watch(connectorMetadataRepositoryProvider),
  );
});

class GoogleCalendarReadClient {
  GoogleCalendarReadClient(
    this._clientFactory, {
    ConnectorMetadataRepository? metadataRepository,
  }) : _metadataRepository = metadataRepository;

  static const _calendarListFields =
      'items(id,primary,accessRole,timeZone),nextPageToken';
  static const _eventListFields =
      'items(id,etag,status,summary,location,start,end,updated,visibility,'
      'attendees(responseStatus),attendeesOmitted),nextPageToken';
  static const _busyEventListFields =
      'items(id,status,start,end,transparency),nextPageToken';

  final GoogleConnectorClientFactory _clientFactory;
  final ConnectorMetadataRepository? _metadataRepository;

  Future<GoogleConnectorAuthorizedApi<google_calendar.CalendarApi>> _authorize(
    ConnectorMetadataSyncAccount account,
  ) {
    final repository = _metadataRepository;
    return _clientFactory.calendarApi(
      operations: const [
        GoogleConnectorOperation.calendarEventsRead,
        GoogleConnectorOperation.calendarListRead,
      ],
      mode: GoogleConnectorAuthMode.passive,
      expectedProviderAccountIdHash: account.providerAccountIdHash,
      knownGrantedScopes: account.grantedScopes,
      account: repository == null
          ? null
          : (repository: repository, accountUuid: account.accountUuid),
    );
  }

  Future<GoogleCalendarReadResult> listEvents(
    GoogleCalendarReadRequest request,
  ) {
    return guardGoogleApiErrors(() async {
      GoogleConnectorAuthorizedApi<google_calendar.CalendarApi>? authorized;
      try {
        request.cancellationToken.throwIfCancelled();
        authorized = await _authorize(request.account);
        request.cancellationToken.throwIfCancelled();

        final calendars = await _listReadableCalendars(authorized.api, request);
        final requestedAlias = normalizeGoogleCalendarAlias(
          request.calendarIdAlias,
        );
        final selectedCalendars = requestedAlias == null
            ? calendars
            : calendars
                  .where(
                    (calendar) => calendar.calendarIdAlias == requestedAlias,
                  )
                  .toList(growable: false);

        final events = <GoogleCalendarEventMetadata>[];
        var hasMore = false;
        for (final calendar in selectedCalendars) {
          request.cancellationToken.throwIfCancelled();
          if (events.length >= request.maxResults) {
            hasMore = true;
            break;
          }
          final remaining = request.maxResults - events.length;
          final response = await authorized.api.events.list(
            calendar.providerCalendarId,
            maxAttendees: 50,
            maxResults: _boundedCalendarPageSize(remaining),
            orderBy: 'startTime',
            showDeleted: false,
            singleEvents: true,
            timeMax: request.endTime.toUtc(),
            timeMin: request.startTime.toUtc(),
            $fields: _eventListFields,
          );
          request.cancellationToken.throwIfCancelled();
          hasMore =
              hasMore || response.nextPageToken?.trim().isNotEmpty == true;
          for (final event
              in response.items ?? const <google_calendar.Event>[]) {
            final item = googleCalendarEventMetadataFromApi(
              calendar: calendar,
              event: event,
            );
            if (item == null) continue;
            events.add(item);
            if (events.length >= request.maxResults) {
              hasMore =
                  hasMore || response.nextPageToken?.trim().isNotEmpty == true;
              break;
            }
          }
        }

        return GoogleCalendarReadResult(
          calendars: List.unmodifiable(selectedCalendars),
          events: List.unmodifiable(events),
          hasMore: hasMore,
        );
      } finally {
        authorized?.close();
      }
    });
  }

  Future<GoogleCalendarBusyResult> listBusy(GoogleCalendarBusyRequest request) {
    return guardGoogleApiErrors(() async {
      GoogleConnectorAuthorizedApi<google_calendar.CalendarApi>? authorized;
      try {
        request.cancellationToken.throwIfCancelled();
        authorized = await _authorize(request.account);
        request.cancellationToken.throwIfCancelled();

        final calendars = await _listReadableCalendars(
          authorized.api,
          request,
          requireComplete: true,
        );
        final requestedAliases = request.calendarIdAliases
            .map(normalizeGoogleCalendarAlias)
            .nonNulls
            .toSet();
        final selectedCalendars = requestedAliases.isEmpty
            ? calendars
            : calendars
                  .where(
                    (calendar) =>
                        requestedAliases.contains(calendar.calendarIdAlias),
                  )
                  .toList(growable: false);

        if (requestedAliases
            .difference(selectedCalendars.map((c) => c.calendarIdAlias).toSet())
            .isNotEmpty) {
          _incompleteBusyCoverage();
        }
        final intervals = <GoogleCalendarBusyInterval>[];
        final intervalLimit = request.maxBusyIntervals.clamp(1, 200);
        var pagesRead = 0;
        for (final calendar in selectedCalendars) {
          String? pageToken;
          do {
            request.cancellationToken.throwIfCancelled();
            if (intervals.length >= intervalLimit || pagesRead >= 20) {
              _incompleteBusyCoverage();
            }
            final response = await authorized.api.events.list(
              calendar.providerCalendarId,
              maxResults: _boundedCalendarPageSize(
                intervalLimit - intervals.length,
              ),
              pageToken: pageToken,
              orderBy: 'startTime',
              showDeleted: false,
              singleEvents: true,
              timeMax: request.endTime.toUtc(),
              timeMin: request.startTime.toUtc(),
              $fields: _busyEventListFields,
            );
            pagesRead++;
            request.cancellationToken.throwIfCancelled();
            for (final event
                in response.items ?? const <google_calendar.Event>[]) {
              final interval = googleCalendarBusyIntervalFromApi(
                calendar: calendar,
                event: event,
              );
              if (interval == null) continue;
              if (intervals.length >= intervalLimit) _incompleteBusyCoverage();
              intervals.add(interval);
            }
            pageToken = response.nextPageToken;
          } while (pageToken?.trim().isNotEmpty == true);
        }

        return GoogleCalendarBusyResult(
          calendars: List.unmodifiable(selectedCalendars),
          intervals: List.unmodifiable(intervals),
          hasMore: false,
        );
      } finally {
        authorized?.close();
      }
    });
  }

  Future<List<GoogleCalendarSummary>> _listReadableCalendars(
    google_calendar.CalendarApi api,
    _GoogleCalendarRequestBase request, {
    bool requireComplete = false,
  }) async {
    final result = <GoogleCalendarSummary>[];
    String? pageToken;
    var pagesRead = 0;
    do {
      request.cancellationToken.throwIfCancelled();
      final response = await api.calendarList.list(
        maxResults: 50,
        minAccessRole: 'reader',
        pageToken: pageToken,
        showDeleted: false,
        showHidden: false,
        $fields: _calendarListFields,
      );
      pagesRead++;
      for (final entry
          in response.items ?? const <google_calendar.CalendarListEntry>[]) {
        final id = entry.id?.trim();
        if (id == null || id.isEmpty) continue;
        result.add(
          GoogleCalendarSummary(
            providerCalendarId: id,
            calendarIdAlias: googleCalendarIdAlias(id),
            primary: entry.primary == true,
            timeZone: normalizeGoogleCalendarTimeZone(entry.timeZone),
          ),
        );
      }
      pageToken = response.nextPageToken;
    } while (pageToken?.trim().isNotEmpty == true &&
        result.length < 50 &&
        pagesRead < 10);
    if (requireComplete &&
        (pageToken?.trim().isNotEmpty == true || result.length > 50)) {
      _incompleteBusyCoverage();
    }
    return List.unmodifiable(result.take(50));
  }
}

class GoogleCalendarReadRequest implements _GoogleCalendarRequestBase {
  const GoogleCalendarReadRequest({
    required this.account,
    required this.startTime,
    required this.endTime,
    required this.maxResults,
    required this.cancellationToken,
    this.calendarIdAlias,
  });

  final ConnectorMetadataSyncAccount account;
  @override
  final DateTime startTime;
  @override
  final DateTime endTime;
  final int maxResults;
  @override
  final ConnectorMetadataSyncCancellationToken cancellationToken;
  final String? calendarIdAlias;
}

abstract interface class _GoogleCalendarRequestBase {
  DateTime get startTime;
  DateTime get endTime;
  ConnectorMetadataSyncCancellationToken get cancellationToken;
}

class GoogleCalendarBusyRequest implements _GoogleCalendarRequestBase {
  const GoogleCalendarBusyRequest({
    required this.account,
    required this.startTime,
    required this.endTime,
    required this.maxBusyIntervals,
    required this.cancellationToken,
    this.calendarIdAliases = const {},
  });

  final ConnectorMetadataSyncAccount account;
  @override
  final DateTime startTime;
  @override
  final DateTime endTime;
  final int maxBusyIntervals;
  @override
  final ConnectorMetadataSyncCancellationToken cancellationToken;
  final Set<String> calendarIdAliases;
}

class GoogleCalendarReadResult {
  const GoogleCalendarReadResult({
    required this.calendars,
    required this.events,
    required this.hasMore,
  });

  final List<GoogleCalendarSummary> calendars;
  final List<GoogleCalendarEventMetadata> events;
  final bool hasMore;
}

class GoogleCalendarBusyResult {
  const GoogleCalendarBusyResult({
    required this.calendars,
    required this.intervals,
    required this.hasMore,
  });

  final List<GoogleCalendarSummary> calendars;
  final List<GoogleCalendarBusyInterval> intervals;
  final bool hasMore;
}

class GoogleCalendarSummary {
  const GoogleCalendarSummary({
    required this.providerCalendarId,
    required this.calendarIdAlias,
    required this.primary,
    this.timeZone,
  });

  final String providerCalendarId;
  final String calendarIdAlias;
  final bool primary;
  final String? timeZone;
}

class GoogleCalendarBusyInterval {
  const GoogleCalendarBusyInterval({
    required this.calendarIdAlias,
    required this.startTime,
    required this.endTime,
    required this.isAllDay,
  });

  final String calendarIdAlias;
  final DateTime startTime;
  final DateTime endTime;
  final bool isAllDay;
}

class GoogleCalendarEventMetadata {
  const GoogleCalendarEventMetadata({
    required this.providerEventId,
    required this.providerCalendarId,
    required this.calendarIdAlias,
    required this.startTime,
    required this.endTime,
    required this.isAllDay,
    required this.attendeeCount,
    this.title,
    this.snippet,
    this.locationSummary,
    this.timeZone,
    this.updatedAt,
    this.etag,
  });

  final String providerEventId;
  final String providerCalendarId;
  final String calendarIdAlias;
  final DateTime startTime;
  final DateTime endTime;
  final bool isAllDay;
  final int attendeeCount;
  final String? title;
  final String? snippet;
  final String? locationSummary;
  final String? timeZone;
  final DateTime? updatedAt;
  final String? etag;

  ConnectorMetadataSyncItem toSyncItem() {
    return ConnectorMetadataSyncItem(
      kind: ConnectorItemKind.event,
      providerItemId: providerEventId,
      parentProviderItemId: providerCalendarId,
      title: title,
      mimeType: 'text/calendar',
      providerCreatedAt: startTime.toUtc(),
      providerUpdatedAt: updatedAt?.toUtc(),
      snippet: snippet,
      stableHashSource:
          '$providerCalendarId:$providerEventId:'
          '${startTime.toUtc().toIso8601String()}:'
          '${endTime.toUtc().toIso8601String()}:'
          '${updatedAt?.toUtc().toIso8601String() ?? ''}',
      versionToken: etag,
      metadata: {
        'calendarIdAlias': calendarIdAlias,
        'startTime': startTime.toUtc().toIso8601String(),
        'endTime': endTime.toUtc().toIso8601String(),
        'isAllDay': isAllDay,
        'attendeeCount': attendeeCount,
        if (timeZone != null) 'timeZone': timeZone,
        if (locationSummary != null) 'locationSummary': locationSummary,
      },
    );
  }
}

GoogleCalendarBusyInterval? googleCalendarBusyIntervalFromApi({
  required GoogleCalendarSummary calendar,
  required google_calendar.Event event,
}) {
  if (event.status == 'cancelled' || event.transparency == 'transparent') {
    return null;
  }
  final start = _calendarEventDateTime(event.start, calendar.timeZone);
  final end = _calendarEventDateTime(event.end, calendar.timeZone);
  if (start == null || end == null || !end.value.isAfter(start.value)) {
    return null;
  }
  return GoogleCalendarBusyInterval(
    calendarIdAlias: calendar.calendarIdAlias,
    startTime: start.value.toUtc(),
    endTime: end.value.toUtc(),
    isAllDay: start.isAllDay && end.isAllDay,
  );
}

GoogleCalendarEventMetadata? googleCalendarEventMetadataFromApi({
  required GoogleCalendarSummary calendar,
  required google_calendar.Event event,
}) {
  final id = event.id?.trim();
  if (id == null || id.isEmpty || event.status == 'cancelled') return null;
  final start = _calendarEventDateTime(event.start, calendar.timeZone);
  final end = _calendarEventDateTime(event.end, calendar.timeZone);
  if (start == null || end == null || !end.value.isAfter(start.value)) {
    return null;
  }
  final detailsAllowed =
      event.visibility != 'private' && event.visibility != 'confidential';
  final title = detailsAllowed
      ? normalizeGoogleCalendarDisplayText(event.summary, maxChars: 512)
      : null;
  final location = detailsAllowed
      ? normalizeGoogleCalendarDisplayText(event.location, maxChars: 256)
      : null;
  final timeZone = normalizeGoogleCalendarTimeZone(
    start.timeZone ?? end.timeZone ?? calendar.timeZone,
  );
  return GoogleCalendarEventMetadata(
    providerEventId: id,
    providerCalendarId: calendar.providerCalendarId,
    calendarIdAlias: calendar.calendarIdAlias,
    title: title,
    snippet: title,
    startTime: start.value.toUtc(),
    endTime: end.value.toUtc(),
    isAllDay: start.isAllDay && end.isAllDay,
    timeZone: timeZone,
    locationSummary: location,
    attendeeCount: event.attendees?.length ?? 0,
    updatedAt: event.updated?.toUtc(),
    etag: event.etag,
  );
}

String googleCalendarIdAlias(String providerCalendarId) {
  final digest = sha256
      .convert(utf8.encode('google_calendar_v1:$providerCalendarId'))
      .toString();
  return 'cal_${digest.substring(0, 16)}';
}

String? normalizeGoogleCalendarAlias(Object? raw) {
  if (raw == null || raw is! String) return null;
  final value = raw.trim().toLowerCase();
  return RegExp(r'^cal_[a-f0-9]{16}$').hasMatch(value) ? value : null;
}

String? normalizeGoogleCalendarTimeZone(String? raw) {
  final value = normalizeGoogleCalendarDisplayText(raw, maxChars: 80);
  if (value == null) return null;
  if (value.contains(' ') || value.contains('\\')) return null;
  return value;
}

String? normalizeGoogleCalendarDisplayText(
  String? raw, {
  required int maxChars,
}) {
  if (raw == null) return null;
  final buffer = StringBuffer();
  var pendingSpace = false;
  for (var i = 0; i < raw.length; i++) {
    final code = raw.codeUnitAt(i);
    if (code < 0x20 || code == 0x7F || code == 0x20) {
      if (!pendingSpace) {
        buffer.write(' ');
        pendingSpace = true;
      }
      continue;
    }
    buffer.writeCharCode(code);
    pendingSpace = false;
  }
  var normalized = buffer.toString().trim();
  if (normalized.isEmpty || _isBearerLikeSecret(normalized)) return null;
  if (normalized.length > maxChars) {
    normalized = normalized.substring(0, maxChars).trim();
  }
  return normalized.isEmpty ? null : normalized;
}

int _boundedCalendarPageSize(int value) {
  if (value < 1) return 1;
  if (value > 50) return 50;
  return value;
}

_CalendarEventDateTime? _calendarEventDateTime(
  google_calendar.EventDateTime? value,
  String? calendarTimeZone,
) {
  if (value == null) return null;
  final dateTime = value.dateTime;
  if (dateTime != null) {
    return _CalendarEventDateTime(
      value: dateTime.toUtc(),
      isAllDay: false,
      timeZone: value.timeZone,
    );
  }
  final date = value.date;
  if (date == null) return null;
  return _CalendarEventDateTime(
    value: tz.TZDateTime(
      _calendarLocation(value.timeZone ?? calendarTimeZone ?? 'UTC'),
      date.year,
      date.month,
      date.day,
    ).toUtc(),
    isAllDay: true,
    timeZone: value.timeZone,
  );
}

// Record the coverage refusal here; the capability kernel owns the operation's
// start/terminal event. Partial metadata must never become definitive free time.
Never _incompleteBusyCoverage() {
  const error = ConnectorMetadataSyncException(
    ConnectorMetadataSyncErrorType.providerError,
    reason: 'incomplete_calendar_coverage',
  );
  AppLogger.instance.event(
    LogEvents.syncConnectorMetadataJobDegraded,
    fields: {
      'provider': LogValue.token('calendar'),
      'phase': LogValue.token('availability_coverage'),
      'reason': LogValue.token('incomplete_calendar_coverage'),
    },
    error: error,
  );
  throw error;
}

final _calendarLocations = (() {
  tz_data.initializeTimeZones();
  return tz.timeZoneDatabase.locations;
})();

tz.Location _calendarLocation(String name) {
  final location = _calendarLocations[name];
  if (location == null) throw const FormatException('Invalid calendar zone');
  return location;
}

/// Offset-bearing values identify an instant; unqualified values identify a
/// wall time in the named calendar zone. Require an offset when DST makes that
/// wall time ambiguous, and reject nonexistent times rather than moving them.
DateTime? tryResolveGoogleCalendarDateTime(String value, String timeZone) {
  final trimmed = value.trim();
  if ((trimmed.contains('T') || trimmed.contains(' ')) &&
      RegExp(r'(?:[zZ]|[+-]\d{2}(?::?\d{2})?)$').hasMatch(trimmed)) {
    return DateTime.tryParse(trimmed)?.toUtc();
  }
  final wall = DateTime.tryParse(
    trimmed.contains('T') || trimmed.contains(' ')
        ? '${trimmed}Z'
        : '${trimmed}T00:00:00Z',
  );
  if (wall == null) return null;
  final zone = timeZone.trim();
  if (zone == 'Z' || zone == 'UTC') return wall;
  final fixedOffset = RegExp(r'^([+-])(\d{2}):(\d{2})$').firstMatch(zone);
  if (fixedOffset != null) {
    final hours = int.parse(fixedOffset[2]!);
    final minutes = int.parse(fixedOffset[3]!);
    if (hours > 14 || minutes > 59) return null;
    final sign = fixedOffset[1] == '-' ? -1 : 1;
    return wall.subtract(Duration(minutes: sign * (hours * 60 + minutes)));
  }
  final location = _calendarLocations[zone];
  if (location == null) return null;
  final matches = <DateTime>{};
  for (final offset in location.zones.map((zone) => zone.offset).toSet()) {
    final instant = wall.subtract(offset);
    final local = tz.TZDateTime.from(instant, location);
    if (local.year == wall.year &&
        local.month == wall.month &&
        local.day == wall.day &&
        local.hour == wall.hour &&
        local.minute == wall.minute &&
        local.second == wall.second &&
        local.millisecond == wall.millisecond &&
        local.microsecond == wall.microsecond) {
      matches.add(instant);
    }
  }
  return matches.length == 1 ? matches.single : null;
}

class _CalendarEventDateTime {
  const _CalendarEventDateTime({
    required this.value,
    required this.isAllDay,
    this.timeZone,
  });

  final DateTime value;
  final bool isAllDay;
  final String? timeZone;
}

bool _isBearerLikeSecret(String value) {
  final lower = value.toLowerCase();
  if (lower.contains('bearer ') ||
      lower.startsWith('ya29.') ||
      lower.contains('access_token') ||
      lower.contains('refresh_token') ||
      lower.contains('oauth_token')) {
    return true;
  }
  return RegExp(
    r'^[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]{20,}$',
  ).hasMatch(value);
}
