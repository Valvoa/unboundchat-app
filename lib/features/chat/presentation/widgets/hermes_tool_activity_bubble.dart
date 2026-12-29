// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter/material.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../l10n/app_localizations.dart';
import '../../domain/hermes_tool_activity.dart';
import 'bubbles/text_only_code_block.dart';

/// How many steps render before the bubble folds the rest behind one row.
const int _collapseThreshold = 4;

/// How many steps stay visible while folded.
const int _collapsedVisible = 3;

/// The app's icon for one stock tool glyph.
///
/// Glyph first, tool name second, generic tool icon last. The glyph is the
/// stronger signal: stock resolves it from the tool registry, so a plugin tool
/// the app has never heard of still arrives with a meaningful pictograph.
IconData hermesToolActivityIcon(String glyph, String toolName) {
  final byGlyph = _iconByGlyph[glyph];
  if (byGlyph != null) return byGlyph;
  final byName = _iconByToolName[toolName];
  if (byName != null) return byName;
  for (final entry in _iconByToolPrefix.entries) {
    if (toolName.startsWith(entry.key)) return entry.value;
  }
  return AppIcons.buildOutlined;
}

const Map<String, IconData> _iconByGlyph = {
  '💻': AppIcons.terminal,
  '🖥️': AppIcons.computer,
  '📖': AppIcons.bookOpen,
  '📚': AppIcons.library,
  '✍️': AppIcons.edit,
  '📝': AppIcons.fileEdit,
  '🔧': AppIcons.buildOutlined,
  '🔎': AppIcons.fileSearch,
  '🔍': AppIcons.search,
  '📄': AppIcons.description,
  '🌐': AppIcons.language,
  '👆': AppIcons.pointerClick,
  '⌨️': AppIcons.keyboard,
  '📸': AppIcons.cameraAlt,
  '📜': AppIcons.scrollText,
  '◀️': AppIcons.arrowBack,
  '👁️': AppIcons.visibility,
  '🖼️': AppIcons.image,
  '🎨': AppIcons.brush,
  '🎬': AppIcons.video,
  '🔊': AppIcons.volumeUp,
  '🐍': AppIcons.code,
  '📋': AppIcons.listTodo,
  '➕': AppIcons.listChecks,
  '✔': AppIcons.listChecks,
  '↩': AppIcons.listChecks,
  '⏸': AppIcons.listChecks,
  '▶': AppIcons.listChecks,
  '💓': AppIcons.listChecks,
  '📎': AppIcons.listChecks,
  '🔗': AppIcons.listChecks,
  '👀': AppIcons.listChecks,
  '🧠': AppIcons.psychology,
  '💭': AppIcons.psychology,
  '🔀': AppIcons.gitBranch,
  '❓': AppIcons.helpOutline,
  '💬': AppIcons.chatBubbleOutline,
  '✉️': AppIcons.email,
  '💛': AppIcons.smile,
  '💡': AppIcons.lightbulb,
  '⏰': AppIcons.schedule,
  '🔌': AppIcons.plug,
  '🧪': AppIcons.bugReport,
  '🏠': AppIcons.router,
  '🐦': AppIcons.search,
  '👥': AppIcons.person,
  // Documented fallbacks and unmapped misc glyphs resolve to the generic
  // tool icon through `hermesToolActivityIcon`, not through this table.
};

/// Names for the non-verbose verb forms, which carry no tool name, plus the
/// tools whose glyph is one of stock's generic fallbacks.
const Map<String, IconData> _iconByToolName = {
  'terminal': AppIcons.terminal,
  'read_file': AppIcons.bookOpen,
  'write_file': AppIcons.edit,
  'patch': AppIcons.buildOutlined,
  'search_files': AppIcons.fileSearch,
  'web_search': AppIcons.search,
  'web_extract': AppIcons.description,
  'execute_code': AppIcons.code,
  'todo': AppIcons.listTodo,
  'memory': AppIcons.psychology,
  'clarify': AppIcons.helpOutline,
  'delegate_task': AppIcons.gitBranch,
  'cronjob': AppIcons.schedule,
  'setup_mcp': AppIcons.plug,
  'tip': AppIcons.lightbulb,
  'Running': AppIcons.terminal,
  'Reading': AppIcons.bookOpen,
  'Reading skill': AppIcons.library,
  'Listing skills': AppIcons.library,
  'Updating skill': AppIcons.fileEdit,
  'Searching the web': AppIcons.search,
  'Searching files': AppIcons.fileSearch,
  'Searching past sessions': AppIcons.search,
  'Running code': AppIcons.code,
  'Updating tasks': AppIcons.listTodo,
  'Updating memory': AppIcons.psychology,
  'Delegating': AppIcons.gitBranch,
  'Scheduling': AppIcons.schedule,
  'Asking': AppIcons.helpOutline,
};

