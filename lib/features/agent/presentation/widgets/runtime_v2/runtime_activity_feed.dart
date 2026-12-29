// SPDX-License-Identifier: MIT
import 'dart:convert';

import '../../../domain/runtime/session_message.dart';
import '../../../domain/runtime/todo_item.dart';

/// What one tool call (or a group of them) is doing right now.
enum RuntimeActivityStatus {
  /// Dispatched and still running.
  running,

  /// Parked until the user approves or answers.
  waiting,

  /// Finished successfully.
  done,

  /// Finished with an error the model will see.
  failed,

  /// The user or policy declined it.
  denied,

  /// Stopped by the user before it finished.
  stopped,

  /// It may or may not have taken effect (timeouts, interrupted writes).
  unknown,
}

/// Human grouping of the Hermes tool surface.
///
/// Consecutive calls of one family collapse into a single activity row, the
/// way chat products show "Read 3 pages" instead of three identical lines.
enum RuntimeToolFamily {
  webRead,
  browser,
  fileRead,
  fileWrite,
  fileEdit,
  fileSearch,
  code,
  terminal,
  process,
  memory,
  sessionSearch,
  skillsList,
  skillView,
  skillManage,
  plan,
  clarify,
  delegate,
  schedule,
  reminder,
  notification,
  tasks,
  image,
  speech,
  vision,
  connector,
  other,
}

/// Maps a model-visible (Hermes) tool name to its [RuntimeToolFamily].
RuntimeToolFamily runtimeToolFamilyFor(String toolName) {
  if (toolName.startsWith('browser_')) return RuntimeToolFamily.browser;
  return switch (toolName) {
    'web_extract' => RuntimeToolFamily.webRead,
    'read_file' => RuntimeToolFamily.fileRead,
    'write_file' => RuntimeToolFamily.fileWrite,
    'patch' => RuntimeToolFamily.fileEdit,
    'search_files' => RuntimeToolFamily.fileSearch,
    'execute_code' => RuntimeToolFamily.code,
    'terminal' => RuntimeToolFamily.terminal,
    'process' || 'process_manage' => RuntimeToolFamily.process,
    'memory' => RuntimeToolFamily.memory,
    'session_search' => RuntimeToolFamily.sessionSearch,
    'skills_list' => RuntimeToolFamily.skillsList,
    'skill_view' => RuntimeToolFamily.skillView,
    'skill_manage' => RuntimeToolFamily.skillManage,
    'todo_list' || 'todo' => RuntimeToolFamily.plan,
    'clarify' => RuntimeToolFamily.clarify,
    'delegate_task' => RuntimeToolFamily.delegate,
    'cronjob' || 'cronjob_manage' => RuntimeToolFamily.schedule,
    'reminder' => RuntimeToolFamily.reminder,
    'send_notification' => RuntimeToolFamily.notification,
    'tasks' => RuntimeToolFamily.tasks,
    'image_generate' => RuntimeToolFamily.image,
    'text_to_speech' => RuntimeToolFamily.speech,
    'vision_analyze' => RuntimeToolFamily.vision,
    'tool_search' ||
    'tool_describe' ||
    'tool_call' => RuntimeToolFamily.connector,
    _ => RuntimeToolFamily.other,
  };
}

/// One tool call joined with its result row, ready to render.
class RuntimeToolCallView {
  /// Creates a call view.
  const RuntimeToolCallView({
    required this.toolCallId,
    required this.toolName,
    required this.family,
    required this.arguments,
    required this.argumentsJson,
    required this.status,
    required this.startedAt,
    this.target,
    this.itemCount = 1,
    this.resultText,
    this.imageCount = 0,
    this.duration,
    this.effect = SessionEffect.none,
    this.synthetic = false,
    this.rpcCalls = const [],
    this.codeTimedOut = false,
  });

  /// A cell deadline is distinct from user Stop and unknown write outcomes.
  final bool codeTimedOut;

