// SPDX-License-Identifier: MIT
import 'dart:io';

/// Describe every file a diagnostic export is assembled from.
///
/// Includes the logging state, size and last-modified time of the active
/// file and each generation. This distinguishes stopped logging from an
/// export that reads a stale or unexpected source.
Future<String> describeLogSourceInventory({
  required bool loggingEnabled,
  required File? logFile,
  required int generations,
}) async {
  final lines = <String>[
    'Log sources (newest last):',
    '  Logging: ${loggingEnabled ? 'ENABLED' : 'DISABLED'}',
  ];
  if (logFile == null) {
    lines.add('  logger: no file bound');
    return '${lines.join('\n')}\n';
  }

  Future<void> describe(String label, File file) async {
    if (!await file.exists()) {
      lines.add('  $label: absent');
      return;
    }
    final stat = await file.stat();
    lines.add(
      '  $label: ${stat.size} bytes, modified '
      '${stat.modified.toUtc().toIso8601String()}',
    );
  }

  for (var index = generations; index >= 1; index--) {
    await describe('generation .$index', File('${logFile.path}.$index'));
  }
  await describe('active', logFile);
  return '${lines.join('\n')}\n';
}