const Map<String, IconData> _iconByToolPrefix = {
  'kanban_': AppIcons.listChecks,
  'browser_': AppIcons.language,
  'feishu_': AppIcons.description,
  'ha_': AppIcons.router,
};

/// The app icon for one lifecycle acknowledgement.
IconData hermesLifecycleAckIcon(HermesLifecycleAckKind kind) => switch (kind) {
  HermesLifecycleAckKind.approved => AppIcons.checkCircle,
  HermesLifecycleAckKind.choice => AppIcons.send,
  HermesLifecycleAckKind.denied => AppIcons.cancel,
  HermesLifecycleAckKind.expired => AppIcons.schedule,
  HermesLifecycleAckKind.typeYourAnswer => AppIcons.edit,
  HermesLifecycleAckKind.working => AppIcons.hourglass,
  HermesLifecycleAckKind.warning => AppIcons.warning,
  HermesLifecycleAckKind.blocked => AppIcons.doNotDisturb,
};

/// A quiet one-line status row for a stock lifecycle acknowledgement.
///
/// Not a bubble: stock sends these as their own messages, and a full message
/// surface gives an "Approved once" the same visual weight as an answer.
class HermesLifecycleAckLine extends StatelessWidget {
  const HermesLifecycleAckLine({super.key, required this.ack});

  final HermesLifecycleAck ack;

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    return Semantics(
      container: true,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            // Optical alignment with the first text line at any text scale.
            padding: const EdgeInsets.only(top: 2),
            child: Icon(
              hermesLifecycleAckIcon(ack.kind),
              size: 16,
              color: chroma.textTertiary,
            ),
          ),
          const SizedBox(width: AppSpacing.xs),
          Flexible(
            child: Text(
              // Stock's own words, verbatim minus the glyph. Translating them
              // would need 31 new locale strings for an open-ended set of
              // gateway literals.
              ack.displayText,
              style: Theme.of(
                context,
              ).textTheme.bodySmall?.copyWith(color: chroma.textTertiary),
            ),
          ),
        ],
      ),
    );
  }
}

/// Builds the text stock interleaved with its steps, the way the transcript
/// renders an answer in the same message format.
typedef HermesActivityProseBuilder =
    Widget Function(BuildContext context, String text);

/// A compact, visibly quieter presentation of one stock tool-progress message.
///
/// One row per tool step, collapsed to a single line, tap to reveal the full
/// command or argument payload in the existing code block. Text that is not a
/// step keeps its place between the steps and reads as an answer.
class HermesToolActivityBubble extends StatefulWidget {
  const HermesToolActivityBubble({
    super.key,
    required this.activity,
    required this.messageId,
    this.proseBuilder,
  });

  final HermesToolActivity activity;

  /// Disambiguates the code-block keys of two activity bubbles on screen.
  final int messageId;

  /// Renders a text segment; plain text when absent.
  final HermesActivityProseBuilder? proseBuilder;

  @override
  State<HermesToolActivityBubble> createState() =>
      _HermesToolActivityBubbleState();
}

class _HermesToolActivityBubbleState extends State<HermesToolActivityBubble> {
  /// Entry keys, not indices: stock EDITS one accumulated message as work
  /// proceeds, and the key stays stable across every append-only growth.
  final Set<String> _expanded = <String>{};

  /// Unfolded step runs, by the message-wide index of their first step.
  final Set<int> _showAll = <int>{};

  void _toggle(String key) {
    setState(() {
      if (!_expanded.remove(key)) _expanded.add(key);
    });
  }

