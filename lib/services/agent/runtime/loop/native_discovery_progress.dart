// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../../../../features/agent/domain/runtime/session_message.dart';
import '../contracts/session_store.dart';
import '../contracts/tool_surface.dart';
import '../contracts/turn_types.dart';

/// Bounded write-ahead identity for one public tool_call batch.
///
/// Bodies stay in existing hidden notice rows, never in the 64 KB session state.
/// An in-flight entry without its atomically saved outcome is never replayed.
final class NativeDiscoveryProgress {
  const NativeDiscoveryProgress({
    required this.sessionUuid,
    required this.turnRunId,
    required this.assistantRowId,
    required this.outerToolCallId,
    required this.surfaceFingerprint,
    required this.argumentsSha256,
    required this.entryCount,
    required this.nextEntryIndex,
    required this.earlierOutcomeRowIds,
    this.inFlightEntryIndex,
  });
  static const stateKey = 'nativeDiscoveryBatch';
  final String sessionUuid;
  final int turnRunId;
  final int assistantRowId;
  final String outerToolCallId;
  final String surfaceFingerprint;
  final String argumentsSha256;
  final int entryCount;
  final int nextEntryIndex;
  final List<int> earlierOutcomeRowIds;
  final int? inFlightEntryIndex;

  String entryCallId(int index) => '$outerToolCallId:native:$index';

  Map<String, Object?> toJson() => {
    'version': 1,
    'sessionUuid': sessionUuid,
    'turnRunId': turnRunId,
    'assistantRowId': assistantRowId,
    'outerToolCallId': outerToolCallId,
    'surfaceFingerprint': surfaceFingerprint,
    'argumentsSha256': argumentsSha256,
    'entryCount': entryCount,
    'nextEntryIndex': nextEntryIndex,
    'earlierOutcomeRowIds': earlierOutcomeRowIds,
    if (inFlightEntryIndex != null) 'inFlightEntryIndex': inFlightEntryIndex,
  };

  factory NativeDiscoveryProgress.fromJson(Map<String, Object?> value) {
    const keys = {
      'version',
      'sessionUuid',
      'turnRunId',
      'assistantRowId',
      'outerToolCallId',
      'surfaceFingerprint',
      'argumentsSha256',
      'entryCount',
      'nextEntryIndex',
      'earlierOutcomeRowIds',
      'inFlightEntryIndex',
    };
    final count = value['entryCount'];
    final next = value['nextEntryIndex'];
    final inFlight = value['inFlightEntryIndex'];
    final ids = value['earlierOutcomeRowIds'];
    if (value.keys.any((key) => !keys.contains(key)) ||
        value['version'] is! int ||
        value['version'] != 1 ||
        count is! int ||
        count < 1 ||
        count > 10 ||
        next is! int ||
        next < 0 ||
        next > count ||
        (inFlight != null &&
            (inFlight is! int || inFlight != next || next == count)) ||
        ids is! List ||
        ids.length != next ||
        ids.any((id) => id is! int || id <= 0) ||
        ids.toSet().length != ids.length ||
        value['sessionUuid'] is! String ||
        value['outerToolCallId'] is! String ||
        value['turnRunId'] is! int ||
        value['assistantRowId'] is! int ||
        !_digest(value['surfaceFingerprint']) ||
        !_digest(value['argumentsSha256'])) {
      throw const FormatException('native_batch_progress_invalid');
    }
    return NativeDiscoveryProgress(
      sessionUuid: value['sessionUuid'] as String,
      turnRunId: value['turnRunId'] as int,
      assistantRowId: value['assistantRowId'] as int,
      outerToolCallId: value['outerToolCallId'] as String,
      surfaceFingerprint: value['surfaceFingerprint'] as String,
      argumentsSha256: value['argumentsSha256'] as String,
      entryCount: count,
      nextEntryIndex: next,
      inFlightEntryIndex: inFlight as int?,
      earlierOutcomeRowIds: List.unmodifiable(ids.cast<int>()),
    );
  }