  /// Provider tool call id.
  final String toolCallId;

  /// Model-visible tool name.
  final String toolName;

  /// Display family.
  final RuntimeToolFamily family;

  /// Decoded arguments; empty when the model sent malformed JSON.
  final Map<String, Object?> arguments;

  /// The raw arguments exactly as the model sent them.
  final String argumentsJson;

  /// Current status.
  final RuntimeActivityStatus status;

  /// When the assistant row that requested the call was saved.
  final DateTime startedAt;

  /// Short human target: a host, a file name, a skill or a query.
  final String? target;

  /// How many things one call touches (e.g. URLs in one `web_extract`).
  final int itemCount;

  /// The tool result as the model saw it, when it exists.
  final String? resultText;

  /// Images attached to the result.
  final int imageCount;

  /// How long the call took, when known.
  final Duration? duration;

  /// Whether the call changed something outside the transcript.
  final SessionEffect effect;

  /// Whether the result row was written by the runtime (cancel, crash repair)
  /// rather than by the tool.
  final bool synthetic;

  /// Tool calls an `execute_code` script made through the RPC bridge.
  final List<Map<String, Object?>> rpcCalls;
}

/// One line of the activity feed.
sealed class RuntimeActivityItem {
  const RuntimeActivityItem(this.key);

  /// Stable identity for widget keys and expansion state.
  final String key;
}

/// Consecutive calls of one family.
final class RuntimeToolActivityItem extends RuntimeActivityItem {
  /// Creates a tool row.
  const RuntimeToolActivityItem({
    required String key,
    required this.family,
    required this.calls,
  }) : super(key);

  /// The family every call belongs to.
  final RuntimeToolFamily family;

  /// The calls, in order.
  final List<RuntimeToolCallView> calls;

  /// The single tool name when every call used the same one.
  String? get toolName {
    final names = {for (final call in calls) call.toolName};
    return names.length == 1 ? names.single : null;
  }

  /// Items touched by all calls (pages read, files written, …).
  int get itemCount => calls.fold(0, (sum, call) => sum + call.itemCount);

  /// Aggregate status: live states win, then the worst terminal state.
  RuntimeActivityStatus get status {
    final statuses = {for (final call in calls) call.status};
    for (final status in const [
      RuntimeActivityStatus.waiting,
      RuntimeActivityStatus.running,
      RuntimeActivityStatus.failed,
      RuntimeActivityStatus.unknown,
      RuntimeActivityStatus.denied,
      RuntimeActivityStatus.stopped,
    ]) {
      if (statuses.contains(status)) return status;
    }
    return RuntimeActivityStatus.done;
  }

  /// Wall time from the first call to the last result, when all finished.
  Duration? get duration {
    if (calls.any((call) => call.duration == null)) return null;
    if (calls.length == 1) return calls.single.duration;
    final start = calls.first.startedAt;
    final end = calls
        .map((call) => call.startedAt.add(call.duration!))
        .reduce((a, b) => a.isAfter(b) ? a : b);
    return end.difference(start);
  }
}

/// A provider-side web search inside one model call
/// (`ModelServerToolActivity`), with the sources the answer cited.
final class RuntimeSearchActivityItem extends RuntimeActivityItem {
  /// Creates a search row.
  const RuntimeSearchActivityItem({
    required String key,
    required this.queries,
    required this.sources,
    this.live = false,
  }) : super(key);

  /// Queries the provider ran, in order, without duplicates.
  final List<String> queries;

  /// Citations the answer used.
  final List<SessionCitation> sources;

  /// Whether the model call is still streaming.
  final bool live;
}

/// Text the model wrote before calling tools ("Let me check the docs.").
final class RuntimeNarrationItem extends RuntimeActivityItem {
  /// Creates a narration row.
  const RuntimeNarrationItem({required String key, required this.text})
    : super(key);

  /// The interim text.
  final String text;
}

