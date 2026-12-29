// SPDX-License-Identifier: MIT
import 'dart:convert';

const agentAgendaSummaryArtifactType = 'agenda_summary';
const agentAgendaSummaryJsonVersion = 1;
const agentAgendaSummaryMimeType =
    'application/vnd.unboundchat.agenda-summary+json';

enum AgentAgendaSummaryStatus {
  review,
  accepted,
  archived;

  String get jsonName {
    return switch (this) {
      AgentAgendaSummaryStatus.review => 'review',
      AgentAgendaSummaryStatus.accepted => 'accepted',
      AgentAgendaSummaryStatus.archived => 'archived',
    };
  }

  static AgentAgendaSummaryStatus fromJson(Object? value) {
    final raw = value?.toString().trim();
    for (final status in AgentAgendaSummaryStatus.values) {
      if (status.name == raw || status.jsonName == raw) return status;
    }
    return AgentAgendaSummaryStatus.review;
  }
}

class AgentAgendaSummaryItem {
  const AgentAgendaSummaryItem({
    required this.title,
    this.summary,
    this.startTime,
    this.endTime,
    this.location,
    this.attendeeCount,
    this.sourceEventId,
    this.sourceThreadId,
  });

  factory AgentAgendaSummaryItem.fromJson(Object? value) {
    if (value is String) return AgentAgendaSummaryItem(title: _safeText(value));
    if (value is! Map) return const AgentAgendaSummaryItem(title: '');
    return AgentAgendaSummaryItem(
      title: _safeText(value['title'] ?? value['summary']),
      summary: _safeOptionalText(
        value['summary'] ?? value['notes'],
        maxChars: _maxSummaryChars,
        allowNewlines: true,
      ),
      startTime: _safeDateTimeText(value['startTime'] ?? value['start_time']),
      endTime: _safeDateTimeText(value['endTime'] ?? value['end_time']),
      location: _safeOptionalText(value['location'], maxChars: _maxHintChars),
      attendeeCount: _safeCount(
        value['attendeeCount'] ?? value['attendee_count'],
      ),
      sourceEventId: _safeLocalHandle(
        value['sourceEventId'] ?? value['source_event_id'],
      ),
      sourceThreadId: _safeLocalHandle(
        value['sourceThreadId'] ?? value['source_thread_id'],
      ),
    );
  }

  factory AgentAgendaSummaryItem.fromArguments(Object? value) {
    if (value is String) return AgentAgendaSummaryItem(title: value);
    if (value is! Map) return const AgentAgendaSummaryItem(title: '');
    return AgentAgendaSummaryItem(
      title: _rawText(value['title'] ?? value['summary'] ?? value['text']),
      summary: _rawOptionalText(value['summary'] ?? value['notes']),
      startTime: _rawOptionalText(value['start_time'] ?? value['startTime']),
      endTime: _rawOptionalText(value['end_time'] ?? value['endTime']),
      location: _rawOptionalText(value['location']),
      attendeeCount: _rawCount(
        value['attendee_count'] ?? value['attendeeCount'],
      ),
      sourceEventId: _rawOptionalText(
        value['source_event_id'] ?? value['sourceEventId'],
      ),
      sourceThreadId: _rawOptionalText(
        value['source_thread_id'] ?? value['sourceThreadId'],
      ),
    );
  }

  final String title;
  final String? summary;
  final String? startTime;
  final String? endTime;
  final String? location;
  final int? attendeeCount;
  final String? sourceEventId;
  final String? sourceThreadId;

  bool get hasSourceContext => sourceEventId != null || sourceThreadId != null;

  AgentAgendaSummaryItem normalizedForSave() {
    return AgentAgendaSummaryItem(
      title: _safeText(title),
      summary: _safeOptionalText(
        summary,
        maxChars: _maxSummaryChars,
        allowNewlines: true,
      ),
      startTime: _safeDateTimeText(startTime),
      endTime: _safeDateTimeText(endTime),
      location: _safeOptionalText(location, maxChars: _maxHintChars),
      attendeeCount: _safeCount(attendeeCount),
      sourceEventId: _safeLocalHandle(sourceEventId),
      sourceThreadId: _safeLocalHandle(sourceThreadId),
    );
  }