  void requireIdentity(
    RuntimeTurnScope turn,
    SessionMessage assistant,
    SessionToolCall outer,
    int entries,
  ) {
    turn.token.requirePrivacyCurrent();
    if (sessionUuid != turn.session.sessionUuid ||
        turnRunId != turn.run.id ||
        assistantRowId != assistant.id ||
        assistant.turnRunId != turn.run.id ||
        !assistant.toolCalls.any(
          (call) =>
              call.id == outer.id &&
              call.name == 'tool_call' &&
              call.argumentsJson == outer.argumentsJson,
        ) ||
        outerToolCallId != outer.id ||
        entryCount != entries ||
        surfaceFingerprint != turn.surface.fingerprint ||
        argumentsSha256 != argumentsHash(outer.argumentsJson)) {
      throw const FormatException('native_batch_progress_identity');
    }
  }

  NativeDiscoveryProgress begin() {
    if (inFlightEntryIndex != null || nextEntryIndex >= entryCount) {
      throw const FormatException('native_batch_entry_uncertain');
    }
    return _copy(nextEntryIndex, earlierOutcomeRowIds, nextEntryIndex);
  }

  NativeDiscoveryProgress complete(int outcomeRowId) {
    if (inFlightEntryIndex != nextEntryIndex ||
        outcomeRowId <= 0 ||
        earlierOutcomeRowIds.contains(outcomeRowId)) {
      throw const FormatException('native_batch_completion_identity');
    }
    return _copy(nextEntryIndex + 1, [
      ...earlierOutcomeRowIds,
      outcomeRowId,
    ], null);
  }

  NativeDiscoveryProgress _copy(int next, List<int> ids, int? inFlight) =>
      NativeDiscoveryProgress(
        sessionUuid: sessionUuid,
        turnRunId: turnRunId,
        assistantRowId: assistantRowId,
        outerToolCallId: outerToolCallId,
        surfaceFingerprint: surfaceFingerprint,
        argumentsSha256: argumentsSha256,
        entryCount: entryCount,
        nextEntryIndex: next,
        earlierOutcomeRowIds: List.unmodifiable(ids),
        inFlightEntryIndex: inFlight,
      );

  static String argumentsHash(String json) =>
      sha256.convert(utf8.encode(json)).toString();
  static bool _digest(Object? value) =>
      value is String && RegExp(r'^[0-9a-f]{64}$').hasMatch(value);
}

/// Saves actual entry evidence without introducing a model-visible tool row.
Future<NativeDiscoveryProgress> saveNativeEntryOutcome({
  required SessionStore store,
  required RuntimeTurnScope turn,
  required NativeDiscoveryProgress progress,
  required String name,
  required ToolExecutionOutcome outcome,
}) async {
  turn.token.requirePrivacyCurrent();
  if (progress.inFlightEntryIndex != progress.nextEntryIndex) {
    throw const FormatException('native_batch_entry_not_in_flight');
  }
  NativeDiscoveryProgress? advanced;
  await store.append(
    turn.session.id,
    [
      SessionMessageDraft(
        role: SessionRole.notice,
        kind: SessionMessageKind.notice,
        content: [SessionTextPart(outcome.content), ...outcome.images],
        turnRunId: turn.run.id,
        effect: outcome.effect,
        display: SessionDisplayMetadata(
          hidden: true,
          outcome: outcome.outcome,
          extra: {
            'nativeDiscoveryOuterCallId': progress.outerToolCallId,
            'nativeDiscoveryEntryIndex': progress.nextEntryIndex,
            'nativeDiscoveryToolName': name,
            if (outcome.admissionFailure != null)
              'privacyAdmissionFailure': outcome.admissionFailure!.name,
          },
        ),
      ),
    ],
    statePatch: (inserted) {
      if (inserted.length != 1) {
        throw StateError('native_batch_outcome_row_missing');
      }
      advanced = progress.complete(inserted.single.id);
      return AgentSessionStatePatch(
        stateUpdates: {NativeDiscoveryProgress.stateKey: advanced!.toJson()},
      );
    },
  );
  turn.token.requirePrivacyCurrent();
  return advanced!;
}
