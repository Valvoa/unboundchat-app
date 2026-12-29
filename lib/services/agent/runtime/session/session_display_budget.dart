// SPDX-License-Identifier: MIT
import 'dart:convert';

import '../../../../features/agent/domain/runtime/session_message.dart';

/// Display data is optional; it must never prevent saving the transcript.
/// Counts reserve their worst-case space before any provider data is admitted.
SessionDisplayMetadata boundSessionDisplay(SessionDisplayMetadata input) {
  const maxBytes = 4096;
  if (utf8.encode(jsonEncode(input.toJson())).length <= maxBytes) return input;
  final citations = <SessionCitation>[];
  final queries = <String>[];
  final rpc = <Map<String, Object?>>[];
  const countKeys = {
    'citationsOmitted',
    'serverToolQueriesOmitted',
    'rpcCallsOmitted',
    'extraFieldsOmitted',
  };
  int prior(String key) {
    final count = input.extra[key];
    return count is int && count > 0 ? count : 0;
  }

  final extra = <String, Object?>{
    'citationsOmitted': prior('citationsOmitted') + input.citations.length,
    'serverToolQueriesOmitted':
        prior('serverToolQueriesOmitted') + input.serverToolQueries.length,
    'rpcCallsOmitted': prior('rpcCallsOmitted') + input.rpcCalls.length,
    'extraFieldsOmitted':
        prior('extraFieldsOmitted') +
        input.extra.keys.where((key) => !countKeys.contains(key)).length,
  };
  SessionDisplayMetadata result() => SessionDisplayMetadata(
    hidden: input.hidden,
    outcome: input.outcome,
    durationMs: input.durationMs,
    citations: citations,
    serverToolQueries: queries,
    rpcCalls: rpc,
    extra: extra,
  );
  bool fits() => utf8.encode(jsonEncode(result().toJson())).length <= maxBytes;

  // These fields correlate hidden evidence during restart. Admit them first.
  const identityKeys = {
    'nativeDiscoveryOuterCallId',
    'nativeDiscoveryEntryIndex',
    'nativeDiscoveryToolName',
    'runtimeNoticeKey',
  };
  void addExtra(String key, Object? value) {
    if (extra.containsKey(key)) return;
    extra[key] = value;
    if (!fits()) {
      extra.remove(key);
    } else {
      extra['extraFieldsOmitted'] = (extra['extraFieldsOmitted'] as int) - 1;
    }
  }

  for (final entry in input.extra.entries) {
    if (identityKeys.contains(entry.key)) addExtra(entry.key, entry.value);
  }
  for (final citation in input.citations) {
    citations.add(citation);
    if (!fits()) {
      citations.removeLast();
      break;
    }
  }
  extra['citationsOmitted'] =
      prior('citationsOmitted') + input.citations.length - citations.length;
  for (final query in input.serverToolQueries) {
    queries.add(query);
    if (!fits()) {
      queries.removeLast();
      break;
    }
  }
  extra['serverToolQueriesOmitted'] =
      prior('serverToolQueriesOmitted') +
      input.serverToolQueries.length -
      queries.length;
  for (final call in input.rpcCalls) {
    rpc.add(call);
    if (!fits()) {
      rpc.removeLast();
      break;
    }
  }
  extra['rpcCallsOmitted'] =
      prior('rpcCallsOmitted') + input.rpcCalls.length - rpc.length;
  for (final entry in input.extra.entries) {
    if (!identityKeys.contains(entry.key)) addExtra(entry.key, entry.value);
  }
  return result();
}