/// A message the user sent while the turn was running (steering).
final class RuntimeSteerItem extends RuntimeActivityItem {
  /// Creates a steer row.
  const RuntimeSteerItem({required String key, required this.text})
    : super(key);

  /// The steer text as the user typed it.
  final String text;
}

/// The runtime condensed earlier messages to keep the turn within context.
final class RuntimeCompactionItem extends RuntimeActivityItem {
  /// Creates a compaction row.
  const RuntimeCompactionItem({required String key}) : super(key);
}

/// Everything the chat shows about one v2 turn, derived from its session rows.
class RuntimeActivityFeed {
  /// Creates a feed.
  const RuntimeActivityFeed({
    required this.items,
    this.plan = const [],
    this.sources = const [],
  });

  /// An empty feed.
  static const empty = RuntimeActivityFeed(items: []);

  /// Rows to render, in transcript order.
  final List<RuntimeActivityItem> items;

  /// The latest `todo_list` state of the turn.
  final List<TodoItem> plan;

  /// Every citation of the turn, deduplicated by URL.
  final List<SessionCitation> sources;

  /// Whether nothing worth a row happened (a plain answer).
  bool get isEmpty => items.isEmpty && plan.isEmpty;

  /// Number of tool calls in the turn.
  int get toolCallCount => items.whereType<RuntimeToolActivityItem>().fold(
    0,
    (sum, item) => sum + item.calls.length,
  );

  /// Number of rows that represent work (tools and searches).
  int get stepCount =>
      toolCallCount + items.whereType<RuntimeSearchActivityItem>().length;

  /// The most recent unfinished tool row, if any.
  RuntimeToolActivityItem? get currentTool {
    for (final item in items.reversed) {
      if (item is RuntimeToolActivityItem &&
          (item.status == RuntimeActivityStatus.running ||
              item.status == RuntimeActivityStatus.waiting)) {
        return item;
      }
    }
    return null;
  }