  List<AgentAgendaSummaryValidationIssue> validate() {
    final issues = <AgentAgendaSummaryValidationIssue>[];
    final normalized = normalizedForSave();
    if (normalized.title.isEmpty ||
        !_isSafeText(title, maxChars: _maxTitleChars)) {
      issues.add(AgentAgendaSummaryValidationIssue.invalidItem);
    }
    if (summary != null &&
        !_isSafeText(
          summary!,
          maxChars: _maxSummaryChars,
          allowNewlines: true,
        )) {
      issues.add(AgentAgendaSummaryValidationIssue.invalidItem);
    }
    if (location != null && !_isSafeText(location!, maxChars: _maxHintChars)) {
      issues.add(AgentAgendaSummaryValidationIssue.invalidItem);
    }
    final count = attendeeCount;
    if (count != null && (count < 0 || count > _maxAttendeeCount)) {
      issues.add(AgentAgendaSummaryValidationIssue.invalidItem);
    }
    if ((sourceEventId != null && _safeLocalHandle(sourceEventId) == null) ||
        (sourceThreadId != null && _safeLocalHandle(sourceThreadId) == null)) {
      issues.add(AgentAgendaSummaryValidationIssue.invalidSource);
    }
    return issues;
  }

  Map<String, dynamic> toJson() {
    final normalized = normalizedForSave();
    return {
      'title': normalized.title,
      if (normalized.summary != null) 'summary': normalized.summary,
      if (normalized.startTime != null) 'startTime': normalized.startTime,
      if (normalized.endTime != null) 'endTime': normalized.endTime,
      if (normalized.location != null) 'location': normalized.location,
      if (normalized.attendeeCount != null)
        'attendeeCount': normalized.attendeeCount,
      if (normalized.sourceEventId != null)
        'sourceEventId': normalized.sourceEventId,
      if (normalized.sourceThreadId != null)
        'sourceThreadId': normalized.sourceThreadId,
    };
  }
}

class AgentAgendaSummary {
  const AgentAgendaSummary({
    this.title = '',
    this.overview = '',
    this.rangeStart,
    this.rangeEnd,
    this.events = const [],
    this.decisions = const [],
    this.followUps = const [],
    this.sourceEventIds = const [],
    this.sourceThreadIds = const [],
    this.status = AgentAgendaSummaryStatus.review,
  });

  factory AgentAgendaSummary.fromJson(Object? value) {
    if (value is String) return AgentAgendaSummary.fromJson(jsonDecode(value));
    if (value is! Map) {
      throw const FormatException('Agenda summary JSON must be an object.');
    }
    final version = (value['version'] as num?)?.toInt() ?? 0;
    if (version != agentAgendaSummaryJsonVersion) {
      throw const FormatException('Unsupported agenda summary JSON version.');
    }
    return AgentAgendaSummary(
      title: _safeText(value['title']),
      overview: _safeText(value['overview'], maxChars: _maxOverviewChars),
      rangeStart: _safeDateTimeText(
        value['rangeStart'] ?? value['range_start'],
      ),
      rangeEnd: _safeDateTimeText(value['rangeEnd'] ?? value['range_end']),
      events: _itemsFromJson(value['events'] ?? value['agenda_items']),
      decisions: _itemsFromJson(value['decisions']),
      followUps: _itemsFromJson(value['followUps'] ?? value['follow_ups']),
      sourceEventIds: _handlesFromJson(
        value['sourceEventIds'] ?? value['source_event_ids'],
      ),
      sourceThreadIds: _handlesFromJson(
        value['sourceThreadIds'] ?? value['source_thread_ids'],
      ),
      status: AgentAgendaSummaryStatus.fromJson(value['status']),
    );
  }

