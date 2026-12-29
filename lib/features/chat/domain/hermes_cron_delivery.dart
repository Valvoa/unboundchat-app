// SPDX-License-Identifier: MIT
/// A stock Hermes scheduled delivery, without its transport wrapper.
final class HermesCronDelivery {
  const HermesCronDelivery({
    required this.jobName,
    required this.jobId,
    required this.body,
    required this.bodyStart,
  });

  final String jobName;
  final String? jobId;
  final String body;

  /// UTF-16 offset into the original message, as used by search ranges.
  final int bodyStart;
}

final _header = RegExp(
  r'^Cronjob Response: ([^\r\n]*)\r?\n'
  r'\(job_id: ([^)\r\n]*)\)[ \t]*\r?\n'
  r'-------------[ \t]*\r?\n[ \t]*\r?\n',
);
const _footerPrefix =
    'To stop or manage this job, send me a new message (e.g. "stop reminder ';
const _footerSuffix = '").';

/// Recognizes only wrappers at message edges; never searches the body with
/// an unanchored regular expression. All scans are linear in content length.
HermesCronDelivery? parseHermesCronDelivery(String content) {
  final header = _header.firstMatch(content);
  final headerName = header?.group(1)?.trimRight();
  final hasHeader = headerName != null && headerName.trim().isNotEmpty;
  final start = hasHeader ? header!.end : 0;
  var end = content.length;
  String? footerName;
  final trimmed = content.trimRight();
  final lineStart = trimmed.lastIndexOf('\n') + 1;
  final line = trimmed.substring(lineStart);
  if (line.startsWith(_footerPrefix) && line.endsWith(_footerSuffix)) {
    final name = line.substring(
      _footerPrefix.length,
      line.length - _footerSuffix.length,
    );
    final separator = content.substring(0, lineStart);
    final separatorLength = separator.endsWith('\r\n\r\n')
        ? 4
        : separator.endsWith('\n\n')
        ? 2
        : 0;
    if (separatorLength != 0 &&
        name.trim().isNotEmpty &&
        !name.contains('\r') &&
        (!hasHeader || name == headerName)) {
      footerName = name;
      // Empty deliveries may share the header's final blank line.
      end = (lineStart - separatorLength).clamp(start, content.length);
    }
  }
  if (!hasHeader && footerName == null) return null;
  return HermesCronDelivery(
    jobName: hasHeader ? headerName : footerName!,
    jobId: hasHeader ? header!.group(2) : null,
    body: content.substring(start, end),
    bodyStart: start,
  );
}
