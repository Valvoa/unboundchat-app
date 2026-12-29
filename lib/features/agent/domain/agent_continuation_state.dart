// SPDX-License-Identifier: MIT
import '../../../core/utils/sensitive_data_redactor.dart';

const agentContinuationStateMetadataKey = 'agentContinuationState';

class AgentContinuationState {
  const AgentContinuationState({
    this.version = currentVersion,
    this.objective,
    this.lastState,
    this.nextAction,
    this.blockers = const <String>[],
    this.decisions = const <String>[],
    this.artifacts = const <String>[],
    this.files = const <String>[],
    this.sources = const <String>[],
  });

  factory AgentContinuationState.sanitized({
    String? objective,
    String? lastState,
    String? nextAction,
    Iterable<Object?> blockers = const <Object?>[],
    Iterable<Object?> decisions = const <Object?>[],
    Iterable<Object?> artifacts = const <Object?>[],
    Iterable<Object?> files = const <Object?>[],
    Iterable<Object?> sources = const <Object?>[],
  }) {
    return AgentContinuationState(
      objective: safeText(objective, maxChars: 180),
      lastState: safeText(lastState, maxChars: 220),
      nextAction: safeText(nextAction, maxChars: 220),
      blockers: safeList(blockers, maxItems: 6, maxChars: 180),
      decisions: safeList(decisions, maxItems: 6, maxChars: 220),
      artifacts: safeList(artifacts, maxItems: 12, maxChars: 140),
      files: safeList(files, maxItems: 12, maxChars: 140),
      sources: safeList(sources, maxItems: 12, maxChars: 180),
    );
  }

  static const currentVersion = 1;

  final int version;
  final String? objective;
  final String? lastState;
  final String? nextAction;
  final List<String> blockers;
  final List<String> decisions;
  final List<String> artifacts;
  final List<String> files;
  final List<String> sources;

  bool get isEmpty =>
      objective == null &&
      lastState == null &&
      nextAction == null &&
      blockers.isEmpty &&
      decisions.isEmpty &&
      artifacts.isEmpty &&
      files.isEmpty &&
      sources.isEmpty;

  Map<String, dynamic> toJson() {
    return {
      'version': version,
      if (objective != null) 'objective': objective,
      if (lastState != null) 'lastState': lastState,
      if (nextAction != null) 'nextAction': nextAction,
      'blockers': blockers,
      'decisions': decisions,
      'artifacts': artifacts,
      'files': files,
      'sources': sources,
    };
  }

  static AgentContinuationState? fromMetadata(Map<String, dynamic>? metadata) {
    final raw = metadata?[agentContinuationStateMetadataKey];
    if (raw is! Map) return null;
    final parsed = fromJson(raw);
    return parsed == null || parsed.isEmpty ? null : parsed;
  }

  static AgentContinuationState? fromJson(Map raw) {
    final state = AgentContinuationState.sanitized(
      objective: raw['objective']?.toString(),
      lastState: raw['lastState']?.toString(),
      nextAction: raw['nextAction']?.toString(),
      blockers: _rawList(raw['blockers']),
      decisions: _rawList(raw['decisions']),
      artifacts: _rawList(raw['artifacts']),
      files: _rawList(raw['files']),
      sources: _rawList(raw['sources']),
    );
    return state.isEmpty ? null : state;
  }

  static List<String> safeList(
    Iterable<Object?> values, {
    required int maxItems,
    required int maxChars,
  }) {
    final result = <String>[];
    final seen = <String>{};
    for (final value in values) {
      if (result.length >= maxItems) break;
      final safe = safeText(value?.toString(), maxChars: maxChars);
      if (safe == null || !seen.add(safe)) continue;
      result.add(safe);
    }
    return result;
  }

  static String? safeText(String? value, {int maxChars = 220}) {
    final raw = value?.trim();
    if (raw == null || raw.isEmpty) return null;
    if (raw.startsWith('{') || RegExp(r'^\[\s*["{\[]').hasMatch(raw)) {
      return null;
    }

    final firstLine = raw.split(RegExp(r'[\r\n]+')).first.trim();
    final withoutLocalPaths = firstLine
        .replaceAllMapped(
          RegExp(r'(^|[\s"\(])([A-Za-z]:[\\/][^\s<>"|]+)'),
          (match) => '${match.group(1)}[local path]',
        )
        .replaceAllMapped(
          RegExp(r'(^|[\s"\(])(\\\\[^\s<>"|]+)'),
          (match) => '${match.group(1)}[local path]',
        )
        .replaceAll(
          RegExp(r'(?:/Users|/home|/var|/tmp)/[^\s<>"|]+'),
          '[local path]',
        );
    final withoutSensitiveUrls = withoutLocalPaths.replaceAllMapped(
      RegExp(r'https?:\/\/[^\s<>"\]\)]+', caseSensitive: false),
      (match) => _safeUrl(match.group(0)) ?? '[web link]',
    );
    final redacted = SensitiveDataRedactor.redact(withoutSensitiveUrls);
    final collapsed = redacted
        .replaceAll(RegExp(r'[\x00-\x1F\x7F]+'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (collapsed.isEmpty) return null;
    return collapsed.length <= maxChars
        ? collapsed
        : '${collapsed.substring(0, maxChars - 1)}...';
  }

  static Iterable<Object?> _rawList(Object? value) {
    return value is Iterable ? value : const <Object?>[];
  }

  static String? _safeUrl(String? rawUrl) {
    var value = rawUrl?.trim();
    if (value == null || value.isEmpty || value.length > 2048) return null;
    while (value!.isNotEmpty && '.,;:!?'.contains(value[value.length - 1])) {
      value = value.substring(0, value.length - 1);
    }
    final uri = Uri.tryParse(value);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) return null;
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') return null;
    if (uri.userInfo.isNotEmpty) return null;
    return Uri(
      scheme: scheme,
      host: uri.host.toLowerCase(),
      port: _explicitPort(uri),
      path: uri.path == '/' ? '' : uri.path,
    ).toString();
  }

  static int? _explicitPort(Uri uri) {
    if (!uri.hasPort) return null;
    final defaultPort = uri.scheme.toLowerCase() == 'https' ? 443 : 80;
    return uri.port == defaultPort ? null : uri.port;
  }
}
