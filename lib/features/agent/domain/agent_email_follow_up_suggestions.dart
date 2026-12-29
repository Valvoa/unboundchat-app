// SPDX-License-Identifier: MIT
import 'dart:convert';

const agentEmailFollowUpSuggestionsArtifactType = 'email_follow_up_suggestions';
const agentEmailFollowUpSuggestionsJsonVersion = 1;
const agentEmailFollowUpSuggestionsMimeType =
    'application/vnd.unboundchat.email-followups+json';

enum AgentEmailFollowUpSuggestionsStatus {
  review,
  accepted,
  archived;

  String get jsonName {
    return switch (this) {
      AgentEmailFollowUpSuggestionsStatus.review => 'review',
      AgentEmailFollowUpSuggestionsStatus.accepted => 'accepted',
      AgentEmailFollowUpSuggestionsStatus.archived => 'archived',
    };
  }

  static AgentEmailFollowUpSuggestionsStatus fromJson(Object? value) {
    final raw = value?.toString().trim();
    for (final status in AgentEmailFollowUpSuggestionsStatus.values) {
      if (status.name == raw || status.jsonName == raw) return status;
    }
    return AgentEmailFollowUpSuggestionsStatus.review;
  }
}

class AgentEmailFollowUpItem {
  const AgentEmailFollowUpItem({
    required this.title,
    this.details,
    this.ownerHint,
    this.dueHint,
    this.confidence,
  });

  factory AgentEmailFollowUpItem.fromJson(Object? value) {
    if (value is String) {
      return AgentEmailFollowUpItem(title: _safeSuggestionText(value));
    }
    if (value is! Map) {
      return const AgentEmailFollowUpItem(title: '');
    }
    return AgentEmailFollowUpItem(
      title: _safeSuggestionText(value['title'] ?? value['summary']),
      details: _safeOptionalSuggestionText(
        value['details'] ?? value['description'],
        maxChars: _maxDetailsChars,
        allowNewlines: true,
      ),
      ownerHint: _safeOptionalSuggestionText(
        value['ownerHint'] ?? value['owner_hint'],
        maxChars: _maxHintChars,
      ),
      dueHint: _safeOptionalSuggestionText(
        value['dueHint'] ?? value['due_hint'],
        maxChars: _maxHintChars,
      ),
      confidence: _safeConfidence(value['confidence']),
    );
  }

  factory AgentEmailFollowUpItem.fromArguments(Object? value) {
    if (value is String) {
      return AgentEmailFollowUpItem(title: value);
    }
    if (value is! Map) {
      return const AgentEmailFollowUpItem(title: '');
    }
    return AgentEmailFollowUpItem(
      title: _rawText(value['title'] ?? value['summary'] ?? value['text']),
      details: _rawOptionalText(
        value['details'] ?? value['description'] ?? value['rationale'],
      ),
      ownerHint: _rawOptionalText(value['owner_hint'] ?? value['ownerHint']),
      dueHint: _rawOptionalText(value['due_hint'] ?? value['dueHint']),
      confidence: _rawConfidence(value['confidence']),
    );
  }

  final String title;
  final String? details;
  final String? ownerHint;
  final String? dueHint;
  final double? confidence;

  AgentEmailFollowUpItem normalizedForSave() {
    return AgentEmailFollowUpItem(
      title: _safeSuggestionText(title),
      details: _safeOptionalSuggestionText(
        details,
        maxChars: _maxDetailsChars,
        allowNewlines: true,
      ),
      ownerHint: _safeOptionalSuggestionText(
        ownerHint,
        maxChars: _maxHintChars,
      ),
      dueHint: _safeOptionalSuggestionText(dueHint, maxChars: _maxHintChars),
      confidence: _safeConfidence(confidence),
    );
  }