  @override
  Widget build(BuildContext context) {
    final segments = widget.activity.segments;
    final key = ValueKey('hermes-tool-activity-${widget.messageId}');
    if (segments.length == 1 && segments.single is HermesToolStepsSegment) {
      return _steps(context, segments.single as HermesToolStepsSegment, key);
    }
    return Column(
      key: key,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var index = 0; index < segments.length; index++) ...[
          if (index > 0) const SizedBox(height: AppSpacing.s),
          switch (segments[index]) {
            final HermesToolStepsSegment steps => _steps(context, steps, null),
            HermesToolProseSegment(:final text) =>
              widget.proseBuilder?.call(context, text) ?? Text(text),
          },
        ],
      ],
    );
  }

  Widget _steps(
    BuildContext context,
    HermesToolStepsSegment segment,
    Key? key,
  ) {
    final entries = segment.entries;
    final first = segment.firstIndex;
    final showAll = _showAll.contains(first);
    final folded = entries.length > _collapseThreshold && !showAll;
    final visible = folded ? _collapsedVisible : entries.length;

    return SizedBox(
      key: key,
      width: double.infinity,
      child: _RevealSize(
        duration: AppMotion.accessible(context, AppMotion.fast),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            for (var index = 0; index < visible; index++)
              _HermesActivityRow(
                entry: entries[index],
                expanded: _expanded.contains(
                  entries[index].keyAt(first + index),
                ),
                onToggle: () => _toggle(entries[index].keyAt(first + index)),
                codeKeySuffix: 'activity-${widget.messageId}-${first + index}',
              ),
            if (entries.length > _collapseThreshold)
              _HermesActivityMoreRow(
                // One fold per run; the first run keeps the historical key.
                rowKey: ValueKey(
                  first == 0
                      ? 'hermes-activity-more'
                      : 'hermes-activity-more-$first',
                ),
                stepCount: entries.length,
                expanded: showAll,
                onToggle: () => setState(() {
                  if (!_showAll.remove(first)) _showAll.add(first);
                }),
              ),
          ],
        ),
      ),
    );
  }
}

/// [AnimatedSize] around a reveal, except at zero duration.
///
/// why the branch: `RenderAnimatedSize` restarts its controller from inside
/// `performLayout`, and a zero-duration controller completes synchronously, so
/// it re-dirties itself mid-layout and trips a framework assertion. The motion
/// policy still has exactly one source — the caller's
/// `AppMotion.accessible(...)` — this only refuses to hand the animator a
/// duration it cannot handle.
class _RevealSize extends StatelessWidget {
  const _RevealSize({required this.duration, required this.child});

  final Duration duration;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (duration == Duration.zero) return child;
    return AnimatedSize(
      duration: duration,
      curve: AppMotion.easeOut,
      alignment: Alignment.topCenter,
      child: child,
    );
  }
}

class _HermesActivityRow extends StatelessWidget {
  const _HermesActivityRow({
    required this.entry,
    required this.expanded,
    required this.onToggle,
    required this.codeKeySuffix,
  });