  /// Projects one run's session rows into display rows.
  ///
  /// [runActive] says whether calls without a result are still running.
  /// [waitingForUser] marks the only unfinished call as waiting on approval;
  /// with several unfinished calls the attention row carries that instead.
  /// [liveServerQueries] are provider searches of the model call that is
  /// streaming right now and not yet saved as a row.
  factory RuntimeActivityFeed.build(
    List<SessionMessage> rows, {
    required bool runActive,
    bool waitingForUser = false,
    List<String> liveServerQueries = const [],
  }) {
    final ordered = [...rows]..sort((a, b) => a.seq.compareTo(b.seq));
    final results = <String, SessionMessage>{};
    for (final row in ordered) {
      final id = row.toolCallId;
      if (row.role == SessionRole.tool && id != null) results[id] = row;
    }
    var unfinished = 0;
    for (final row in ordered) {
      if (!row.hasToolCalls) continue;
      unfinished += row.toolCalls
          .where((call) => !results.containsKey(call.id))
          .length;
    }
    final markWaiting = runActive && waitingForUser && unfinished == 1;

    final items = <RuntimeActivityItem>[];
    final sources = <String, SessionCitation>{};
    final seenQueries = <String>{};
    List<TodoItem>? plan;
    RuntimeToolActivityItem? openGroup;

    void closeGroup() {
      if (openGroup != null) items.add(openGroup!);
      openGroup = null;
    }

    void addSearch(SessionMessage row, {bool live = false}) {
      final queries = <String>[];
      for (final query in row.display.serverToolQueries) {
        final clean = query.trim();
        if (clean.isNotEmpty && seenQueries.add(clean)) queries.add(clean);
      }
      final cited = <SessionCitation>[];
      for (final citation in row.display.citations) {
        if (sources.containsKey(citation.url)) continue;
        sources[citation.url] = citation;
        cited.add(citation);
      }
      if (queries.isEmpty && cited.isEmpty) return;
      closeGroup();
      items.add(
        RuntimeSearchActivityItem(
          key: 'search-${row.id}',
          queries: queries,
          sources: cited,
          live: live,
        ),
      );
    }

    for (final row in ordered) {
      if (row.role == SessionRole.assistant) {
        if (!row.hasToolCalls) {
          // The answer (or a continuation of it) is the message itself;
          // only the searches behind it are activity.
          addSearch(row);
          continue;
        }
        // Intent reads before action: the model's interim text, then the
        // searches and tool calls of the same model call.
        final narration = row.text.trim();
        if (narration.isNotEmpty) {
          closeGroup();
          items.add(
            RuntimeNarrationItem(key: 'text-${row.id}', text: narration),
          );
        }
        addSearch(row);
        for (final call in row.toolCalls) {
          final view = _callView(
            call,
            requestedAt: row.createdAt,
            result: results[call.id],
            runActive: runActive,
            markWaiting: markWaiting,
          );
          if (view.family == RuntimeToolFamily.plan) {
            final accepted = _planFrom(view);
            if (accepted != null) {
              // Only the committed result can replace the checklist. Other
              // outcomes keep their ordinary activity row and details.
              plan = accepted;
              continue;
            }
          }
          final group = openGroup;
          if (group != null && _sameGroup(group, view)) {
            openGroup = RuntimeToolActivityItem(
              key: group.key,
              family: group.family,
              calls: [...group.calls, view],
            );
          } else {
            closeGroup();
            openGroup = RuntimeToolActivityItem(
              key: 'tool-${call.id}',
              family: view.family,
              calls: [view],
            );
          }
        }
        continue;
      }
      if (row.display.hidden) continue;
      if (row.role == SessionRole.user &&
          row.kind == SessionMessageKind.steer) {
        closeGroup();
        items.add(
          RuntimeSteerItem(key: 'steer-${row.id}', text: _steerText(row)),
        );
        continue;
      }
      if (row.kind == SessionMessageKind.compactionSummary) {
        closeGroup();
        if (items.isEmpty || items.last is! RuntimeCompactionItem) {
          items.add(RuntimeCompactionItem(key: 'compact-${row.id}'));
        }
      }
    }
    closeGroup();

    if (runActive) {
      final live = [
        for (final query in liveServerQueries)
          if (query.trim().isNotEmpty && seenQueries.add(query.trim()))
            query.trim(),
      ];
      if (live.isNotEmpty) {
        items.add(
          RuntimeSearchActivityItem(
            key: 'search-live',
            queries: live,
            sources: const [],
            live: true,
          ),
        );
      }
    }

    return RuntimeActivityFeed(
      items: items,
      plan: plan ?? const [],
      sources: sources.values.toList(growable: false),
    );
  }
}

bool _sameGroup(RuntimeToolActivityItem group, RuntimeToolCallView next) {
  if (group.family != next.family) return false;
  // Browser actions must be identifiable without expanding a mixed group.
  // Every question is its own decision.
  if (next.family == RuntimeToolFamily.clarify ||
      next.family == RuntimeToolFamily.browser) {
    return false;
  }
  // Unknown and connector tools only group with themselves: two different
  // MCP tools are two different things for the user.
  if (next.family == RuntimeToolFamily.other ||
      next.family == RuntimeToolFamily.connector) {
    return group.toolName == next.toolName;
  }
  return true;
}