  List<AgentEmailFollowUpSuggestionsValidationIssue> validate() {
    final issues = <AgentEmailFollowUpSuggestionsValidationIssue>[];
    final normalized = normalizedForSave();
    if (normalized.title.isEmpty ||
        !_isSafeText(title, maxChars: _maxTitleChars)) {
      issues.add(AgentEmailFollowUpSuggestionsValidationIssue.invalidItem);
    }
    if (details != null &&
        !_isSafeText(
          details!,
          maxChars: _maxDetailsChars,
          allowNewlines: true,
        )) {
      issues.add(AgentEmailFollowUpSuggestionsValidationIssue.invalidItem);
    }
    if (ownerHint != null &&
        !_isSafeText(ownerHint!, maxChars: _maxHintChars)) {
      issues.add(AgentEmailFollowUpSuggestionsValidationIssue.invalidItem);
    }
    if (dueHint != null && !_isSafeText(dueHint!, maxChars: _maxHintChars)) {
      issues.add(AgentEmailFollowUpSuggestionsValidationIssue.invalidItem);
    }
    final value = confidence;
    if (value != null && (value < 0 || value > 1)) {
      issues.add(AgentEmailFollowUpSuggestionsValidationIssue.invalidItem);
    }
    return issues;
  }

  Map<String, dynamic> toJson() {
    final normalized = normalizedForSave();
    return {
      'title': normalized.title,
      if (normalized.details != null) 'details': normalized.details,
      if (normalized.ownerHint != null) 'ownerHint': normalized.ownerHint,
      if (normalized.dueHint != null) 'dueHint': normalized.dueHint,
      if (normalized.confidence != null) 'confidence': normalized.confidence,
    };
  }
}

class AgentEmailFollowUpSuggestions {
  const AgentEmailFollowUpSuggestions({
    this.sourceThreadId,
    this.sourceAccountAlias,
    this.sourceMessageCount,
    this.tasks = const [],
    this.decisions = const [],
    this.agendaItems = const [],
    this.replyDraftIdeas = const [],
    this.status = AgentEmailFollowUpSuggestionsStatus.review,
  });

  factory AgentEmailFollowUpSuggestions.fromJson(Object? value) {
    if (value is String) {
      return AgentEmailFollowUpSuggestions.fromJson(jsonDecode(value));
    }
    if (value is! Map) {
      throw const FormatException('Email follow-up JSON must be an object.');
    }
    final version = (value['version'] as num?)?.toInt() ?? 0;
    if (version != agentEmailFollowUpSuggestionsJsonVersion) {
      throw const FormatException('Unsupported email follow-up JSON version.');
    }
    return AgentEmailFollowUpSuggestions(
      sourceThreadId: _safeLocalThreadHandle(
        value['sourceThreadId'] ?? value['source_thread_id'],
      ),
      sourceAccountAlias: _safeOptionalSuggestionText(
        value['sourceAccountAlias'] ?? value['source_account_alias'],
        maxChars: _maxAliasChars,
      ),
      sourceMessageCount: _safeMessageCount(
        value['sourceMessageCount'] ?? value['source_message_count'],
      ),
      tasks: _itemsFromJson(value['tasks']),
      decisions: _itemsFromJson(value['decisions']),
      agendaItems: _itemsFromJson(
        value['agendaItems'] ?? value['agenda_items'],
      ),
      replyDraftIdeas: _itemsFromJson(
        value['replyDraftIdeas'] ?? value['reply_draft_ideas'],
      ),
      status: AgentEmailFollowUpSuggestionsStatus.fromJson(value['status']),
    );
  }

  factory AgentEmailFollowUpSuggestions.fromArguments(
    Map<String, dynamic> arguments,
  ) {
    return AgentEmailFollowUpSuggestions(
      sourceThreadId: _rawOptionalText(
        arguments['source_thread_id'] ?? arguments['thread_id'],
      ),
      sourceAccountAlias: _rawOptionalText(
        arguments['source_account_alias'] ?? arguments['account_alias'],
      ),
      sourceMessageCount: _rawMessageCount(arguments['source_message_count']),
      tasks: _itemsFromArguments(arguments['tasks']),
      decisions: _itemsFromArguments(arguments['decisions']),
      agendaItems: _itemsFromArguments(arguments['agenda_items']),
      replyDraftIdeas: _itemsFromArguments(arguments['reply_draft_ideas']),
      status: AgentEmailFollowUpSuggestionsStatus.fromJson(arguments['status']),
    );
  }

  final String? sourceThreadId;
  final String? sourceAccountAlias;
  final int? sourceMessageCount;
  final List<AgentEmailFollowUpItem> tasks;
  final List<AgentEmailFollowUpItem> decisions;
  final List<AgentEmailFollowUpItem> agendaItems;
  final List<AgentEmailFollowUpItem> replyDraftIdeas;
  final AgentEmailFollowUpSuggestionsStatus status;