  factory AgentAgendaSummary.fromArguments(Map<String, dynamic> arguments) {
    return AgentAgendaSummary(
      title: _rawText(arguments['title']),
      overview: _rawText(arguments['overview'] ?? arguments['summary']),
      rangeStart: _rawOptionalText(
        arguments['range_start'] ?? arguments['rangeStart'],
      ),
      rangeEnd: _rawOptionalText(
        arguments['range_end'] ?? arguments['rangeEnd'],
      ),
      events: _itemsFromArguments(
        arguments['events'] ?? arguments['agenda_items'],
      ),
      decisions: _itemsFromArguments(arguments['decisions']),
      followUps: _itemsFromArguments(
        arguments['follow_ups'] ?? arguments['followUps'],
      ),
      sourceEventIds: _handlesFromArguments(
        arguments['source_event_ids'] ?? arguments['sourceEventIds'],
      ),
      sourceThreadIds: _handlesFromArguments(
        arguments['source_thread_ids'] ?? arguments['sourceThreadIds'],
      ),
      status: AgentAgendaSummaryStatus.fromJson(arguments['status']),
    );
  }

  final String title;
  final String overview;
  final String? rangeStart;
  final String? rangeEnd;
  final List<AgentAgendaSummaryItem> events;
  final List<AgentAgendaSummaryItem> decisions;
  final List<AgentAgendaSummaryItem> followUps;
  final List<String> sourceEventIds;
  final List<String> sourceThreadIds;
  final AgentAgendaSummaryStatus status;

  int get eventCount => events.length;
  int get decisionCount => decisions.length;
  int get followUpCount => followUps.length;
  int get agendaItemCount => eventCount + decisionCount + followUpCount;
  int get sourceCount => sourceEventIds.length + sourceThreadIds.length;
  bool get hasSourceContext =>
      sourceCount > 0 ||
      events.any((item) => item.hasSourceContext) ||
      decisions.any((item) => item.hasSourceContext) ||
      followUps.any((item) => item.hasSourceContext);

  AgentAgendaSummary normalizedForSave() {
    return AgentAgendaSummary(
      title: _safeText(title),
      overview: _safeText(overview, maxChars: _maxOverviewChars),
      rangeStart: _safeDateTimeText(rangeStart),
      rangeEnd: _safeDateTimeText(rangeEnd),
      events: List.unmodifiable(_normalizeItems(events)),
      decisions: List.unmodifiable(_normalizeItems(decisions)),
      followUps: List.unmodifiable(_normalizeItems(followUps)),
      sourceEventIds: List.unmodifiable(_dedupeHandles(sourceEventIds)),
      sourceThreadIds: List.unmodifiable(_dedupeHandles(sourceThreadIds)),
      status: status,
    );
  }

  AgentAgendaSummaryValidation validate() {
    final errors = <AgentAgendaSummaryValidationIssue>[];
    if (!_isSafeText(title, maxChars: _maxTitleChars)) {
      errors.add(AgentAgendaSummaryValidationIssue.invalidItem);
    }
    if (!_isSafeText(
      overview,
      maxChars: _maxOverviewChars,
      allowNewlines: true,
    )) {
      errors.add(AgentAgendaSummaryValidationIssue.invalidItem);
    }
    if (agendaItemCount == 0 && overview.trim().isEmpty) {
      errors.add(AgentAgendaSummaryValidationIssue.emptySummary);
    }
    if (agendaItemCount > _maxTotalItems ||
        events.length > _maxItemsPerSection ||
        decisions.length > _maxItemsPerSection ||
        followUps.length > _maxItemsPerSection) {
      errors.add(AgentAgendaSummaryValidationIssue.tooManyItems);
    }
    for (final handle in [...sourceEventIds, ...sourceThreadIds]) {
      if (_safeLocalHandle(handle) == null) {
        errors.add(AgentAgendaSummaryValidationIssue.invalidSource);
        break;
      }
    }
    for (final item in [...events, ...decisions, ...followUps]) {
      errors.addAll(item.validate());
    }
    return AgentAgendaSummaryValidation(List.unmodifiable(errors));
  }

