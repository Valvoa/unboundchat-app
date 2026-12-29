// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:timezone/data/latest_all.dart' as tz_data;
import 'package:timezone/timezone.dart' as tz;

const agentCalendarEventDraftArtifactType = 'calendar_event_draft';
const agentCalendarEventDraftJsonVersion = 1;
const agentCalendarEventDraftMimeType =
    'application/vnd.unboundchat.calendar-event-draft+json';

enum AgentCalendarEventDraftStatus {
  editing,
  ready,
  providerEventCreated,
  archived;

  String get jsonName {
    return switch (this) {
      AgentCalendarEventDraftStatus.editing => 'editing',
      AgentCalendarEventDraftStatus.ready => 'ready',
      AgentCalendarEventDraftStatus.providerEventCreated =>
        'provider_event_created',
      AgentCalendarEventDraftStatus.archived => 'archived',
    };
  }

  static AgentCalendarEventDraftStatus fromJson(Object? value) {
    final raw = value?.toString().trim();
    for (final status in AgentCalendarEventDraftStatus.values) {
      if (status.name == raw || status.jsonName == raw) return status;
    }
    return AgentCalendarEventDraftStatus.editing;
  }
}

class AgentCalendarEventDraft {
  const AgentCalendarEventDraft({
    this.title = '',
    this.startTime = '',
    this.endTime = '',
    this.timeZone = '',
    this.location = '',
    this.conferencingNote = '',
    this.attendees = const [],
    this.description = '',
    this.calendarTargetAlias,
    this.sourceThreadId,
    this.sourceEventId,
    this.status = AgentCalendarEventDraftStatus.editing,
  });

  factory AgentCalendarEventDraft.fromJson(Object? value) {
    if (value is String) {
      return AgentCalendarEventDraft.fromJson(jsonDecode(value));
    }
    if (value is! Map) {
      throw const FormatException(
        'Calendar event draft JSON must be an object.',
      );
    }
    final version = (value['version'] as num?)?.toInt() ?? 0;
    if (version != agentCalendarEventDraftJsonVersion) {
      throw const FormatException(
        'Unsupported calendar event draft JSON version.',
      );
    }
    return AgentCalendarEventDraft(
      title: _rawText(value['title']),
      startTime: _rawText(value['startTime'] ?? value['start_time']),
      endTime: _rawText(value['endTime'] ?? value['end_time']),
      timeZone: _rawText(
        value['timeZone'] ?? value['timezone'] ?? value['time_zone'],
      ),
      location: _rawText(value['location']),
      conferencingNote: _rawText(
        value['conferencingNote'] ?? value['conferencing_note'],
      ),
      attendees: parseAttendees(value['attendees']),
      description: _rawText(value['description']),
      calendarTargetAlias: _rawOptionalText(
        value['calendarTargetAlias'] ?? value['calendar_target_alias'],
      ),
      sourceThreadId: _rawOptionalText(
        value['sourceThreadId'] ?? value['source_thread_id'],
      ),
      sourceEventId: _rawOptionalText(
        value['sourceEventId'] ?? value['source_event_id'],
      ),
      status: AgentCalendarEventDraftStatus.fromJson(value['status']),
    );
  }

  factory AgentCalendarEventDraft.fromArguments(
    Map<String, dynamic> arguments,
  ) {
    return AgentCalendarEventDraft(
      title: _rawText(arguments['title']),
      startTime: _rawText(arguments['start_time'] ?? arguments['startTime']),
      endTime: _rawText(arguments['end_time'] ?? arguments['endTime']),
      timeZone: _rawText(
        arguments['timezone'] ??
            arguments['time_zone'] ??
            arguments['timeZone'],
      ),
      location: _rawText(arguments['location']),
      conferencingNote: _rawText(
        arguments['conferencing_note'] ?? arguments['conferencingNote'],
      ),
      attendees: parseAttendees(arguments['attendees']),
      description: _rawText(arguments['description']),
      calendarTargetAlias: _rawOptionalText(
        arguments['calendar_target_alias'] ?? arguments['calendarTargetAlias'],
      ),
      sourceThreadId: _rawOptionalText(
        arguments['source_thread_id'] ?? arguments['sourceThreadId'],
      ),
      sourceEventId: _rawOptionalText(
        arguments['source_event_id'] ?? arguments['sourceEventId'],
      ),
      status: AgentCalendarEventDraftStatus.fromJson(arguments['status']),
    );
  }