  int get taskCount => tasks.length;
  int get decisionCount => decisions.length;
  int get agendaItemCount => agendaItems.length;
  int get replyDraftIdeaCount => replyDraftIdeas.length;
  int get suggestionCount =>
      taskCount + decisionCount + agendaItemCount + replyDraftIdeaCount;

  AgentEmailFollowUpSuggestions normalizedForSave() {
    return AgentEmailFollowUpSuggestions(
      sourceThreadId: _safeLocalThreadHandle(sourceThreadId),
      sourceAccountAlias: _safeOptionalSuggestionText(
        sourceAccountAlias,
        maxChars: _maxAliasChars,
      ),
      sourceMessageCount: _safeMessageCount(sourceMessageCount),
      tasks: List.unmodifiable(_normalizeItems(tasks)),
      decisions: List.unmodifiable(_normalizeItems(decisions)),
      agendaItems: List.unmodifiable(_normalizeItems(agendaItems)),
      replyDraftIdeas: List.unmodifiable(_normalizeItems(replyDraftIdeas)),
      status: status,
    );
  }

  AgentEmailFollowUpSuggestionsValidation validate() {
    final errors = <AgentEmailFollowUpSuggestionsValidationIssue>[];
    if (suggestionCount == 0) {
      errors.add(AgentEmailFollowUpSuggestionsValidationIssue.emptySuggestions);
    }
    if (suggestionCount > _maxTotalSuggestions ||
        tasks.length > _maxItemsPerSection ||
        decisions.length > _maxItemsPerSection ||
        agendaItems.length > _maxItemsPerSection ||
        replyDraftIdeas.length > _maxItemsPerSection) {
      errors.add(AgentEmailFollowUpSuggestionsValidationIssue.tooManyItems);
    }
    if (sourceThreadId != null &&
        _safeLocalThreadHandle(sourceThreadId) == null) {
      errors.add(AgentEmailFollowUpSuggestionsValidationIssue.invalidSource);
    }
    final count = sourceMessageCount;
    if (count != null && (count < 0 || count > _maxSourceMessageCount)) {
      errors.add(AgentEmailFollowUpSuggestionsValidationIssue.invalidSource);
    }
    _validateItems(tasks, errors);
    _validateItems(decisions, errors);
    _validateItems(agendaItems, errors);
    _validateItems(replyDraftIdeas, errors);
    return AgentEmailFollowUpSuggestionsValidation(List.unmodifiable(errors));
  }

  Map<String, dynamic> toJson() {
    final normalized = normalizedForSave();
    return {
      'version': agentEmailFollowUpSuggestionsJsonVersion,
      'kind': agentEmailFollowUpSuggestionsArtifactType,
      if (normalized.sourceThreadId != null)
        'sourceThreadId': normalized.sourceThreadId,
      if (normalized.sourceAccountAlias != null)
        'sourceAccountAlias': normalized.sourceAccountAlias,
      if (normalized.sourceMessageCount != null)
        'sourceMessageCount': normalized.sourceMessageCount,
      'tasks': normalized.tasks.map((item) => item.toJson()).toList(),
      'decisions': normalized.decisions.map((item) => item.toJson()).toList(),
      'agendaItems': normalized.agendaItems
          .map((item) => item.toJson())
          .toList(),
      'replyDraftIdeas': normalized.replyDraftIdeas
          .map((item) => item.toJson())
          .toList(),
      'status': normalized.status.jsonName,
    };
  }

  String toJsonString() {
    return const JsonEncoder.withIndent('  ').convert(toJson());
  }