  Map<String, dynamic> toJson() {
    final normalized = normalizedForSave();
    return {
      'version': agentAgendaSummaryJsonVersion,
      'kind': agentAgendaSummaryArtifactType,
      if (normalized.title.isNotEmpty) 'title': normalized.title,
      if (normalized.overview.isNotEmpty) 'overview': normalized.overview,
      if (normalized.rangeStart != null) 'rangeStart': normalized.rangeStart,
      if (normalized.rangeEnd != null) 'rangeEnd': normalized.rangeEnd,
      'events': normalized.events.map((item) => item.toJson()).toList(),
      'decisions': normalized.decisions.map((item) => item.toJson()).toList(),
      'followUps': normalized.followUps.map((item) => item.toJson()).toList(),
      if (normalized.sourceEventIds.isNotEmpty)
        'sourceEventIds': normalized.sourceEventIds,
      if (normalized.sourceThreadIds.isNotEmpty)
        'sourceThreadIds': normalized.sourceThreadIds,
      'status': normalized.status.jsonName,
    };
  }

  String toJsonString() {
    return const JsonEncoder.withIndent('  ').convert(toJson());
  }

  Map<String, dynamic> safeMetadata() {
    final normalized = normalizedForSave();
    return {
      'artifactType': agentAgendaSummaryArtifactType,
      'format': 'json',
      'eventCount': normalized.eventCount,
      'decisionCount': normalized.decisionCount,
      'followUpCount': normalized.followUpCount,
      'agendaItemCount': normalized.agendaItemCount,
      'sourceCount': normalized.sourceCount,
      'hasSourceContext': normalized.hasSourceContext,
      'status': normalized.status.jsonName,
      'contentCharCount': normalized.overview.length,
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
      'mime_type': agentAgendaSummaryMimeType,
      'artifact_type': agentAgendaSummaryArtifactType,
      'event_count': normalized.eventCount,
      'decision_count': normalized.decisionCount,
      'follow_up_count': normalized.followUpCount,
      'agenda_item_count': normalized.agendaItemCount,
      'source_count': normalized.sourceCount,
      'has_source_context': normalized.hasSourceContext,
      'size_bytes': sizeBytes,
    };
  }
}

enum AgentAgendaSummaryValidationIssue {
  emptySummary,
  tooManyItems,
  invalidItem,
  invalidSource,
}

class AgentAgendaSummaryValidation {
  const AgentAgendaSummaryValidation(this.issues);

  final List<AgentAgendaSummaryValidationIssue> issues;

  bool get isValid => issues.isEmpty;

  bool has(AgentAgendaSummaryValidationIssue issue) => issues.contains(issue);
}

const _maxItemsPerSection = 40;
const _maxTotalItems = 100;
const _maxTitleChars = 240;
const _maxOverviewChars = 6000;
const _maxSummaryChars = 2000;
const _maxHintChars = 240;
const _maxDateTimeChars = 80;
const _maxAttendeeCount = 1000;

List<AgentAgendaSummaryItem> _itemsFromJson(Object? value) {
  if (value is! Iterable) return const [];
  return value
      .take(_maxItemsPerSection)
      .map(AgentAgendaSummaryItem.fromJson)
      .toList(growable: false);
}

List<AgentAgendaSummaryItem> _itemsFromArguments(Object? value) {
  if (value is! Iterable) return const [];
  return value
      .take(_maxItemsPerSection + 1)
      .map(AgentAgendaSummaryItem.fromArguments)
      .toList(growable: false);
}