RuntimeToolCallView _callView(
  SessionToolCall call, {
  required DateTime requestedAt,
  required SessionMessage? result,
  required bool runActive,
  required bool markWaiting,
}) {
  final arguments = _decodeObject(call.argumentsJson) ?? const {};
  final family = runtimeToolFamilyFor(call.name);
  final status = result == null
      ? (!runActive
            ? RuntimeActivityStatus.unknown
            : markWaiting
            ? RuntimeActivityStatus.waiting
            : RuntimeActivityStatus.running)
      : _statusFor(result);
  final durationMs = result?.display.durationMs;
  final duration = result == null
      ? null
      : durationMs != null
      ? Duration(milliseconds: durationMs)
      : _nonNegative(result.createdAt.difference(requestedAt));
  final (target, count) = _targetFor(call.name, family, arguments);
  return RuntimeToolCallView(
    toolCallId: call.id,
    toolName: call.name,
    family: family,
    arguments: arguments,
    argumentsJson: call.argumentsJson,
    status: status,
    startedAt: requestedAt,
    target: target,
    itemCount: count,
    resultText: result?.text,
    imageCount: result?.content.whereType<SessionImagePart>().length ?? 0,
    duration: duration,
    effect: result?.effect ?? SessionEffect.none,
    synthetic: result?.kind == SessionMessageKind.syntheticToolResult,
    rpcCalls: result?.display.rpcCalls ?? const [],
    codeTimedOut:
        call.name == 'execute_code' &&
        result?.display.extra['codeTimedOut'] == true,
  );
}

Duration _nonNegative(Duration value) =>
    value.isNegative ? Duration.zero : value;

RuntimeActivityStatus _statusFor(SessionMessage result) {
  return switch (result.display.outcome) {
    SessionToolOutcome.error => RuntimeActivityStatus.failed,
    SessionToolOutcome.denied => RuntimeActivityStatus.denied,
    SessionToolOutcome.cancelled => RuntimeActivityStatus.stopped,
    SessionToolOutcome.unknown => RuntimeActivityStatus.unknown,
    SessionToolOutcome.ok => RuntimeActivityStatus.done,
    // Synthetic rows without an outcome come from crash repair: the call's
    // effect is what the repair could prove.
    null when result.kind == SessionMessageKind.syntheticToolResult =>
      result.effect == SessionEffect.unknown
          ? RuntimeActivityStatus.unknown
          : RuntimeActivityStatus.stopped,
    null => RuntimeActivityStatus.done,
  };
}

(String?, int) _targetFor(
  String toolName,
  RuntimeToolFamily family,
  Map<String, Object?> arguments,
) {
  switch (family) {
    case RuntimeToolFamily.webRead:
      final urls = [
        ..._strings(arguments['urls']),
        ..._strings(arguments['url']),
      ];
      return (
        urls.length == 1 ? runtimeDisplayHost(urls.single) : null,
        urls.isEmpty ? 1 : urls.length,
      );
    case RuntimeToolFamily.browser:
      final url = _string(arguments['url']);
      final uri = url == null ? null : Uri.tryParse(url);
      final host =
          uri != null &&
              (uri.scheme == 'https' || uri.scheme == 'http') &&
              uri.host.isNotEmpty
          ? runtimeDisplayHost(url!)
          : null;
      return (toolName == 'browser_navigate' ? host : null, 1);
    case RuntimeToolFamily.fileRead ||
        RuntimeToolFamily.fileWrite ||
        RuntimeToolFamily.fileEdit:
      final path =
          _string(arguments['path']) ??
          _string(arguments['file_path']) ??
          _patchPath(_string(arguments['patch']));
      return (path == null ? null : runtimeDisplayFileName(path), 1);
    case RuntimeToolFamily.fileSearch:
      return (
        _string(arguments['pattern']) ??
            _string(arguments['query']) ??
            _string(arguments['regex']),
        1,
      );
    case RuntimeToolFamily.skillView || RuntimeToolFamily.skillManage:
      return (_string(arguments['name']), 1);
    case RuntimeToolFamily.sessionSearch:
      return (_string(arguments['query']), 1);
    case RuntimeToolFamily.delegate:
      final tasks = arguments['tasks'];
      return (null, tasks is List && tasks.isNotEmpty ? tasks.length : 1);
    case RuntimeToolFamily.connector:
      return (_string(arguments['name']) ?? _string(arguments['query']), 1);
    case RuntimeToolFamily.other:
      return (toolName, 1);
    case RuntimeToolFamily.code ||
        RuntimeToolFamily.terminal ||
        RuntimeToolFamily.process ||
        RuntimeToolFamily.memory ||
        RuntimeToolFamily.skillsList ||
        RuntimeToolFamily.plan ||
        RuntimeToolFamily.clarify ||
        RuntimeToolFamily.schedule ||
        RuntimeToolFamily.reminder ||
        RuntimeToolFamily.notification ||
        RuntimeToolFamily.tasks ||
        RuntimeToolFamily.image ||
        RuntimeToolFamily.speech ||
        RuntimeToolFamily.vision:
      return (null, 1);
  }
}