  final String title;
  final String startTime;
  final String endTime;
  final String timeZone;
  final String location;
  final String conferencingNote;
  final List<String> attendees;
  final String description;
  final String? calendarTargetAlias;
  final String? sourceThreadId;
  final String? sourceEventId;
  final AgentCalendarEventDraftStatus status;

  int get attendeeCount => attendees.length;

  bool get hasCalendarTarget => calendarTargetAlias != null;

  bool get hasSourceContext => sourceThreadId != null || sourceEventId != null;

  int? get durationMinutes {
    final start = _parseDateTime(startTime, timeZone);
    final end = _parseDateTime(endTime, timeZone);
    if (start == null || end == null || !end.isAfter(start)) return null;
    return end.difference(start).inMinutes;
  }

  AgentCalendarEventDraft copyWith({
    String? title,
    String? startTime,
    String? endTime,
    String? timeZone,
    String? location,
    String? conferencingNote,
    List<String>? attendees,
    String? description,
    Object? calendarTargetAlias = _sentinel,
    Object? sourceThreadId = _sentinel,
    Object? sourceEventId = _sentinel,
    AgentCalendarEventDraftStatus? status,
  }) {
    return AgentCalendarEventDraft(
      title: title ?? this.title,
      startTime: startTime ?? this.startTime,
      endTime: endTime ?? this.endTime,
      timeZone: timeZone ?? this.timeZone,
      location: location ?? this.location,
      conferencingNote: conferencingNote ?? this.conferencingNote,
      attendees: attendees ?? this.attendees,
      description: description ?? this.description,
      calendarTargetAlias: identical(calendarTargetAlias, _sentinel)
          ? this.calendarTargetAlias
          : calendarTargetAlias as String?,
      sourceThreadId: identical(sourceThreadId, _sentinel)
          ? this.sourceThreadId
          : sourceThreadId as String?,
      sourceEventId: identical(sourceEventId, _sentinel)
          ? this.sourceEventId
          : sourceEventId as String?,
      status: status ?? this.status,
    );
  }

  AgentCalendarEventDraft normalizedForSave() {
    return AgentCalendarEventDraft(
      title: _normalizeDraftText(title, _maxTitleChars),
      startTime: _normalizeDraftText(startTime, _maxDateTimeChars),
      endTime: _normalizeDraftText(endTime, _maxDateTimeChars),
      timeZone: _normalizeDraftText(timeZone, _maxTimeZoneChars),
      location: _normalizeDraftText(location, _maxLocationChars),
      conferencingNote: _normalizeDraftText(
        conferencingNote,
        _maxConferencingNoteChars,
      ),
      attendees: List.unmodifiable(_dedupeAttendees(attendees)),
      description: _normalizeDraftText(
        description,
        _maxDescriptionChars,
        trimRight: true,
      ),
      calendarTargetAlias:
          _safeCalendarAlias(calendarTargetAlias) ?? calendarTargetAlias,
      sourceThreadId: _safeLocalHandle(sourceThreadId) ?? sourceThreadId,
      sourceEventId: _safeLocalHandle(sourceEventId) ?? sourceEventId,
      status: status,
    );
  }