List<AgentAgendaSummaryItem> _normalizeItems(
  List<AgentAgendaSummaryItem> items,
) {
  return items
      .take(_maxItemsPerSection)
      .map((item) => item.normalizedForSave())
      .where((item) => item.title.isNotEmpty)
      .toList(growable: false);
}

List<String> _handlesFromJson(Object? value) {
  if (value is String) {
    return _safeLocalHandle(value) == null ? const [] : [value];
  }
  if (value is! Iterable) return const [];
  return _dedupeHandles(value.map((item) => item?.toString() ?? ''));
}

List<String> _handlesFromArguments(Object? value) {
  if (value is String) return [value];
  if (value is! Iterable) return const [];
  return value.map((item) => item?.toString() ?? '').toList(growable: false);
}

List<String> _dedupeHandles(Iterable<String> values) {
  final seen = <String>{};
  final out = <String>[];
  for (final value in values) {
    final safe = _safeLocalHandle(value);
    if (safe == null) continue;
    if (seen.add(safe)) out.add(safe);
    if (out.length >= _maxTotalItems) break;
  }
  return out;
}

String _safeText(Object? raw, {int maxChars = _maxTitleChars}) {
  final value = _stripUnsafeControls(raw?.toString() ?? '').trim();
  if (value.isEmpty || _looksLikeSecret(value)) return '';
  return value.length <= maxChars
      ? value
      : value.substring(0, maxChars).trimRight();
}

String? _safeOptionalText(
  Object? raw, {
  required int maxChars,
  bool allowNewlines = false,
}) {
  final value = raw?.toString();
  if (value == null) return null;
  final cleaned = _stripUnsafeControls(value).trim();
  if (cleaned.isEmpty || _looksLikeSecret(cleaned)) return null;
  final bounded = cleaned.length <= maxChars
      ? cleaned
      : cleaned.substring(0, maxChars).trimRight();
  return allowNewlines ? bounded : bounded.replaceAll(RegExp(r'\s+'), ' ');
}

String? _safeDateTimeText(Object? raw) {
  final value = _safeOptionalText(raw, maxChars: _maxDateTimeChars);
  if (value == null) return null;
  return DateTime.tryParse(value) == null ? null : value;
}

int? _safeCount(Object? raw) {
  final value = raw is num ? raw.toInt() : int.tryParse(raw?.toString() ?? '');
  if (value == null || value < 0 || value > _maxAttendeeCount) return null;
  return value;
}

String _rawText(Object? raw) => raw?.toString() ?? '';

String? _rawOptionalText(Object? raw) {
  final value = raw?.toString().trim();
  return value == null || value.isEmpty ? null : value;
}

int? _rawCount(Object? raw) {
  return raw is num ? raw.toInt() : int.tryParse(raw?.toString() ?? '');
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

String _stripUnsafeControls(String value) {
  return value.replaceAll(RegExp(r'[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]'), '');
}

String? _safeLocalHandle(Object? raw) {
  final value = raw?.toString().trim();
  if (value == null || value.isEmpty || value.length > 64) return null;
  if (!RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(value)) return null;
  if (_looksLikeProviderId(value) || _looksLikeSecret(value)) return null;
  return value;
}

bool _looksLikeProviderId(String value) {
  final lower = value.toLowerCase();
  if (lower.startsWith('gmail_') ||
      lower.startsWith('msg_') ||
      lower.startsWith('evt_')) {
    return true;
  }
  return RegExp(r'^[0-9a-f]{16,32}$', caseSensitive: false).hasMatch(value);
}

bool _looksLikeSecret(String value) {
  final lower = value.toLowerCase();
  if (lower.contains('bearer') ||
      lower.contains('token=') ||
      lower.contains('api_key') ||
      lower.contains('apikey') ||
      lower.contains('secret=')) {
    return true;
  }
  return RegExp(r'\b(sk|ya29)\-[A-Za-z0-9_-]{16,}\b').hasMatch(value) ||
      RegExp(r'^[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]{20,}').hasMatch(value);
}
