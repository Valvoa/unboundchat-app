// SPDX-License-Identifier: MIT
import 'dart:io';

/// Numeric channel-shaped replay of an Android 16 exit history.
/// Keep sibling processes in this input, even though the native channel drops
/// them, to exercise ordering and reason mapping with the complete evidence.
Map<String, Object> lowMemoryExitReply({int? killedAtMs, int? mainReason}) {
  final dump = File(
    'test/unit/services/analytics/fixtures/low_memory_exit_info.txt',
  ).readAsStringSync();
  final pattern = RegExp(
    r'timestamp=([^\n]+?) pid=(\d+)[^\n]*\n'
    r'\s+process=(\S+) reason=(\d+)[^\n]* status=(\d+)\n'
    r'\s+importance=(\d+) pss=([^ ]+)',
  );
  final records = pattern.allMatches(dump).map((match) {
    // The times of this record are in a +02:00 zone.
    final time = DateTime.parse('${match[1]!.replaceFirst(' ', 'T')}+02:00');
    return <String, Object>{
      'pid': int.parse(match[2]!),
      'processName': match[3]!,
      'reason': int.parse(match[4]!),
      'status': int.parse(match[5]!),
      'importance': int.parse(match[6]!),
      'timestampMs': time.millisecondsSinceEpoch,
      // All recorded PSS values are zero; RSS is a different measurement.
      'pssKb': 0,
    };
  }).toList();
  final mainDeath = records.singleWhere((record) => record['pid'] == 8000);
  final shift =
      (killedAtMs ?? DateTime.now().millisecondsSinceEpoch) -
      (mainDeath['timestampMs'] as int);
  return {
    'supported': true,
    'records': [
      for (final record in records)
        {
          ...record,
          'timestampMs': (record['timestampMs'] as int) + shift,
          if (record['pid'] == 8000 && mainReason != null) 'reason': mainReason,
        },
    ],
  };
}