  Map<String, dynamic> safeMetadata() {
    final normalized = normalizedForSave();
    return {
      'artifactType': agentEmailFollowUpSuggestionsArtifactType,
      'format': 'json',
      'suggestionCount': normalized.suggestionCount,
      'taskCount': normalized.taskCount,
      'decisionCount': normalized.decisionCount,
      'agendaItemCount': normalized.agendaItemCount,
      'replyDraftIdeaCount': normalized.replyDraftIdeaCount,
      'status': normalized.status.jsonName,
      'hasSourceThread': normalized.sourceThreadId != null,
      if (normalized.sourceMessageCount != null)
        'sourceMessageCount': normalized.sourceMessageCount,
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
      'mime_type': agentEmailFollowUpSuggestionsMimeType,
      'artifact_type': agentEmailFollowUpSuggestionsArtifactType,
      'suggestion_count': normalized.suggestionCount,
      'task_count': normalized.taskCount,
      'decision_count': normalized.decisionCount,
      'agenda_item_count': normalized.agendaItemCount,
      'reply_draft_idea_count': normalized.replyDraftIdeaCount,
      'size_bytes': sizeBytes,
    };
  }
}

enum AgentEmailFollowUpSuggestionsValidationIssue {
  emptySuggestions,
  tooManyItems,
  invalidItem,
  invalidSource,
}

class AgentEmailFollowUpSuggestionsValidation {
  const AgentEmailFollowUpSuggestionsValidation(this.issues);

  final List<AgentEmailFollowUpSuggestionsValidationIssue> issues;

  bool get isValid => issues.isEmpty;

  bool has(AgentEmailFollowUpSuggestionsValidationIssue issue) {
    return issues.contains(issue);
  }
}

const _maxItemsPerSection = 25;
const _maxTotalSuggestions = 80;
const _maxTitleChars = 240;
const _maxDetailsChars = 2000;
const _maxHintChars = 160;
const _maxAliasChars = 120;
const _maxSourceMessageCount = 100;

List<AgentEmailFollowUpItem> _itemsFromJson(Object? value) {
  if (value is! Iterable) return const [];
  return value
      .take(_maxItemsPerSection)
      .map(AgentEmailFollowUpItem.fromJson)
      .toList(growable: false);
}

List<AgentEmailFollowUpItem> _itemsFromArguments(Object? value) {
  if (value is! Iterable) return const [];
  return value
      .take(_maxItemsPerSection + 1)
      .map(AgentEmailFollowUpItem.fromArguments)
      .toList(growable: false);
}

List<AgentEmailFollowUpItem> _normalizeItems(
  List<AgentEmailFollowUpItem> items,
) {
  return items
      .take(_maxItemsPerSection)
      .map((item) => item.normalizedForSave())
      .where((item) => item.title.isNotEmpty)
      .toList(growable: false);
}

void _validateItems(
  List<AgentEmailFollowUpItem> items,
  List<AgentEmailFollowUpSuggestionsValidationIssue> errors,
) {
  for (final item in items) {
    errors.addAll(item.validate());
  }
}

String _safeSuggestionText(Object? raw) {
  final value = _stripUnsafeControls(
    raw?.toString() ?? '',
  ).replaceAll(RegExp(r'\s+'), ' ').trim();
  if (value.isEmpty || _looksLikeSecret(value)) return '';
  return value.length <= _maxTitleChars
      ? value
      : value.substring(0, _maxTitleChars).trimRight();
}

String? _safeOptionalSuggestionText(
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

String _rawText(Object? raw) {
  return raw?.toString() ?? '';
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

String _stripUnsafeControls(String value) {
  return value.replaceAll(RegExp(r'[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]'), '');
}

double? _rawConfidence(Object? raw) {
  if (raw is num) return raw.toDouble();
  return double.tryParse(raw?.toString() ?? '');
}

double? _safeConfidence(Object? raw) {
  final parsed = _rawConfidence(raw);
  if (parsed == null || parsed < 0 || parsed > 1) return null;
  return double.parse(parsed.toStringAsFixed(3));
}

int? _rawMessageCount(Object? raw) {
  return raw is num ? raw.toInt() : int.tryParse(raw?.toString() ?? '');
}

int? _safeMessageCount(Object? raw) {
  final parsed = _rawMessageCount(raw);
  if (parsed == null || parsed < 0 || parsed > _maxSourceMessageCount) {
    return null;
  }
  return parsed;
}

String? _safeLocalThreadHandle(Object? raw) {
  final value = raw?.toString().trim();
  if (value == null || value.isEmpty) return null;
  if (value.length > 64) return null;
  if (!RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(value)) return null;
  if (_looksLikeProviderGmailId(value)) return null;
  if (_looksLikeSecret(value)) return null;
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