  AgentCalendarEventDraftValidation validate() {
    final errors = <AgentCalendarEventDraftValidationIssue>[];
    final normalized = normalizedForSave();
    final parsedStart = _parseDateTime(
      normalized.startTime,
      normalized.timeZone,
    );
    final parsedEnd = _parseDateTime(normalized.endTime, normalized.timeZone);

    if (!_isSafeText(title, maxChars: _maxTitleChars)) {
      errors.add(AgentCalendarEventDraftValidationIssue.invalidTitle);
    }
    if (requiresReadyFields && normalized.title.isEmpty) {
      errors.add(AgentCalendarEventDraftValidationIssue.missingTitle);
    }
    if (requiresReadyFields && normalized.startTime.isEmpty) {
      errors.add(AgentCalendarEventDraftValidationIssue.missingStartTime);
    } else if (normalized.startTime.isNotEmpty && parsedStart == null) {
      errors.add(AgentCalendarEventDraftValidationIssue.invalidStartTime);
    }
    if (requiresReadyFields && normalized.endTime.isEmpty) {
      errors.add(AgentCalendarEventDraftValidationIssue.missingEndTime);
    } else if (normalized.endTime.isNotEmpty && parsedEnd == null) {
      errors.add(AgentCalendarEventDraftValidationIssue.invalidEndTime);
    }
    if (parsedStart != null &&
        parsedEnd != null &&
        !parsedEnd.isAfter(parsedStart)) {
      errors.add(AgentCalendarEventDraftValidationIssue.invalidDateRange);
    }
    if (!_hasValidTimeZoneContext(
      startTime: normalized.startTime,
      endTime: normalized.endTime,
      timeZone: normalized.timeZone,
    )) {
      errors.add(AgentCalendarEventDraftValidationIssue.invalidTimeZone);
    }
    _validateAttendees(attendees, errors: errors);
    if (attendees.length > _maxAttendeeCount) {
      errors.add(AgentCalendarEventDraftValidationIssue.tooManyAttendees);
    }
    if (!_isSafeText(location, maxChars: _maxLocationChars)) {
      errors.add(AgentCalendarEventDraftValidationIssue.invalidLocation);
    }
    if (!_isSafeText(conferencingNote, maxChars: _maxConferencingNoteChars)) {
      errors.add(
        AgentCalendarEventDraftValidationIssue.invalidConferencingNote,
      );
    }
    if (!_isSafeText(
      description,
      maxChars: _maxDescriptionChars,
      allowNewlines: true,
    )) {
      errors.add(AgentCalendarEventDraftValidationIssue.invalidDescription);
    }
    if (calendarTargetAlias != null &&
        _safeCalendarAlias(calendarTargetAlias) == null) {
      errors.add(AgentCalendarEventDraftValidationIssue.invalidCalendarTarget);
    }
    if ((sourceThreadId != null && _safeLocalHandle(sourceThreadId) == null) ||
        (sourceEventId != null && _safeLocalHandle(sourceEventId) == null)) {
      errors.add(AgentCalendarEventDraftValidationIssue.invalidSourceReference);
    }
    return AgentCalendarEventDraftValidation(List.unmodifiable(errors));
  }

  bool get requiresReadyFields {
    return status == AgentCalendarEventDraftStatus.ready ||
        status == AgentCalendarEventDraftStatus.providerEventCreated;
  }

  Map<String, dynamic> toJson() {
    final normalized = normalizedForSave();
    return {
      'version': agentCalendarEventDraftJsonVersion,
      'kind': agentCalendarEventDraftArtifactType,
      'title': normalized.title,
      'startTime': normalized.startTime,
      'endTime': normalized.endTime,
      if (normalized.timeZone.isNotEmpty) 'timeZone': normalized.timeZone,
      if (normalized.location.isNotEmpty) 'location': normalized.location,
      if (normalized.conferencingNote.isNotEmpty)
        'conferencingNote': normalized.conferencingNote,
      'attendees': normalized.attendees,
      if (normalized.description.isNotEmpty)
        'description': normalized.description,
      if (normalized.calendarTargetAlias != null)
        'calendarTargetAlias': normalized.calendarTargetAlias,
      if (normalized.sourceThreadId != null)
        'sourceThreadId': normalized.sourceThreadId,
      if (normalized.sourceEventId != null)
        'sourceEventId': normalized.sourceEventId,
      'status': normalized.status.jsonName,
    };
  }

  String toJsonString() {
    return const JsonEncoder.withIndent('  ').convert(toJson());
  }

