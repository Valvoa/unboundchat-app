// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/runtime/loop/native_discovery_progress.dart';

void main() {
  NativeDiscoveryProgress initial() => NativeDiscoveryProgress(
    sessionUuid: 'session',
    turnRunId: 1,
    assistantRowId: 2,
    outerToolCallId: 'outer',
    surfaceFingerprint: 'a' * 64,
    argumentsSha256: 'b' * 64,
    entryCount: 2,
    nextEntryIndex: 0,
    earlierOutcomeRowIds: const [],
  );
  test(
    'in-flight uncertainty cannot begin again after serialized recovery',
    () {
      final persisted = NativeDiscoveryProgress.fromJson(
        initial().begin().toJson(),
      );
      expect(persisted.entryCallId(0), 'outer:native:0');
      expect(() => persisted.begin(), throwsFormatException);
      final committed = persisted.complete(9);
      expect(committed.nextEntryIndex, 1);
      expect(committed.earlierOutcomeRowIds, [9]);
      expect(committed.begin().entryCallId(1), 'outer:native:1');
    },
  );
  test(
    'tampered future version, ordinal, row identity and unbounded state refuse',
    () {
      final valid = initial().begin().complete(9).toJson();
      for (final patch in <Map<String, Object?>>[
        {'version': 2},
        {'version': 1.0},
        {'nextEntryIndex': 0},
        {
          'earlierOutcomeRowIds': [9, 9],
        },
        {'entryCount': 11},
        {'inFlightEntryIndex': 0},
        {'surfaceFingerprint': 'wrong'},
        {'unboundedBody': 'payload'},
      ]) {
        expect(
          () => NativeDiscoveryProgress.fromJson({...valid, ...patch}),
          throwsFormatException,
        );
      }
    },
  );
}