/// The host of [url] without a leading `www.`, or a shortened raw value.
String runtimeDisplayHost(String url) {
  final uri = Uri.tryParse(url.trim());
  final host = uri?.host ?? '';
  if (host.isEmpty) return _shorten(url.trim(), 60);
  return host.startsWith('www.') ? host.substring(4) : host;
}

/// The last path segment of a workspace path such as `/chat/report.md`.
String runtimeDisplayFileName(String path) {
  final segments = path
      .trim()
      .split(RegExp(r'[\\/]'))
      .where((segment) => segment.isNotEmpty);
  final name = segments.isEmpty ? path.trim() : segments.last;
  return _shorten(name, 60);
}

String _shorten(String value, int max) =>
    value.length <= max ? value : '${value.substring(0, max - 1)}…';

String? _patchPath(String? patch) {
  if (patch == null) return null;
  final match = RegExp(
    r'^\*\*\* (?:Update|Add|Delete) File:\s*(.+)$',
    multiLine: true,
  ).firstMatch(patch);
  return match?.group(1)?.trim();
}

String? _string(Object? value) {
  if (value is! String) return null;
  final trimmed = value.trim();
  return trimmed.isEmpty ? null : trimmed;
}

List<String> _strings(Object? value) {
  if (value is String) return [?_string(value)];
  if (value is List) return [for (final item in value) ?_string(item)];
  return const [];
}

Map<String, Object?>? _decodeObject(String raw) {
  final trimmed = raw.trim();
  if (!trimmed.startsWith('{')) return null;
  try {
    final decoded = jsonDecode(trimmed);
    return decoded is Map ? decoded.cast<String, Object?>() : null;
    // log-hygiene: ignore malformed tool JSON renders verbatim in the details panel
  } on FormatException {
    return null;
  }
}

List<TodoItem>? _planFrom(RuntimeToolCallView view) {
  if (view.status != RuntimeActivityStatus.done) return null;
  final fromResult = view.resultText == null
      ? null
      : _decodeObject(view.resultText!);
  final todos = fromResult?['todos'];
  if (todos is! List) return null;
  final items = <TodoItem>[];
  for (final raw in todos) {
    if (raw is! Map) continue;
    final content = raw['content'];
    if (content is! String || content.trim().isEmpty) continue;
    items.add(
      TodoItem(
        id: raw['id']?.toString() ?? '${items.length}',
        content: content.trim(),
        status: switch (raw['status']) {
          'in_progress' => TodoStatus.inProgress,
          'completed' => TodoStatus.completed,
          'cancelled' => TodoStatus.cancelled,
          _ => TodoStatus.pending,
        },
        parent: raw['parent']?.toString(),
      ),
    );
  }
  return items;
}

String _steerText(SessionMessage row) {
  // The loop wraps the steer in Hermes' out-of-band marker lines; the user's
  // own words sit between them.
  var lines = row.text.trim().split('\n');
  if (lines.length > 1 && lines.first.startsWith('[')) {
    lines = lines.sublist(1);
  }
  if (lines.length > 1 && lines.last.trim().startsWith('[/')) {
    lines = lines.sublist(0, lines.length - 1);
  }
  return lines.join('\n').trim();
}
