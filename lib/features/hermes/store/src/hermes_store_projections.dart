// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:drift/drift.dart';

import '../../../../core/database/database.dart';
import '../../hermes_messenger.dart';
import '../../hermes_interactive_messenger.dart';
import '../../hermes_prompt.dart';

/// Transcript ordering keys, in one place so ASC and its DESC mirror cannot
/// drift apart.
///
/// The relay stamps a monotonic `sequence` and a `relay_created_at_ms` on
/// every message it has seen, and both outbound acknowledgements and inbound
/// events persist them. The device clock is only authoritative for a locally
/// composed message that the relay has not acknowledged yet, so it is the
/// fallback rather than the primary key: a phone whose clock is a minute off
/// would otherwise interleave the user's own messages against the replies
/// they answer.
///
/// Units: drift stores a `DateTimeColumn` as whole unix **seconds** (this
/// database uses the default, non-text datetime storage), while
/// `relay_created_at_ms` is milliseconds. `unixepoch` reads the column in
/// seconds under either storage mode, so the multiplication puts both legs of
/// the COALESCE in milliseconds.
List<OrderingTerm> hermesTranscriptOrder(
  $MessagesTable messages,
  $HermesMessageBindingsTable bindings, {
  required OrderingMode mode,
}) {
  OrderingTerm term(Expression<Object> expression) =>
      OrderingTerm(expression: expression, mode: mode);
  return [
    term(
      coalesce<int>([
        bindings.relayCreatedAtMs,
        messages.createdAt.unixepoch * const Constant(1000),
      ]),
    ),
    // `sequence IS NULL` as its own key keeps un-acknowledged messages after
    // acknowledged ones at the same timestamp without depending on the
    // dialect's NULL placement, and it mirrors by simple inversion.
    term(bindings.sequence.isNull()),
    term(bindings.sequence),
    term(messages.id),
  ];
}

HermesPrompt promptFromRow(HermesMessagePromptState row) => HermesPrompt(
  body: row.body,
  promptVersion: decodePromptVersion(row.optionsJson),
  multiSelect: _decodePromptMultiSelect(row.optionsJson),
  promptId: row.promptId,
  kind: HermesPromptKind.values.byName(row.kind.name),
  options: _decodePromptOptions(row.optionsJson),
  state: HermesPromptState.values.byName(row.serverState.name),
  ownerEvidence: HermesPromptOwnerEvidence.values.byName(
    row.ownerEvidence.name,
  ),
  selectedOptionId: row.selectedOptionId,
  pendingAnswer: pendingAnswer(row),
);

HermesPendingPromptAnswer? pendingAnswer(HermesMessagePromptState row) {
  final answerId = row.pendingAnswerId;
  final optionId = row.pendingOptionId;
  final deviceId = row.pendingDeviceId;
  final deviceGeneration = row.pendingDeviceGeneration;
  final state = row.pendingState;
  if (answerId == null &&
      optionId == null &&
      deviceId == null &&
      deviceGeneration == null &&
      state == null) {
    return null;
  }
  if (answerId == null ||
      optionId == null ||
      deviceId == null ||
      deviceGeneration == null ||
      state == null) {
    throw const HermesMessengerException(
      HermesMessengerFailure.inconsistentRemoteEvent,
    );
  }
  return HermesPendingPromptAnswer(
    answerId: answerId,
    optionId: optionId,
    deviceId: deviceId,
    deviceGeneration: deviceGeneration,
    state: HermesPromptPendingState.values.byName(state.name),
    attemptFence: row.pendingAttemptFence,
    retryCount: row.pendingRetryCount,
    hadAmbiguousAttempt: row.pendingHadAmbiguousAttempt,
    failureReason: row.pendingReason == null
        ? null
        : HermesPromptAnswerFailureReason.values.byName(
            row.pendingReason!.name,
          ),
    restoreQuarantined: row.restoreQuarantined,
  );
}

bool? _decodePromptMultiSelect(String encoded) {
  final decoded = jsonDecode(encoded);
  if (decoded is! Map) return null;
  decodePromptVersion(encoded);
  return decoded['multiSelect'] as bool?;
}

String? decodePromptVersion(String encoded) {
  final decoded = jsonDecode(encoded);
  if (decoded is List) return null;
  if (decoded is! Map ||
      (decoded.length != (decoded.containsKey('multiSelect') ? 3 : 2)) ||
      (decoded.containsKey('multiSelect') && decoded['multiSelect'] is! bool) ||
      !decoded.containsKey('options') ||
      decoded['promptVersion'] is! String ||
      !RegExp(r'^[0-9a-f]{64}$').hasMatch(decoded['promptVersion'] as String)) {
    throw const HermesMessengerException(
      HermesMessengerFailure.inconsistentRemoteEvent,
    );
  }
  return decoded['promptVersion'] as String;
}

List<HermesPromptOption> _decodePromptOptions(String encoded) {
  try {
    final decoded = jsonDecode(encoded);
    final value = decoded is Map ? decoded['options'] : decoded;
    if (decoded is Map) decodePromptVersion(encoded);
    if (value is! List) throw const FormatException();
    final options = <HermesPromptOption>[];
    for (final raw in value) {
      if (raw is! Map ||
          (raw.length != 2 && raw.length != 3) ||
          raw['id'] is! String ||
          raw['label'] is! String ||
          (raw.length == 3 && raw['style'] is! String)) {
        throw const FormatException();
      }
      final keys = raw.keys.toSet();
      if (!keys.containsAll({'id', 'label'}) ||
          keys.difference({'id', 'label', 'style'}).isNotEmpty) {
        throw const FormatException();
      }
      options.add(
        HermesPromptOption(
          id: raw['id'] as String,
          label: raw['label'] as String,
          style: raw['style'] == null
              ? null
              : HermesPromptOptionStyle.values.byName(raw['style'] as String),
        ),
      );
    }
    return List.unmodifiable(options);
  } on Object {
    throw const HermesMessengerException(
      HermesMessengerFailure.inconsistentRemoteEvent,
    );
  }
}