  Map<String, dynamic> safeMetadata() {
    final normalized = normalizedForSave();
    return {
      'artifactType': agentCalendarEventDraftArtifactType,
      'format': 'json',
      'attendeeCount': normalized.attendeeCount,
      'draftStatus': normalized.status.jsonName,
      'contentCharCount': normalized.description.length,
      'hasCalendarTarget': normalized.hasCalendarTarget,
      'hasSourceContext': normalized.hasSourceContext,
      if (normalized.durationMinutes != null)
        'durationMinutes': normalized.durationMinutes,
    };
  }

  Map<String, dynamic> safeResultFields({
    required String fileId,
    required String fileName,
    required int sizeBytes,
  }) {
    final normalized = normalizedForSave();
    return {
      'file_id': fileId,
      'file_name': fileName,
      'kind': 'artifact',
      'mime_type': agentCalendarEventDraftMimeType,
      'artifact_type': agentCalendarEventDraftArtifactType,
      'attendee_count': normalized.attendeeCount,
      'draft_status': normalized.status.jsonName,
      'has_calendar_target': normalized.hasCalendarTarget,
      'has_source_context': normalized.hasSourceContext,
      if (normalized.durationMinutes != null)
        'duration_minutes': normalized.durationMinutes,
      'size_bytes': sizeBytes,
    };
  }

  static List<String> parseAttendees(Object? value) {
    if (value == null) return const [];
    if (value is String) return parseAttendeeText(value);
    if (value is Iterable) {
      return value
          .expand((item) => parseAttendeeText(item?.toString() ?? ''))
          .toList(growable: false);
    }
    return parseAttendeeText(value.toString());
  }

  static List<String> parseAttendeeText(String value) {
    if (value.trim().isEmpty) return const [];
    return value
        .split(RegExp(r'[,;]'))
        .map((part) => _normalizeEmailAddress(part))
        .where((part) => part.isNotEmpty)
        .toList(growable: false);
  }

  static String attendeeText(List<String> values) {
    return values.join(', ');
  }
}

enum AgentCalendarEventDraftValidationIssue {
  missingTitle,
  invalidTitle,
  missingStartTime,
  invalidStartTime,
  missingEndTime,
  invalidEndTime,
  invalidDateRange,
  invalidTimeZone,
  invalidAttendee,
  tooManyAttendees,
  invalidLocation,
  invalidConferencingNote,
  invalidDescription,
  invalidCalendarTarget,
  invalidSourceReference,
}

class AgentCalendarEventDraftValidation {
  const AgentCalendarEventDraftValidation(this.issues);

  final List<AgentCalendarEventDraftValidationIssue> issues;

  bool get isValid => issues.isEmpty;

  bool has(AgentCalendarEventDraftValidationIssue issue) {
    return issues.contains(issue);
  }
}

const _sentinel = Object();
const _maxTitleChars = 512;
const _maxDateTimeChars = 80;
const _maxTimeZoneChars = 80;
const _maxLocationChars = 512;
const _maxConferencingNoteChars = 1000;
const _maxDescriptionChars = 500000;
const _maxLocalHandleChars = 64;
const _maxAttendeeCount = 100;

List<String> _dedupeAttendees(List<String> values) {
  final seen = <String>{};
  final out = <String>[];
  for (final value in values) {
    final normalized = _normalizeEmailAddress(value);
    if (normalized.isEmpty) continue;
    final key = normalized.toLowerCase();
    if (seen.add(key)) out.add(normalized);
  }
  return out;
}

void _validateAttendees(
  List<String> values, {
  required List<AgentCalendarEventDraftValidationIssue> errors,
}) {
  for (final attendee in values) {
    if (!_isValidEmailAddress(attendee) ||
        _looksLikeSecret(attendee) ||
        !_isSafeText(attendee, maxChars: 254)) {
      errors.add(AgentCalendarEventDraftValidationIssue.invalidAttendee);
      return;
    }
  }
}

