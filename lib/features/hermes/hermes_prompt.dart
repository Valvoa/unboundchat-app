// SPDX-License-Identifier: MIT
import 'dart:async';

import 'hermes_interactive_messenger.dart';

const int hermesMaximumPromptBodyCharacters = 4096;
const int hermesMaximumPromptOptionLabelCharacters = 75;

enum HermesPromptOptionStyle { primary, danger }

enum HermesPromptKind { approval, clarify }

enum HermesPromptState {
  open,
  submitted,
  acknowledged,
  responseWindowClosed,
  outdated,
  outcomeUnknown,
}

enum HermesPromptOwnerEvidence { matching, unknown, different }

final class HermesPromptOption {
  const HermesPromptOption({required this.id, required this.label, this.style});

  final String id;
  final String label;
  final HermesPromptOptionStyle? style;

  @override
  bool operator ==(Object other) =>
      other is HermesPromptOption &&
      id == other.id &&
      label == other.label &&
      style == other.style;

  @override
  int get hashCode => Object.hash(id, label, style);
}

/// Immutable authenticated prompt snapshot projected from one relay event.
final class HermesPrompt {
  HermesPrompt({
    required this.body,
    required this.promptId,
    required this.kind,
    required List<HermesPromptOption> options,
    required this.state,
    required this.ownerEvidence,
    required this.selectedOptionId,
    this.pendingAnswer,
    this.promptVersion,
    this.multiSelect,
  }) : options = List.unmodifiable(options);

  /// Present only on an authenticated native exact-request clarify card.
  final bool? multiSelect;
  final String? promptVersion;
  final String body;
  final String promptId;
  final HermesPromptKind kind;
  final List<HermesPromptOption> options;
  final HermesPromptState state;
  final HermesPromptOwnerEvidence ownerEvidence;
  final String? selectedOptionId;
  final HermesPendingPromptAnswer? pendingAnswer;

  HermesPrompt withPendingAnswer(HermesPendingPromptAnswer? answer) =>
      HermesPrompt(
        body: body,
        promptId: promptId,
        kind: kind,
        options: options,
        state: state,
        ownerEvidence: ownerEvidence,
        selectedOptionId: selectedOptionId,
        pendingAnswer: answer,
        promptVersion: promptVersion,
        multiSelect: multiSelect,
      );
}

bool isHermesPromptId(String value) =>
    RegExp(r'^[0-9a-f]{6}\.[0-9a-f]{8}$').hasMatch(value);

bool isHermesPromptOptionId(String value) =>
    RegExp(r'^[A-Za-z0-9_.-]{1,32}$').hasMatch(value);

bool isHermesPromptScalarText(String value, int maximumCharacters) {
  if (value.isEmpty) return false;
  final runes = value.runes;
  if (runes.length > maximumCharacters) return false;
  return runes.every((rune) => rune < 0xd800 || rune > 0xdfff);
}

bool isValidHermesPromptOptions(
  HermesPromptKind kind,
  List<HermesPromptOption> options, {
  bool? multiSelect,
}) {
  if (multiSelect != null && kind != HermesPromptKind.clarify) return false;
  if (options.isEmpty || options.length > 5) return false;
  if (options.any(
    (option) =>
        !isHermesPromptOptionId(option.id) ||
        !isHermesPromptScalarText(
          option.label,
          hermesMaximumPromptOptionLabelCharacters,
        ),
  )) {
    return false;
  }
  if (kind == HermesPromptKind.clarify) {
    if (options.length < (multiSelect == null ? 2 : 1)) return false;
    for (var index = 0; index < options.length; index++) {
      final option = options[index];
      if (option.style != null) return false;
      if (index == options.length - 1) {
        if (option.id != 'other' ||
            option.label != '✏️ Other (type your answer)') {
          return false;
        }
      } else if (index >= 4 || option.id != 'c$index') {
        return false;
      }
    }
    return true;
  }

  bool same(List<(String, String, HermesPromptOptionStyle?)> expected) {
    if (options.length != expected.length) return false;
    for (var index = 0; index < options.length; index++) {
      final option = options[index];
      final wanted = expected[index];
      if (option.id != wanted.$1 ||
          option.label != wanted.$2 ||
          option.style != wanted.$3) {
        return false;
      }
    }
    return true;
  }

  const primary = HermesPromptOptionStyle.primary;
  const danger = HermesPromptOptionStyle.danger;
  final ids = options.map((option) => option.id).toSet();
  if (options.length <= 4 &&
      ids.length == options.length &&
      ids.containsAll(const ['once', 'deny']) &&
      options.every(
        (option) =>
            const ['once', 'session', 'always', 'deny'].contains(option.id) &&
            option.style ==
                (option.id == 'once'
                    ? primary
                    : option.id == 'deny'
                    ? danger
                    : null),
      )) {
    return true;
  }
  return same(const [
    ('once', 'Approve Once', primary),
    ('always', 'Always Approve', null),
    ('cancel', 'Cancel', danger),
  ]);
}

final _shownPromptKey = Object();
final _shownAnswerTextKey = Object();
final _shownAnswerRetryKey = Object();

/// Explicit Retry can reuse a failed/unknown identity; normal taps never replay.
bool get hermesShownAnswerRetry => Zone.current[_shownAnswerRetryKey] == true;

String? get hermesShownAnswerText =>
    Zone.current[_shownAnswerTextKey] as String?;

/// Captures the exact card the user reviewed across its async send lifetime.
Future<T> withHermesShownPrompt<T>(
  HermesPrompt shown,
  Future<T> Function() answer, {
  String? answerText,
  bool retry = false,
}) => runZoned(
  answer,
  zoneValues: {
    _shownPromptKey: shown,
    _shownAnswerTextKey: answerText,
    _shownAnswerRetryKey: retry,
  },
);

/// E2E answers require this captured version; a later database read cannot
/// substitute a newly edited question or newly reviewed executable action.
HermesPrompt? get hermesShownPrompt =>
    Zone.current[_shownPromptKey] as HermesPrompt?;