  final HermesToolActivityEntry entry;
  final bool expanded;
  final VoidCallback onToggle;
  final String codeKeySuffix;

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    final l10n = AppLocalizations.of(context)!;
    final title = hermesToolTitle(entry, l10n);
    final summary = hermesActivitySummary(entry, l10n: l10n);
    final detail = hermesActivityDetail(entry);
    final icon = hermesToolActivityIcon(entry.glyph, entry.toolName);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Semantics(
          key: ValueKey('hermes-activity-row-$codeKeySuffix'),
          button: detail != null,
          expanded: detail == null ? null : expanded,
          onTap: detail == null ? null : onToggle,
          excludeSemantics: true,
          label: summary.isEmpty ? title : '$title, $summary',
          child: InkWell(
            onTap: detail == null ? null : onToggle,
            borderRadius: AppRadius.rS,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 44),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: AppSpacing.xs,
                  vertical: AppSpacing.xs,
                ),
                child: Row(
                  children: [
                    Icon(
                      icon,
                      size: 14,
                      color: icon == AppIcons.language
                          ? chroma.accentInk
                          : chroma.textTertiary,
                    ),
                    const SizedBox(width: AppSpacing.s),
                    // One flexible run of text, so nothing can overflow at
                    // text scale 2: the line ellipsises instead.
                    Expanded(
                      child: Text.rich(
                        TextSpan(
                          children: [
                            TextSpan(
                              text: title,
                              style: AppTypography.mono.copyWith(
                                color: chroma.textTertiary,
                              ),
                            ),
                            if (summary.isNotEmpty)
                              TextSpan(
                                text: '  $summary',
                                style: AppTypography.mono.copyWith(
                                  color: chroma.textTertiary,
                                ),
                              ),
                          ],
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    if (entry.repeatCount > 1) ...[
                      const SizedBox(width: AppSpacing.xs),
                      _RepeatBadge(count: entry.repeatCount),
                    ],
                    if (detail != null) ...[
                      const SizedBox(width: AppSpacing.xs),
                      Icon(
                        expanded ? AppIcons.expandLess : AppIcons.expandMore,
                        size: 16,
                        color: chroma.textTertiary,
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
        if (expanded && detail != null)
          Padding(
            padding: const EdgeInsets.only(
              top: AppSpacing.xs,
              bottom: AppSpacing.s,
            ),
            child: TextOnlyCodeBlock(
              language: '',
              code: detail,
              keySuffix: codeKeySuffix,
              initiallyWrapped: true,
            ),
          ),
      ],
    );
  }
}

/// The text revealed when a row is expanded, or null when there is nothing
/// more to show than the summary already on the row.
String? hermesActivityDetail(HermesToolActivityEntry entry) {
  final command = entry.fencedCommand;
  if (command != null) return command;
  final args = entry.argsJson;
  if (args == null) return null;
  final decoded = _tryDecode(args);
  if (decoded == null) return args;
  final out = StringBuffer();
  _writeValue(out, decoded, 0);
  final pretty = out.toString().trimRight();
  return pretty.isEmpty ? args : pretty;
}

/// Decodes a stock argument payload, or null when it is not JSON.
///
/// Not an error path: stock's `json.dumps(..., default=str)` can emit a
/// payload this app cannot decode, and the answer is simply to show the raw
/// text the message already carries. There is no failure to report.
Object? _tryDecode(String json) {
  try {
    return jsonDecode(json);
    // log-hygiene: ignore the caller shows the raw payload instead
  } on FormatException {
    return null;
  }
}

/// Renders a decoded argument payload as indented `key: value` lines.
///
/// why not `JsonEncoder.withIndent`: JSON must escape a newline inside a
/// string value, so re-encoding a `todo` payload leaves the literal `\n`
/// sequences on screen — the exact thing the owner objected to. Indenting the
/// structure and printing string values raw is what actually makes a long
/// multi-line argument readable. The unmodified payload is still on the
/// message; this is a view of it.
void _writeValue(StringBuffer out, Object? value, int indent) {
  final pad = ' ' * indent;
  switch (value) {
    case Map():
      for (final entry in value.entries) {
        final child = entry.value;
        if (child is Map && child.isNotEmpty ||
            child is List && child.isNotEmpty) {
          out.writeln('$pad${entry.key}:');
          _writeValue(out, child, indent + 2);
        } else {
          out.writeln('$pad${entry.key}: ${_inline(child, indent + 2)}');
        }
      }
    case List():
      for (final item in value) {
        if (item is Map && item.isNotEmpty || item is List && item.isNotEmpty) {
          out.writeln('$pad-');
          _writeValue(out, item, indent + 2);
        } else {
          out.writeln('$pad- ${_inline(item, indent + 2)}');
        }
      }
    case _:
      out.writeln('$pad${_inline(value, indent)}');
  }
}

/// A scalar on one line, with the continuation lines of a multi-line string
/// indented under it instead of escaped.
String _inline(Object? value, int continuationIndent) {
  if (value is Map) return value.isEmpty ? '{}' : '{…}';
  if (value is List) return value.isEmpty ? '[]' : '[${value.length}]';
  if (value is! String) return '$value';
  if (!value.contains('\n')) return value;
  final pad = ' ' * continuationIndent;
  return value.split('\n').join('\n$pad');
}

/// The row's title: the app's own name for a tool it knows, otherwise the
/// stock identifier made readable. Never a raw `name([...])` signature.
String hermesToolTitle(HermesToolActivityEntry entry, AppLocalizations l10n) {
  final name = entry.toolName;
  final known = switch (name) {
    'terminal' => l10n.hermesToolTerminal,
    'read_file' => l10n.hermesToolReadFile,
    'write_file' => l10n.hermesToolWriteFile,
    'patch' => l10n.hermesToolEditFile,
    'search_files' => l10n.hermesToolSearchFiles,
    'web_search' => l10n.hermesToolWebSearch,
    'web_extract' => l10n.hermesToolReadWebPage,
    'execute_code' => l10n.hermesToolRunCode,
    'delegate_task' => l10n.hermesToolSubagent,
    'todo' => l10n.hermesToolTaskList,
    'memory' => l10n.hermesToolMemory,
    'skill_view' || 'skills_list' || 'skill_manage' => l10n.hermesToolSkill,
    'session_search' => l10n.hermesToolSearchPastChats,
    'vision_analyze' => l10n.hermesToolLookAtImage,
    _ when name.startsWith('browser_') => l10n.hermesToolBrowser,
    _ => null,
  };
  return known ?? humanizeHermesToolName(name);
}

/// `some_plugin_tool` -> `Some plugin tool`; `mcp__github__create_issue` ->
/// `github · Create issue`. An identifier made legible, not translated: the
/// app cannot know the open-ended plugin and MCP registry.
String humanizeHermesToolName(String name) {
  // The non-verbose verb forms are already stock's own phrase.
  if (!RegExp(r'^[A-Za-z0-9_]+$').hasMatch(name)) return name;
  if (name.startsWith('mcp__')) {
    final parts = name.substring(5).split('__');
    if (parts.length >= 2 && parts.every((part) => part.isNotEmpty)) {
      return '${parts.first} · ${_sentence(parts.skip(1).join(' '))}';
    }
  }
  return _sentence(name);
}

String _sentence(String snake) {
  final words = snake.split('_').where((word) => word.isNotEmpty).join(' ');
  if (words.isEmpty) return snake;
  return words[0].toUpperCase() + words.substring(1);
}

/// How much of one string argument a collapsed row shows.
const int _argPreviewLimit = 48;

/// The one-line, never-wrapped summary shown on a collapsed row.
///
/// A known tool leads with the argument that says what it did (the path it
/// read, the query it searched, the subagent it steered); any other tool gets
/// its arguments as `key: value` pairs, each string cut short. The whole
/// payload is one tap away in [hermesActivityDetail].
String hermesActivitySummary(
  HermesToolActivityEntry entry, {
  AppLocalizations? l10n,
}) {
  final command = entry.fencedCommand;
  if (command != null) return _ellipsise(_firstLine(command));
  final args = entry.argsJson;
  if (args != null) {
    final decoded = _tryDecode(args);
    if (decoded is Map<String, Object?>) {
      final known = _knownSummary(entry.toolName, decoded, l10n);
      if (known != null && known.isNotEmpty) return _ellipsise(known);
      return _ellipsise(
        decoded.entries
            .map((pair) => '${pair.key}: ${_scalar(pair.value)}')
            .join(', '),
      );
    }
    return _ellipsise(_collapseWhitespace(args));
  }
  final preview = entry.preview;
  if (preview != null) return _ellipsise(_collapseWhitespace(preview));
  return entry.argKeys.join(', ');
}

/// The summary for a tool the app knows, or null to fall back to the pairs.
String? _knownSummary(
  String tool,
  Map<String, Object?> args,
  AppLocalizations? l10n,
) {
  String? text(String key) {
    final value = args[key];
    if (value is! String || value.trim().isEmpty) return null;
    return _clip(_firstLine(value));
  }

  String? join(List<String?> parts) {
    final present = parts.whereType<String>().where((p) => p.isNotEmpty);
    return present.isEmpty ? null : present.join(' · ');
  }

  switch (tool) {
    case 'terminal':
      return text('command');
    case 'read_file':
      final limit = args['limit'];
      return join([
        _shortPath(args['path']),
        if (limit is int && limit > 0 && l10n != null)
          l10n.hermesToolLineCount(limit),
      ]);
    case 'write_file' || 'patch':
      return _shortPath(args['path']);
    case 'search_files':
      return join([text('pattern'), _shortPath(args['path'])]);
    case 'web_search' || 'session_search':
      return text('query');
    case 'web_extract':
      final urls = args['urls'];
      if (urls is List && urls.isNotEmpty && urls.first is String) {
        final first = _clip(urls.first as String);
        return urls.length == 1 ? first : '$first · [${urls.length}]';
      }
      return null;
    case 'execute_code':
      return text('code');
    case 'delegate_task':
      final action = args['action'];
      final actionLabel = action is! String
          ? null
          : switch (action) {
                  'spawn' => l10n?.hermesToolSubagentStart,
                  'steer' => l10n?.hermesToolSubagentSteer,
                  'list' => l10n?.hermesToolSubagentList,
                  'stop' => l10n?.hermesToolSubagentStop,
                  _ => null,
                } ??
                action;
      final tasks = args['tasks'];
      return join([
        actionLabel,
        text('subagent_id'),
        text('goal'),
        if (tasks is List && tasks.isNotEmpty) '[${tasks.length}]',
      ]);
    case 'skill_view' || 'skill_manage':
      return text('name');
    case 'memory':
      return join([text('action'), text('target')]);
    case 'vision_analyze':
      return text('question') ?? text('image_url');
    case _ when tool.startsWith('browser_'):
      return text('url') ?? text('ref') ?? text('text');
  }
  return null;
}

String _firstLine(String value) => _collapseWhitespace(
  value
      .split('\n')
      .firstWhere((line) => line.trim().isNotEmpty, orElse: () => ''),
);

/// One argument, cut to a glance: a long path or message never owns the row.
String _clip(String value) {
  final flat = _collapseWhitespace(value);
  return flat.length <= _argPreviewLimit
      ? flat
      : '${flat.substring(0, _argPreviewLimit)}…';
}

/// The last two components of a path, which is the part that tells files
/// apart; the row ellipsises at the end, where the filename would be lost.
String? _shortPath(Object? value) {
  if (value is! String || value.trim().isEmpty) return null;
  final parts = value.trim().split('/').where((part) => part.isNotEmpty);
  if (parts.length <= 2) return value.trim();
  return '…/${parts.skip(parts.length - 2).join('/')}';
}

String _scalar(Object? value) => switch (value) {
  null => 'null',
  String() => _clip(value),
  Map() => '{…}',
  // A bracketed count, not "N items": this is a summary of an untranslated
  // payload and must not smuggle an English word into 31 locales.
  List() => '[${value.length}]',
  _ => '$value',
};

final RegExp _whitespaceRun = RegExp(r'\s+');

String _collapseWhitespace(String value) =>
    value.replaceAll(_whitespaceRun, ' ').trim();

/// Keeps a summary short enough that the ellipsis is a deliberate `…` rather
/// than a layout accident, and bounds the text the row has to lay out.
String _ellipsise(String value, {int limit = 120}) =>
    value.length <= limit ? value : '${value.substring(0, limit)}…';

class _RepeatBadge extends StatelessWidget {
  const _RepeatBadge({required this.count});

  final int count;

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: AppSpacing.xs),
      decoration: BoxDecoration(
        color: chroma.surfaceInteractive,
        borderRadius: AppRadius.rS,
      ),
      child: Text(
        '×$count',
        style: Theme.of(
          context,
        ).textTheme.labelSmall?.copyWith(color: chroma.textTertiary),
      ),
    );
  }
}

class _HermesActivityMoreRow extends StatelessWidget {
  const _HermesActivityMoreRow({
    required this.rowKey,
    required this.stepCount,
    required this.expanded,
    required this.onToggle,
  });

  final Key rowKey;
  final int stepCount;
  final bool expanded;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    final l10n = AppLocalizations.of(context)!;
    final label = expanded
        ? l10n.agentRunPaneCollapse
        : l10n.agentRunPaneSteps(stepCount);
    return Semantics(
      key: rowKey,
      button: true,
      expanded: expanded,
      onTap: onToggle,
      excludeSemantics: true,
      label: label,
      child: InkWell(
        onTap: onToggle,
        borderRadius: AppRadius.rS,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 44),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.xs,
              vertical: AppSpacing.xs,
            ),
            child: Row(
              children: [
                Icon(
                  expanded ? AppIcons.expandLess : AppIcons.expandMore,
                  size: 18,
                  color: chroma.textTertiary,
                ),
                const SizedBox(width: AppSpacing.s),
                Expanded(
                  child: Text(
                    label,
                    style: Theme.of(context).textTheme.labelMedium?.copyWith(
                      color: chroma.textTertiary,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