String _normalizeEmailAddress(String value) {
  return value
      .replaceAll(RegExp(r'[\r\n\t]+'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
}

bool _isValidEmailAddress(String value) {
  if (value.isEmpty || value.length > 254) return false;
  if (value.contains('..')) return false;
  if (RegExp(r'[\s\x00-\x1F\x7F]').hasMatch(value)) return false;
  final at = value.indexOf('@');
  if (at <= 0 || at != value.lastIndexOf('@') || at == value.length - 1) {
    return false;
  }
  final local = value.substring(0, at);
  final domain = value.substring(at + 1);
  if (local.length > 64 || domain.length > 253) return false;
  return RegExp(
    r"^[A-Z0-9.!#$%&'*+/=?^_`{|}~-]+@[A-Z0-9](?:[A-Z0-9-]{0,61}[A-Z0-9])?(?:\.[A-Z0-9](?:[A-Z0-9-]{0,61}[A-Z0-9])?)+$",
    caseSensitive: false,
  ).hasMatch(value);
}

final _draftLocations = (() {
  tz_data.initializeTimeZones();
  return tz.timeZoneDatabase.locations;
})();

DateTime? _parseDateTime(String value, String timeZone) {
  final trimmed = value.trim();
  if (!_isSafeText(value, maxChars: _maxDateTimeChars)) return null;
  // Dart accepts overflowing components. Check the wall components before
  // applying any offset, so a malformed date never changes the approved day.
  final match = RegExp(
    r'^(\d{4})-?(\d{2})-?(\d{2})(?:[Tt ](\d{2})(?::?(\d{2}))?(?::?(\d{2})(?:[.,](\d+))?)?)?(?: ?([zZ]|[+-]\d{2}(?::?\d{2})?))?$',
  ).firstMatch(trimmed);
  if (match == null) return null;
  int component(int index) => int.parse(match[index] ?? '0');
  final year = component(1);
  final month = component(2);
  final day = component(3);
  final hour = component(4);
  final minute = component(5);
  final second = component(6);
  if (month < 1 ||
      month > 12 ||
      day < 1 ||
      day > 31 ||
      hour > 23 ||
      minute > 59 ||
      second > 59) {
    return null;
  }
  final wall = DateTime.utc(year, month, day, hour, minute, second);
  if (wall.year != year || wall.month != month || wall.day != day) return null;
  final explicit = match[8];
  if (explicit != null) {
    if (explicit.length > 1) {
      final offset = explicit.substring(1).replaceAll(':', '');
      if (int.parse(offset.substring(0, 2)) > 23 ||
          (offset.length > 2 && int.parse(offset.substring(2)) > 59)) {
        return null;
      }
    }
    return DateTime.tryParse(trimmed)?.toUtc();
  }
  final fraction = (match[7] ?? '').padRight(6, '0').substring(0, 6);
  final preciseWall = wall.add(Duration(microseconds: int.parse(fraction)));
  final zone = timeZone.trim();
  // Missing context remains a separate validation issue for editing drafts.
  if (zone.isEmpty || zone == 'Z' || zone == 'UTC') return preciseWall;
  final fixed = RegExp(r'^([+-])(0\d|1[0-4]):([0-5]\d)$').firstMatch(zone);
  if (fixed != null) {
    final minutes = int.parse(fixed[2]!) * 60 + int.parse(fixed[3]!);
    return preciseWall.subtract(
      Duration(minutes: fixed[1] == '-' ? -minutes : minutes),
    );
  }
  final location = _draftLocations[zone];
  if (location == null) return null;
  final matches = <DateTime>{};
  for (final offset in location.zones.map((zone) => zone.offset).toSet()) {
    final instant = preciseWall.subtract(offset);
    final local = tz.TZDateTime.from(instant, location);
    if (local.year == year &&
        local.month == month &&
        local.day == day &&
        local.hour == hour &&
        local.minute == minute &&
        local.second == second &&
        local.millisecond == preciseWall.millisecond &&
        local.microsecond == preciseWall.microsecond) {
      matches.add(instant);
    }
  }
  // As in the provider serializer, gaps and overlaps require explicit offsets.
  return matches.length == 1 ? matches.single : null;
}

bool _hasValidTimeZoneContext({
  required String startTime,
  required String endTime,
  required String timeZone,
}) {
  final hasAnyTime =
      startTime.trim().isNotEmpty ||
      endTime.trim().isNotEmpty ||
      timeZone.trim().isNotEmpty;
  if (!hasAnyTime) return true;
  final safeTimeZone = _safeTimeZone(timeZone);
  if (timeZone.trim().isNotEmpty && safeTimeZone == null) return false;
  if (_hasExplicitDateTimeZone(startTime) &&
      _hasExplicitDateTimeZone(endTime)) {
    return true;
  }
  return safeTimeZone != null;
}

bool _hasExplicitDateTimeZone(String value) {
  final trimmed = value.trim();
  if (trimmed.isEmpty) return false;
  return RegExp(
    r'(?:Z|[+-]\d{2}:\d{2})$',
    caseSensitive: false,
  ).hasMatch(trimmed);
}

String? _safeTimeZone(Object? raw) {
  final value = raw?.toString().trim();
  if (value == null || value.isEmpty) return null;
  if (!_isSafeText(value, maxChars: _maxTimeZoneChars)) return null;
  if (value.contains(' ') || value.contains('\\')) return null;
  if (value == 'UTC' || value == 'Z') return value;
  if (RegExp(r'^[+-](?:0\d|1[0-4]):[0-5]\d$').hasMatch(value)) {
    return value;
  }
  if (RegExp(
    r'^[A-Za-z][A-Za-z0-9_+-]*(/[A-Za-z0-9_+-]+){1,3}$',
  ).hasMatch(value)) {
    return value;
  }
  return null;
}

String? _safeCalendarAlias(Object? raw) {
  final value = raw?.toString().trim().toLowerCase();
  if (value == null || value.isEmpty) return null;
  return RegExp(r'^cal_[a-f0-9]{16}$').hasMatch(value) ? value : null;
}

String? _safeLocalHandle(Object? raw) {
  final value = raw?.toString().trim();
  if (value == null || value.isEmpty) return null;
  if (value.length > _maxLocalHandleChars) return null;
  if (!RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(value)) return null;
  if (_looksLikeProviderGmailId(value) || _looksLikeSecret(value)) return null;
  return value;
}

bool _looksLikeProviderGmailId(String value) {
  final lower = value.toLowerCase();
  if (lower.startsWith('gmail_') || lower.startsWith('msg_')) return true;
  if (RegExp(r'^[0-9a-f]{16,32}$', caseSensitive: false).hasMatch(value)) {
    return true;
  }
  return false;
}

String _rawText(Object? raw) {
  final value = raw?.toString() ?? '';
  // Keep invalid input intact so load-normalize-validate cannot approve a
  // shortened artifact. Existing callers report the validation issues.
  return value;
}

String _stripUnsafeControls(String value) {
  return value.replaceAll(RegExp(r'[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]'), '');
}

String? _rawOptionalText(Object? raw) {
  final value = raw?.toString().trim();
  return value == null || value.isEmpty ? null : value;
}

bool _isSafeText(
  String value, {
  required int maxChars,
  bool allowNewlines = false,
}) {
  if (value.length > maxChars) return false;
  final pattern = allowNewlines
      ? RegExp(r'[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]')
      : RegExp(r'[\x00-\x1F\x7F]');
  return !pattern.hasMatch(value) && !_looksLikeSecret(value);
}

bool _looksLikeSecret(String value) {
  final lower = value.toLowerCase();
  if (RegExp(
        r'\bauthorization\s*:\s*bearer\s+\S+|\bbearer[ \t]+(?:[A-Za-z0-9._~+/-]*[0-9_~+/-][A-Za-z0-9._~+/-]*=*|[A-Za-z0-9]+\.[A-Za-z0-9._~+/-]+)',
        caseSensitive: false,
      ).hasMatch(value) ||
      lower.contains('token=') ||
      lower.contains('api_key') ||
      lower.contains('apikey') ||
      lower.contains('secret=')) {
    return true;
  }
  return RegExp(r'\b(sk|ya29)\-[A-Za-z0-9_-]{16,}\b').hasMatch(value) ||
      RegExp(r'^[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]{20,}').hasMatch(value);
}

String _normalizeDraftText(
  String value,
  int maxChars, {
  bool trimRight = false,
}) {
  if (value.length > maxChars) return value;
  final cleaned = _stripUnsafeControls(value);
  return trimRight ? cleaned.trimRight() : cleaned.trim();
}
